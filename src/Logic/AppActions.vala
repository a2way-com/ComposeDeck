
namespace Logic {
    /*
     * AppActions — user-triggered actions on one app: lifecycle,
     * orphan cleanup, port allocation, .env saving, and opening
     * paths and shortcuts. Work runs through ActionRunner; the
     * class owns no global state itself.
     */
    public class AppActions {
        /*
         * Starts or restarts one app: compose up when containers are
         * missing, otherwise the per-service API call. The verb triple
         * fills every log line and toast identically for both actions.
         */
        private static void runSingleWithComposeFallback (ComposeApp app, string actionTitle, string missingLog,
            bool onlyRunning, bool onlyStopped, string verbGerund, string verbPast, string verbBase,
            ActionRunner.ContainerAction action) {
            if (Application.getState().actionInProgress) {
                return;
            }
            string appName = app.name;
            ActionRunner.beginAppAction(actionTitle, appName);

            int64 startedAt = GLib.get_monotonic_time();
            ActionRunner.runDetached(() => {
                var failed = new GLib.List<string>();
                bool changed = false;
                var logger = ActionRunner.makeLogger();

                bool hasMissing = app.hasMissingContainers;

                string? composeDetail = null;
                string? apiDetail = null;
                if (hasMissing) {
                    changed = ActionRunner.composeUpMissing(app, missingLog, logger, failed, out composeDetail);
                } else {
                    ActionRunner.runOnServices(app, onlyRunning, onlyStopped, verbGerund, verbPast, verbBase, action,
                        failed, ref apiDetail, ref changed);
                }

                string? success = changed ? "%s %s".printf(verbPast, appName) : null;
                string? failureDetail = composeDetail != null ? composeDetail : apiDetail;
                ActionRunner.finishAppAction(startedAt,
                    ActionRunner.withDetail(ActionRunner.formatFailures(verbBase, failed), failureDetail), success);
                return 0;
            });
        }

        public static void startApp (ComposeApp app) {
            runSingleWithComposeFallback(app, "Starting %s…".printf(app.name),
                "Starting %s via compose…".printf(app.name), false, true, "Starting", "Started", "start",
                ContainerApi.startContainer);
        }

        /*
         * Stops an app's containers but keeps them, their networks and
         * other resources for a fast restart. This is the "pause"
         * side of Stop; downApp is the "remove" side.
         */
        public static void stopApp (ComposeApp app) {
            if (Application.getState().actionInProgress) {
                return;
            }
            string appName = app.name;
            ActionRunner.beginAppAction("Stopping %s…".printf(appName), appName);

            int64 startedAt = GLib.get_monotonic_time();
            ActionRunner.runDetached(() => {
                var failed = new GLib.List<string>();
                string? apiDetail = null;
                bool changed = false;
                ActionRunner.runOnServices(app, true, false, "Stopping", "Stopped", "stop", ContainerApi.stopContainer,
                    failed, ref apiDetail, ref changed);
                string? success = changed ? "Stopped %s".printf(appName) : null;
                ActionRunner.finishAppAction(startedAt,
                    ActionRunner.withDetail(ActionRunner.formatFailures("stop", failed), apiDetail), success);
                return 0;
            });
        }

        /*
         * Takes an app down: compose down --remove-orphans removes its
         * containers and networks (volumes are kept). Start recreates
         * them from the compose file via compose up.
         */
        public static void downApp (ComposeApp app) {
            ActionRunner.runSingleComposeOp(
                app,
                "Taking down %s…",
                "Taking down %s via compose…",
                "Failed to take down %s",
                "Took down %s",
                ComposeRunner.composeDown);
        }

        /*
         * Wipes an app (WipeDialog confirms first): compose down
         * --volumes --rmi all removes its containers, networks,
         * named volumes and images, leaving nothing in the engine.
         * Start recreates it from scratch.
         */
        public static void wipeApp (ComposeApp app) {
            ActionRunner.runSingleComposeOp(
                app,
                "Wiping %s…",
                "Wiping %s via compose (removes containers, volumes and images)…",
                "Failed to wipe %s",
                "Wiped %s",
                ComposeRunner.composeWipe);
        }

        public static void restartApp (ComposeApp app) {
            runSingleWithComposeFallback(app, "Restarting %s…".printf(app.name),
                "Recreating missing containers via compose…", false, false, "Restarting", "Restarted", "restart",
                ContainerApi.restartContainer);
        }

        /*
         * Recreates an app's containers from its compose file, so edits
         * to the file or its .env values take effect. restartApp only
         * restarts the existing containers and never reads the file.
         */
        public static void recreateApp (ComposeApp app) {
            ActionRunner.runSingleComposeOp(
                app,
                "Recreating %s…",
                "Recreating %s via compose…",
                "Failed to recreate %s",
                "Recreated %s",
                ComposeRunner.composeRecreate);
        }

