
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
                if (changed && failed.length() == 0) {
                    ActionRunner.startReadiness(appName, app);
                }
                ActionRunner.finishAppAction(startedAt,
                    ActionRunner.withDetail(ActionRunner.formatFailures(verbBase, failed), failureDetail), success);
                return 0;
            });
        }

        public static void startApp (ComposeApp app) {
            AppActions.runSingleWithComposeFallback(app, "Starting %s…".printf(app.name),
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
            AppActions.runSingleWithComposeFallback(app, "Restarting %s…".printf(app.name),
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
                ComposeRunner.composeRecreate, true);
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
                ComposeRunner.composeRebuild, true);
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
                ComposeRunner.composeTeardown, true);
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
                    AppActions.openPath(candidate);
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
    }
}
