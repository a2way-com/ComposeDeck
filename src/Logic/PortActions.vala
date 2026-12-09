namespace Logic {
    /*
     * PortActions — assigns free host ports to an app's PORT_
     * variables and recreates running containers so the bindings
     * apply, keeping ports the app itself already publishes.
     */
    public class PortActions {
        /*
         * Assigns free host ports to this app's PORT_ variables and
         * recreates running containers so the bindings apply. The
         * current value wins when free; otherwise the scan moves up
         * from it. Ports the app itself already publishes are treated
         * as its own and kept.
         */
        public static void allocateAppPorts (ComposeApp app) {
            if (Application.getState().actionInProgress) {
                return;
            }
            string appName = app.name;
            string appPath = app.path;
            ActionRunner.beginAppAction("Allocating ports for %s…".printf(appName), appName);

            int64 startedAt = GLib.get_monotonic_time();
            ActionRunner.runDetached(() => {
                return PortActions.allocateAppPortsJob(app, appName, appPath, startedAt);
            });
        }

        /*
         * Allocates free host ports for the app's PORT_ variables in a
         * worker thread: load, assign, save, clean stale containers,
         * then report. Each phase below finishes the action itself on
         * failure; null/false means "already finished, stop here".
         */
        private static int allocateAppPortsJob (ComposeApp app, string appName, string appPath, int64 startedAt) {
            ActionRunner.pushLog("Scanning ports for %s…".printf(appName));
            GLib.HashTable<string, bool> taken;
            GLib.HashTable<string, bool> ownLive;
            PortActions.collectPortInputs(app, appPath, out taken, out ownLive);
            EnvDocument document;
            var keys = PortActions.loadPortKeys(appPath, startedAt, out document);
            if (keys == null) {
                return 0;
            }
            GLib.List<string> assigned;
            bool changed;
            if (!PortActions.assignAndSavePorts(app, document, keys, taken, ownLive, startedAt, out assigned, out changed)) {
                return 0;
            }
            bool cleaned;
            string? error = PortActions.cleanStaleAfterAllocation(app, changed, out cleaned);
            PortActions.finishPortAllocation(appName, appPath, app, assigned, changed, cleaned, startedAt, error);
            return 0;
        }

        /*
         * Collects the port sets allocation must respect: ports
         * claimed elsewhere and this app's own exempt live ports.
         */
        private static void collectPortInputs (ComposeApp app, string appPath, out GLib.HashTable<string, bool> taken,
            out GLib.HashTable<string, bool> ownLive) {
            /*
             * Ports claimed elsewhere: other apps' .env values and
             * the ports their containers still claim. Stopped
             * containers count too: they can be restarted later.
             */
            taken = PortAllocator.collectTakenPorts(Application.getState().apps, appPath);
            /*
             * This app's own live ports are exempt: recreating the
             * app replaces these containers, so they are not
             * conflicts. Stopped containers hold nothing and must
             * not block a move — including this app's own corpse
             * from a failed start.
             */
            ownLive = PortAllocator.ownLivePorts(app);
        }

        /*
         * Loads the app's .env and its PORT_ keys. Returns null when
         * there is nothing to do; the action is already finished then.
         */
        private static GLib.List<string>? loadPortKeys (string appPath, int64 startedAt, out EnvDocument document) {
            /*
             * Desired values come from the app's own .env file.
             * ComposeDeck does not read any example file.
             */
            string? envError;
            document = EnvDocument.load(EnvDocument.envPath(appPath), out envError);
            if (envError != null) {
                ActionRunner.finishAppAction(startedAt, "Could not read .env: %s".printf(envError), null);
                return null;
            }
            var keys = PortAllocator.portKeys(document);
            if (keys.length() == 0) {
                ActionRunner.finishAppAction(startedAt, null, "No PORT_ variables to allocate.");
                return null;
            }
            return keys;
        }

        /*
         * Assigns free ports, saves the .env and logs each assignment.
         * Returns false when the action was already finished on error.
         */
        private static bool assignAndSavePorts (ComposeApp app, EnvDocument document, GLib.List<string> keys,
            GLib.HashTable<string, bool> taken, GLib.HashTable<string, bool> ownLive, int64 startedAt,
            out GLib.List<string> assigned, out bool changed) {
            string? assignError;
            changed = PortAllocator.assignPorts(document, keys, taken, ownLive, out assigned, out assignError);
            if (assignError != null) {
                ActionRunner.finishAppAction(startedAt, assignError, null);
                return false;
            }
            if (changed && !AppActions.saveEnvDocument(app, document)) {
                ActionRunner.finishAppAction(startedAt, Application.getState().actionError, null);
                return false;
            }
            foreach (var assignment in assigned) {
                ActionRunner.pushLog("Allocated %s.".printf(assignment));
            }
            return true;
        }

        /*
         * Removes containers baked with the old bindings so Start cannot
         * revive them; returns the stale-container error, if any.
         */
        private static string? cleanStaleAfterAllocation (ComposeApp app, bool changed, out bool cleaned) {
            GLib.List<string> stale = new GLib.List<string>();
            string? apiDetail = null;
            cleaned = false;
            if (changed && !app.running) {
                cleaned = PortActions.removeStaleContainers(app, out stale, out apiDetail);
            }
            if (stale.length() == 0) {
                return null;
            }
            string joined = ActionRunner.joinNames(stale);
            return ActionRunner.withDetail(
                "Allocated ports but could not remove old containers: %s.".printf(joined), apiDetail);
        }

        /*
         * Removes containers baked with the old bindings so Start cannot
         * revive them instead of creating fresh ones. Volumes are
         * untouched. Returns whether anything was removed.
         */
        private static bool removeStaleContainers (ComposeApp app, out GLib.List<string> stale, out string? apiDetail) {
            stale = new GLib.List<string>();
            apiDetail = null;
            bool cleaned = false;
            foreach (var svc in app.services) {
                if (svc.containerName == "") {
                    continue;
                }
                ActionRunner.pushLog("Removing stale %s…".printf(svc.name));
                string? detail = null;
                if (ContainerApi.removeContainer(svc.containerName, out detail)) {
                    cleaned = true;
                } else {
                    stale.append(svc.name);
                    if (apiDetail == null) {
                        apiDetail = detail;
                    }
                }
            }
            return cleaned;
        }

        /*
         * Recreates a running app so new ports apply, then reports the
         * allocation with a counted success or the first error.
         */
        private static void finishPortAllocation (string appName, string appPath, ComposeApp app,
            GLib.List<string> assigned, bool changed, bool cleaned, int64 startedAt, string? error) {
            string? finalError = error;
            string? success = null;
            if (finalError == null && changed && app.running) {
                ActionRunner.pushLog("Recreating %s so new ports apply…".printf(appName));
                var logger = ActionRunner.makeLogger();
                string? detail = null;
                if (!ComposeRunner.composeRecreate(appPath, out detail, logger)) {
                    finalError = ActionRunner.withDetail("Allocated ports but failed to recreate %s.".printf(appName),
                        detail);
                }
            }
            if (finalError == null && changed) {
                string summary = ActionRunner.joinNames(assigned, ", ");
                if (app.running) {
                    success = "Allocated ports and recreated %s: %s.".printf(appName, summary);
                } else if (cleaned) {
                    success =
                        "Allocated ports for %s: %s. Old containers removed; applies on next start.".printf(appName,
                        summary);
                } else {
                    success = "Allocated ports for %s: %s. Applies on next start.".printf(appName, summary);
                }
            } else if (finalError == null) {
                success = "All ports for %s are already free.".printf(appName);
            }
            ActionRunner.finishAppAction(startedAt, finalError, success);
        }
    }
}