        /*
         * Rebuilds the app's images and recreates its containers, so
         * Dockerfile and build context changes take effect too.
         */
        public static void rebuildApp (ComposeApp app) {
            ActionRunner.runSingleComposeOp(
                app,
                "Rebuilding %s…",
                "Rebuilding %s via compose (this can take a while)…",
                "Failed to rebuild %s",
                "Rebuilt and recreated %s",
                ComposeRunner.composeRebuild);
        }

        /*
         * Removes the app's containers and networks, then starts it from
         * the compose file again.
         */
        public static void teardownApp (ComposeApp app) {
            ActionRunner.runSingleComposeOp(
                app,
                "Restarting %s from scratch…",
                "Tearing down %s…",
                "Failed to restart %s from scratch",
                "Restarted %s from scratch",
                ComposeRunner.composeTeardown);
        }

        /*
         * Environment
         */

        /*
         * Writes an edited .env document back to the app folder and refreshes
         * the cached summary. Errors are surfaced through State; callers
         * decide whether to report success or recreate the containers.
         */
        public static bool saveEnvDocument (ComposeApp app, EnvDocument document) {
            string path = EnvDocument.envPath(app.path);
            string? error;
            if (!document.save(path, out error)) {
                Application.getState().actionError = error != null
                    ? "Could not save .env: %s".printf(error)
                    : "Could not save .env.";
                Application.getState().changed();
                return false;
            }

            foreach (var candidate in Application.getState().apps) {
                if (candidate.path == app.path) {
                    Discovery.refreshAppEnvironment(candidate);
                }
            }
            Application.getState().changed();
            return true;
        }

        /*
         * Opens a host path with the default handler. Used for app
         * folders and compose files; failures are silent because the
         * file manager may be unavailable in the sandbox.
         */
        public static void openPath (string path) {
            try {
                var file = GLib.File.new_for_path(path);
                GLib.AppInfo.launch_default_for_uri(file.get_uri(), null);
            } catch (GLib.Error e) {
                GLib.warning("Could not open %s: %s".printf(path, e.message));
            }
        }

        /*
         * Opens the first compose file found in an app folder.
         */
        public static void openComposeFile (string appPath) {
            string[] composeFiles = {
                "compose.yaml", "compose.yml",
                "docker-compose.yaml", "docker-compose.yml"
            };
            foreach (var fname in composeFiles) {
                string candidate = appPath + "/" + fname;
                if (GLib.File.new_for_path(candidate).query_exists()) {
                    openPath(candidate);
                    return;
                }
            }
        }

        /*
         * Launches a published shortcut through the host so app-mode
         * browsers also work from inside the Flatpak sandbox. Falls
         * back to opening the URL directly.
         */
        public static void launchShortcut (AppShortcut shortcut) {
            string[] argv = { "flatpak-spawn", "--host", "gio", "launch", shortcut.path };
            try {
                var process = new GLib.Subprocess.newv(argv,
                    GLib.SubprocessFlags.STDOUT_SILENCE | GLib.SubprocessFlags.STDERR_SILENCE);
                if (process.wait_check(null)) {
                    return;
                }
            } catch (GLib.Error e) {
                // Fall back to opening the URL directly.
            }

            if (shortcut.url == "") {
                Application.getState().actionError = "Could not open shortcut.";
                Application.getState().changed();
                return;
            }

            try {
                GLib.AppInfo.launch_default_for_uri(shortcut.url, null);
            } catch (GLib.Error e) {
                Application.getState().actionError = "Could not open %s".printf(shortcut.url);
                Application.getState().changed();
            }
        }

        /*
         * Removes containers belonging to this app's project that are no
         * longer declared in its compose file.
         */
        public static void removeOrphans (ComposeApp app) {
            if (Application.getState().actionInProgress) {
                return;
            }
            string appName = app.name;
            string appPath = app.path;
            ActionRunner.beginAppAction("Removing orphans from %s…".printf(appName), appName);

            int64 startedAt = GLib.get_monotonic_time();
            ActionRunner.runDetached(() => {
                return removeOrphansJob(app, appName, appPath, startedAt);
            });
        }

        /*
         * Checks one app for orphan containers on a worker thread:
         * declared names, engine query with removal, then the counted
         * summary toast.
         */
        private static int removeOrphansJob (ComposeApp app, string appName, string appPath, int64 startedAt) {
            ActionRunner.pushLog("Checking %s for orphan containers…".printf(appName));
            var failed = new GLib.List<string>();
            int removed = 0;
            int orphanCount = 0;

            var declared = ComposeYaml.scanServiceNames(appPath);
            var declaredNames = new GLib.HashTable<string, bool>(GLib.str_hash, GLib.str_equal);
            foreach (var name in declared) {
                declaredNames.insert(name, true);
            }

            /*
             * An empty declaration list means the compose files could
             * not be parsed; never treat every container as an orphan then.
             */
            string? queryError = null;
            string? apiDetail = null;
            if (declared.length() > 0) {
                removeOrphansForDeclared(appName, appPath, declaredNames, ref failed, ref apiDetail, ref removed,
                    ref orphanCount, ref queryError);
            }
            finishOrphanRemoval(startedAt, failed, apiDetail, removed, orphanCount, appName, queryError);
            return 0;
        }

        /*
         * Finishes orphan removal with the counted summary: the query
         * error, the failure detail, or the removed/none success line.
         */
        private static void finishOrphanRemoval (int64 startedAt, GLib.List<string> failed, string? apiDetail,
            int removed, int orphanCount, string appName, string? queryError) {
            string? error = queryError != null
                ? queryError
                : ActionRunner.withDetail(ActionRunner.formatFailures("remove", failed), apiDetail);
            string? success = null;
            if (error != null) {
                success = null;
            } else if (orphanCount == 0) {
                success = "No orphan containers found in %s".printf(appName);
            } else if (removed > 0) {
                success = "Removed %d orphan%s from %s".printf(
                    removed, removed == 1 ? "" : "s", appName);
            }
            ActionRunner.finishAppAction(startedAt, error, success);
        }

        /*
         * Queries the engine and removes containers no longer declared.
         * Counts candidates, removals, and failures for the summary.
         */
        private static void removeOrphansForDeclared (string appName, string appPath,
            GLib.HashTable<string, bool> declaredNames, ref GLib.List<string> failed, ref string? apiDetail,
            ref int removed, ref int orphanCount, ref string? queryError) {
            string? error = null;
            var all = queryAppContainers(appName, out error);
            if (all == null) {
                queryError = error;
                return;
            }
            var services = Discovery.selectAppContainers(all, appPath);
            foreach (var service in services) {
                if (service.containerName == "") {
                    continue;
                }
                if (declaredNames.contains(service.name)) {
                    continue;
                }
                orphanCount++;
                removeOrphanService(service, ref failed, ref apiDetail, ref removed);
            }
        }

        /*
         * Lists every container once for the orphan scan. Null with an
         * error message when the engine cannot be queried.
         */
        private static GLib.List<AppService>? queryAppContainers (string appName, out string? queryError) {
            queryError = null;
            string? sock = ComposeService.activeSocketPath();
            if (sock == null && !ComposeService.ensureService()) {
                queryError = "Could not query containers for %s".printf(appName);
                return null;
            }
            bool queryOk = false;
            var all = ContainerApi.listContainers(ComposeService.activeSocketPath(), out queryOk);
            if (!queryOk) {
                queryError = "Could not query containers for %s".printf(appName);
                return null;
            }
            return all;
        }

        /*
         * Removes one orphan container, recording the name and the
         * first API detail when the removal fails.
         */
        private static void removeOrphanService (AppService svc, ref GLib.List<string> failed, ref string? apiDetail,
            ref int removed) {
            ActionRunner.pushLog("Removing orphan %s…".printf(svc.name));
            string? detail = null;
            if (ContainerApi.removeContainer(svc.containerName, out detail)) {
                removed++;
                ActionRunner.pushLog("Removed orphan %s.".printf(svc.name));
            } else {
                failed.append(svc.name);
                if (apiDetail == null) {
                    apiDetail = detail;
                }
                ActionRunner.pushLog("Failed to remove %s%s".printf(
                    svc.name, detail != null ? ": %s".printf(detail) : ""));
            }
        }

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
                return allocateAppPortsJob(app, appName, appPath, startedAt);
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
            collectPortInputs(app, appPath, out taken, out ownLive);
            EnvDocument document;
            var keys = loadPortKeys(appPath, startedAt, out document);
            if (keys == null) {
                return 0;
            }
            GLib.List<string> assigned;
            bool changed;
            if (!assignAndSavePorts(app, document, keys, taken, ownLive, startedAt, out assigned, out changed)) {
                return 0;
            }
            bool cleaned;
            string? error = cleanStaleAfterAllocation(app, changed, out cleaned);
            finishPortAllocation(appName, appPath, app, assigned, changed, cleaned, startedAt, error);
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
            if (changed && !saveEnvDocument(app, document)) {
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
                cleaned = removeStaleContainers(app, out stale, out apiDetail);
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
