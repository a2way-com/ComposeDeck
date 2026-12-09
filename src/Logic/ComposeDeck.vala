using Gtk;
using Adw;
using GLib;
using Views;

namespace Logic {
    public class ComposeDeck {
        public const string APP_ID = "com.a2way.ComposeDeck";
        public const string APP_NAME = "ComposeDeck";
        public const string VERSION = "0.7.0";
        public const string DEVELOPER_NAME = "a2way";
        public const string APPS_SUBDIR = "Apps";

        // Strip // and /* */ comments from a JSONC document so it can be
        // parsed by Json.Parser.
        public static string stripJsoncComments (string text) {
            var result = new StringBuilder ();
            int i = 0;
            while (i < text.length) {
                if (i + 1 < text.length && text[i] == '/' && text[i + 1] == '/') {
                    while (i < text.length && text[i] != '\n') i++;
                } else if (i + 1 < text.length && text[i] == '/' && text[i + 1] == '*') {
                    i += 2;
                    while (i + 1 < text.length && !(text[i] == '*' && text[i + 1] == '/')) i++;
                    i += 2;
                } else {
                    result.append_c (text[i]);
                    i++;
                }
            }
            return result.str;
        }

        private static State state;
        private static int64 lastPoll = 0;
        private const int64 MIN_VISIBLE_MS = 700;
        private const int LOG_MAX_CHARS = 20000;

        public static void start (State state) {
            ComposeDeck.state = state;

            ComposeService.setPreferredEngine (state.containerEngine);
            ComposeService.setShortNameFallback (state.shortNameFallback);

            var browser = WebAppBrowser.resolve (state.webAppBrowser);
            if (browser == null) {
                browser = WebAppBrowser.resolve ("");
            }
            if (browser != null && browser.id != state.webAppBrowser) {
                state.webAppBrowser = browser.id;
                state.saveSettings ();
                ShortcutStore.rewriteAppShortcuts ();
            } else if (browser == null && state.webAppBrowser != "") {
                state.webAppBrowser = "";
                state.saveSettings ();
            }

            ComposeDeck.state.selectedApp = null;
            discoverApps();

            Timeout.add_seconds(1, () => {
                int64 now = GLib.get_monotonic_time() / 1000 / 1000;
                if (now - ComposeDeck.lastPoll >= ComposeDeck.state.refreshInterval) {
                    ComposeDeck.lastPoll = now;
                    discoverApps();
                }
                return true;
            });
        }

        /*
         * Changes the engine preference and rediscovers apps. Called from
         * Settings when the user pins Podman or Docker.
         */
        public static void setContainerEngine (string engine) {
            ComposeDeck.state.containerEngine = engine;
            ComposeDeck.state.saveSettings ();
            ComposeService.setPreferredEngine (engine);
            ComposeDeck.discoverApps ();
        }

        /*
         * Changes the short-name fallback registry. Called from Settings;
         * empty disables the fallback. Takes effect on the next compose
         * run, so no rediscovery is needed.
         */
        public static void setShortNameFallback (string registry) {
            string normalized = registry.strip ().down ();
            if (normalized != "" && !ComposeService.isRegistryHost (normalized)) return;
            ComposeDeck.state.shortNameFallback = normalized;
            ComposeDeck.state.saveSettings ();
            ComposeService.setShortNameFallback (normalized);
        }

        /*
         * Blocking discovery: scans ~/Apps/ and queries the container engine
         * for every app. Always runs off the GTK main thread. reachable is
         * false when the engine could not be queried; failedPaths then names
         * the apps whose last known state must be kept.
         */
        private static bool fetchApps (out List<ComposeApp> apps, HashTable<string, bool> failedPaths) {
            apps = new List<ComposeApp> ();
            string appsDir = ComposeDeck.state.appsDir;

            // Probe the engine once; if it's unreachable every app looks empty.
            bool reachable = ComposeService.ensureService();
            string? sock = reachable ? ComposeService.activeSocketPath() : null;

            // One unfiltered container list serves every app; each app
            // picks its own containers from the origin labels below.
            bool queryOk = false;
            var allContainers = ComposeService.listContainers (sock, out queryOk);

            try {
                var handle = Dir.open(appsDir);
                string? entry;
                while ((entry = handle.read_name()) != null) {
                    if (entry == null || entry.has_prefix("."))
                        continue;
                    string path = appsDir + "/" + entry;
                    var file = File.new_for_path(path);
                    if (file.query_file_type(FileQueryInfoFlags.NOFOLLOW_SYMLINKS) != FileType.DIRECTORY)
                        continue;
                    if (ComposeYaml.composeFilePath (path) == null)
                        continue;

                    var app = ComposeDeck.buildApp (entry, path, allContainers, queryOk, failedPaths);
                    if (app != null) apps.append (app);
                }
            } catch (Error e) {
                // ~/Apps/ may not exist yet
            }

            apps.sort((a, b) => {
                if (a.name < b.name) return -1;
                if (a.name > b.name) return 1;
                return 0;
            });
            return reachable;
        }

        /*
         * Builds one discovered app: declared services, orphans,
         * enrichment, counts, ordering, and environment summary.
         * Returns null when the folder holds no compose project.
         */
        private static ComposeApp? buildApp (string entry, string path, GLib.List<AppService> allContainers, bool queryOk, HashTable<string, bool> failedPaths) {
            if (!queryOk) failedPaths.insert (path, true);

            // Services declared in the compose files but with no
            // container yet, so they can be surfaced and created.
            var declared = ComposeYaml.scanServiceNames (path);
            var declaredNames = new HashTable<string, bool> (str_hash, str_equal);
            foreach (var name in declared) declaredNames.insert (name, true);

            var services = ComposeDeck.selectAppContainers (allContainers, path);

            // Containers whose service is no longer in the compose
            // file are orphans; keep them visible until removed.
            int orphanCount = 0;
            foreach (var svc in services) {
                if (declared.length() == 0 || svc.containerName == "")
                    continue;
                if (declaredNames.contains (svc.name))
                    continue;
                svc.orphan = true;
                orphanCount++;
            }

            var existingNames = new HashTable<string, bool> (str_hash, str_equal);
            foreach (var svc in services) existingNames.insert (svc.name, true);
            foreach (var name in declared) {
                if (!existingNames.contains (name)) {
                    var missing = new AppService (name, false);
                    missing.statusText = "Not created";
                    services.append (missing);
                }
            }

            // Declared image and ports for services the engine
            // knows nothing about yet, so a never-run app still
            // shows checkable rows and shortcut actions.
            ComposeYaml.enrichDeclaredServices (path, services);

            int runningCount = 0;
            foreach (var svc in services) {
                if (svc.running) runningCount++;
            }
            bool anyRunning = runningCount > 0;
            var app = new ComposeApp(entry, path, anyRunning);

            // The live project label when anything runs, the file
            // fallback for dormant apps.
            string projectName = "";
            foreach (var svc in services) {
                if (svc.projectLabel != "") {
                    projectName = svc.projectLabel;
                    break;
                }
            }
            if (projectName == "") projectName = ComposeYaml.composeProjectName (path);
            app.projectName = projectName;
            app.runningCount = runningCount;
            app.serviceCount = (int) services.length();
            app.orphanCount = orphanCount;
            app.services = (owned) services;
            app.services.sort ((a, b) => {
                if (a.name < b.name) return -1;
                if (a.name > b.name) return 1;
                return 0;
            });

            // Reorder by compose file order; unknown services stay
            // in the alphabetical fallback order.
            if (declared.length() > 0) {
                var ordered = new List<AppService> ();
                var used = new HashTable<string, bool> (str_hash, str_equal);
                foreach (var name in declared) {
                    foreach (var svc in app.services) {
                        if (svc.name == name && !used.contains (name)) {
                            ordered.append (svc);
                            used.insert (name, true);
                            break;
                        }
                    }
                }
                foreach (var svc in app.services) {
                    if (!used.contains (svc.name)) ordered.append (svc);
                }
                app.services = (owned) ordered;
            }

            ComposeDeck.refreshAppEnvironment (app);
            return app;
        }





        /*
         * A Podman-only override document passed on stdin (-f -) so the
         * shared compose file stays free of engine-specific keys. Carries
         * keep-id for every declared service so bind-mounted project files
         * stay owned by the invoking user. Null when no services could be
         * scanned; Docker never sees it.
         */
        public static string? composeOverrideStdin (string path) {
            var names = ComposeYaml.scanServiceNames (path);
            if (names.length () == 0) return null;
            var text = new StringBuilder ("services:\n");
            foreach (var name in names) {
                text.append ("  %s:\n".printf (name));
                text.append ("    userns_mode: keep-id\n");
            }
            return text.str;
        }

        /*
         * Whether an engine container belongs to one app directory:
         * any of its compose files lives there, or it runs with that
         * directory as its working directory.
         */
        private static bool originMatches (AppService svc, string path, string filePath) {
            if (svc.workingDir != "" && svc.workingDir == path) return true;
            if (svc.configFiles == "") return false;
            foreach (var entry in svc.configFiles.split (",")) {
                string file = entry.strip ();
                if (file == "") continue;
                if (file == filePath) return true;
                if (GLib.Path.get_dirname (file) == path) return true;
            }
            return false;
        }

        /*
         * Splits the engine's container list into one app's services.
         * Origin labels decide; engines without them simply show
         * their services as not created.
         */
        private static GLib.List<AppService> selectAppContainers (GLib.List<AppService> all, string path) {
            var mine = new GLib.List<AppService> ();
            string? filePath = ComposeYaml.composeFilePath (path);
            if (filePath == null) return mine;
            foreach (var svc in all) {
                if (ComposeDeck.originMatches (svc, path, filePath)) mine.append (svc);
            }
            return mine;
        }



        /*
         * Applies a completed discovery on the GTK main thread. Apps whose
         * engine query failed keep their previous object, so a transient
         * engine outage does not render every container as stopped.
         */
        private static void applyApps (List<ComposeApp> apps, HashTable<string, bool> failedPaths, bool reachable) {
            var previous = new HashTable<string, ComposeApp> (str_hash, str_equal);
            foreach (var app in ComposeDeck.state.apps) {
                previous.insert (app.path, app);
            }

            var merged = new List<ComposeApp> ();
            foreach (var app in apps) {
                ComposeApp? old = previous.lookup (app.path);
                if (old != null && failedPaths.contains (app.path)) {
                    merged.append (old);
                } else {
                    merged.append (app);
                }
            }

            ComposeDeck.state.apps = (owned) merged;
            ComposeDeck.state.engineReachable = reachable;
            ComposeDeck.state.lastUpdated = GLib.get_monotonic_time() / 1000 / 1000;

            string? selectedPath = (ComposeDeck.state.selectedApp != null) ? ComposeDeck.state.selectedApp.path : null;
            if (selectedPath != null) {
                ComposeApp? found = null;
                foreach (var app in ComposeDeck.state.apps) {
                    if (app.path == selectedPath) { found = app; break; }
                }
                ComposeDeck.state.selectedApp = found;
            }
        }

        private static GLib.Mutex refreshMutex;
        private static bool refreshInProgress = false;
        private static bool refreshQueued = false;

        /*
         * Refreshes apps on a worker thread. Discovery queries the engine
         * once per project, so keeping it off the GTK main thread is what
         * prevents a slow or wedged engine from freezing the window. Calls
         * made while a refresh is running collapse into one follow-up
         * refresh instead of piling up.
         */
        public static void discoverApps () {
            ComposeDeck.lastPoll = GLib.get_monotonic_time() / 1000 / 1000;
            ComposeDeck.refreshMutex.lock ();
            if (ComposeDeck.refreshInProgress) {
                ComposeDeck.refreshQueued = true;
                ComposeDeck.refreshMutex.unlock ();
                return;
            }
            ComposeDeck.refreshInProgress = true;
            ComposeDeck.refreshMutex.unlock ();

            ComposeDeck.runDetached (() => {
                var failedPaths = new HashTable<string, bool> (str_hash, str_equal);
                List<ComposeApp> apps;
                bool reachable = ComposeDeck.fetchApps (out apps, failedPaths);

                bool scheduleAgain = false;
                GLib.MainContext.default ().invoke (() => {
                    ComposeDeck.applyApps ((owned) apps, failedPaths, reachable);
                    ComposeDeck.state.changed ();

                    ComposeDeck.refreshMutex.lock ();
                    if (ComposeDeck.refreshQueued) {
                        ComposeDeck.refreshQueued = false;
                        scheduleAgain = true;
                    }
                    ComposeDeck.refreshInProgress = false;
                    ComposeDeck.refreshMutex.unlock ();

                    if (scheduleAgain) {
                        ComposeDeck.discoverApps ();
                    }
                    return false;
                });
                return 0;
            });
        }

        /*
         * Marks a user-triggered app action as running. The details page
         * renders its spinner and button visibility from this flag, and
         * the progress log renders title and streamed lines from it.
         * appLabel scopes the log: an app name for single-app actions,
         * "" for bulk actions shown everywhere.
         */
        private static void beginAppAction (string title, string appLabel) {
            ComposeDeck.state.actionInProgress = true;
            ComposeDeck.state.actionTitle = title;
            ComposeDeck.state.actionApp = appLabel;
            ComposeDeck.state.actionLog = "";
            ComposeDeck.state.actionError = null;
            ComposeDeck.state.actionSuccess = null;
            ComposeDeck.state.changed();
        }

        /*
         * Forwards one worker-thread log line to the GTK main thread,
         * where it is appended to State and surfaced via
         * action_log_changed without rebuilding the service list.
         */
        private static void pushLog (string line) {
            string text = line;
            GLib.MainContext.default ().invoke (() => {
                ComposeDeck.state.appendActionLog (text);
                return false;
            });
        }

        /*
         * Runs a worker body off the GTK thread. Replaces the copied
         * new GLib.Thread<int> blocks previously spread across every
         * app action and the discovery refresh.
         */
        public static void runDetached (owned GLib.ThreadFunc<int> body) {
            new GLib.Thread<int> (null, (owned) body);
        }

        private static ComposeService.LogLineFunc makeLogger () {
            ComposeService.LogLineFunc logger = (line) => {
                ComposeDeck.pushLog (line);
            };
            return logger;
        }

        /*
         * Refreshes app state after an action and clears the in-progress
         * flag. The flag is held for a minimum time so that fast local
         * container actions still produce visible feedback.
         */
        private static void finishAppAction (int64 startedAt, string? error = null, string? success = null) {
            var failedPaths = new HashTable<string, bool> (str_hash, str_equal);
            List<ComposeApp> apps;
            bool reachable = ComposeDeck.fetchApps (out apps, failedPaths);

            GLib.MainContext.default ().invoke (() => {
                ComposeDeck.applyApps ((owned) apps, failedPaths, reachable);
                ComposeDeck.state.actionError = error;
                ComposeDeck.state.actionSuccess = success;
                if (error != null) {
                    ComposeDeck.state.appendActionLog ("Failed: %s".printf (error));
                } else if (success != null) {
                    ComposeDeck.state.appendActionLog (success);
                }

                int64 elapsedMs = (GLib.get_monotonic_time() - startedAt) / 1000;
                if (elapsedMs < ComposeDeck.MIN_VISIBLE_MS) {
                    GLib.Timeout.add ((uint) (ComposeDeck.MIN_VISIBLE_MS - elapsedMs), () => {
                        ComposeDeck.state.actionInProgress = false;
                        ComposeDeck.state.changed();
                        return false;
                    });
                } else {
                    ComposeDeck.state.actionInProgress = false;
                    ComposeDeck.state.changed();
                }
                return false;
            });
        }

        /*
         * Joins names for single-line toasts and summaries.
         */
        private static string joinNames (List<string> names, string separator = ", ") {
            var text = new StringBuilder ();
            foreach (var name in names) {
                if (text.len > 0) text.append (separator);
                text.append (name);
            }
            return text.str;
        }

        /*
         * Builds a single-line toast message for the services whose action
         * failed, or returns null when every action succeeded.
         */
        private static string? formatFailures (string verb, List<string> failed) {
            if (failed.length() == 0) return null;
            return "Failed to %s: %s".printf (verb, ComposeDeck.joinNames (failed));
        }

        /*
         * Appends the engine's own failure detail to a toast message, so
         * a failed compose run names its cause (e.g. short-name
         * resolution) instead of leaving a bare "Failed to ...".
         */
        private static string? withDetail (string? message, string? detail) {
            if (message == null || detail == null || detail == "") return message;
            return "%s: %s".printf (message, detail);
        }

        /*
         * Whether any declared service still needs creating: no
         * services at all, or any service without a container.
         */
        private static bool hasMissingContainers (ComposeApp app) {
            if (app.services.length () == 0) return true;
            foreach (var service in app.services) {
                if (service.containerName == "") return true;
            }
            return false;
        }

        private delegate bool ContainerAction (string containerName, out string? detail);

        /*
         * Runs one container API call over matching services with uniform
         * logging: a start line, a done line, or a failed line naming the
         * engine's detail. onlyRunning/onlyStopped select the subset;
         * both false covers every service. scope names the app in bulk
         * logs; single-app logs leave it empty. Bulk runners pass
         * logDone/logFailed as false to keep their terse
         * start-lines-only shape.
         */
        private static void runOnServices (ComposeApp app, bool onlyRunning, bool onlyStopped, string verbGerund, string verbPast, string verbBase, ContainerAction action, List<string> failed, ref string? firstDetail, ref bool changed, string scope = "", bool logDone = true, bool logFailed = true) {
            string where = scope != "" ? " (%s)".printf (scope) : "";
            foreach (var service in app.services) {
                if (onlyRunning && !service.running) continue;
                if (onlyStopped && service.running) continue;
                ComposeDeck.pushLog ("%s %s%s…".printf (verbGerund, service.name, where));
                string? detail = null;
                if (action (service.containerName, out detail)) {
                    changed = true;
                    if (logDone) ComposeDeck.pushLog ("%s %s.".printf (verbPast, service.name));
                } else {
                    failed.append (service.name);
                    if (firstDetail == null) firstDetail = detail;
                    if (logFailed) ComposeDeck.pushLog ("Failed to %s %s%s".printf (
                        verbBase, service.name, detail != null ? ": %s".printf (detail) : ""));
                }
            }
        }

        /*
         * Brings up an app whose containers are missing via compose,
         * logging the given start line. Records the app on failure and
         * reports whether anything changed.
         */
        private static bool composeUpMissing (ComposeApp app, string startLog, ComposeService.LogLineFunc? logger, List<string> failed, out string? detail) {
            ComposeDeck.pushLog (startLog);
            bool changed = ComposeService.composeUp (app.path, out detail, logger);
            if (!changed) failed.append (app.name);
            return changed;
        }

        public static void startApp (ComposeApp app) {
            if (ComposeDeck.state.actionInProgress) return;
            string appName = app.name;
            ComposeDeck.beginAppAction ("Starting %s…".printf (appName), appName);

            int64 startedAt = GLib.get_monotonic_time();
            ComposeDeck.runDetached (() => {
                var failed = new List<string> ();
                bool changed = false;
                var logger = ComposeDeck.makeLogger ();

                bool hasMissing = ComposeDeck.hasMissingContainers (app);

                string? composeDetail = null;
                string? apiDetail = null;
                if (hasMissing) {
                    changed = ComposeDeck.composeUpMissing (app, "Starting %s via compose…".printf (appName), logger, failed, out composeDetail);
                } else {
                    ComposeDeck.runOnServices (app, false, true, "Starting", "Started", "start", ComposeService.startContainer, failed, ref apiDetail, ref changed);
                }

                string? success = changed ? "Started %s".printf (appName) : null;
                string? failureDetail = composeDetail != null ? composeDetail : apiDetail;
                ComposeDeck.finishAppAction (startedAt, ComposeDeck.withDetail (ComposeDeck.formatFailures ("start", failed), failureDetail), success);
                return 0;
            });
        }

        /*
         * Stops an app's containers but keeps them, their networks and
         * other resources for a fast restart. This is the "pause"
         * side of Stop; downApp is the "remove" side.
         */
        public static void stopApp (ComposeApp app) {
            if (ComposeDeck.state.actionInProgress) return;
            string appName = app.name;
            ComposeDeck.beginAppAction ("Stopping %s…".printf (appName), appName);

            int64 startedAt = GLib.get_monotonic_time();
            ComposeDeck.runDetached (() => {
                var failed = new List<string> ();
                string? apiDetail = null;
                bool changed = false;
                ComposeDeck.runOnServices (app, true, false, "Stopping", "Stopped", "stop", ComposeService.stopContainer, failed, ref apiDetail, ref changed);
                string? success = changed ? "Stopped %s".printf (appName) : null;
                ComposeDeck.finishAppAction (startedAt, ComposeDeck.withDetail (ComposeDeck.formatFailures ("stop", failed), apiDetail), success);
                return 0;
            });
        }

        /*
         * Single compose call running off the GTK thread: begin, push one
         * log line, run, then finish with matching failure/success toasts.
         * Covers down, wipe, recreate, rebuild, and teardown without
         * copying the thread boilerplate into each action.
         */
        private delegate bool ComposeRunFunc (string path, out string? detail, ComposeService.LogLineFunc? onLine);

        private static void runSingleComposeOp (ComposeApp app, string actionTitle, string logLine, string failMessage, string successMessage, ComposeRunFunc run) {
            if (ComposeDeck.state.actionInProgress) return;
            string appName = app.name;
            string appPath = app.path;
            ComposeDeck.beginAppAction (actionTitle.printf (appName), appName);

            int64 startedAt = GLib.get_monotonic_time();
            ComposeDeck.runDetached (() => {
                ComposeDeck.pushLog (logLine.printf (appName));
                var logger = ComposeDeck.makeLogger ();
                string? detail = null;
                bool ok = run (appPath, out detail, logger);
                string? error = ok ? null : ComposeDeck.withDetail (failMessage.printf (appName), detail);
                string? success = ok ? successMessage.printf (appName) : null;
                ComposeDeck.finishAppAction (startedAt, error, success);
                return 0;
            });
        }

        /*
         * Takes an app down: compose down --remove-orphans removes its
         * containers and networks (volumes are kept). Start recreates
         * them from the compose file via compose up.
         */
        public static void downApp (ComposeApp app) {
            ComposeDeck.runSingleComposeOp (
                app,
                "Taking down %s…",
                "Taking down %s via compose…",
                "Failed to take down %s",
                "Took down %s",
                ComposeService.composeDown);
        }

        /*
         * Wipes an app (WipeDialog confirms first): compose down
         * --volumes --rmi all removes its containers, networks,
         * named volumes and images, leaving nothing in the engine.
         * Start recreates it from scratch.
         */
        public static void wipeApp (ComposeApp app) {
            ComposeDeck.runSingleComposeOp (
                app,
                "Wiping %s…",
                "Wiping %s via compose (removes containers, volumes and images)…",
                "Failed to wipe %s",
                "Wiped %s",
                ComposeService.composeWipe);
        }

        public static void restartApp (ComposeApp app) {
            if (ComposeDeck.state.actionInProgress) return;
            string appName = app.name;
            ComposeDeck.beginAppAction ("Restarting %s…".printf (appName), appName);

            int64 startedAt = GLib.get_monotonic_time();
            ComposeDeck.runDetached (() => {
                var failed = new List<string> ();
                bool changed = false;
                var logger = ComposeDeck.makeLogger ();

                bool hasMissing = ComposeDeck.hasMissingContainers (app);

                string? composeDetail = null;
                string? apiDetail = null;
                if (hasMissing) {
                    changed = ComposeDeck.composeUpMissing (app, "Recreating missing containers via compose…", logger, failed, out composeDetail);
                } else {
                    ComposeDeck.runOnServices (app, false, false, "Restarting", "Restarted", "restart", ComposeService.restartContainer, failed, ref apiDetail, ref changed);
                }
                string? success = changed ? "Restarted %s".printf (appName) : null;
                string? failureDetail = composeDetail != null ? composeDetail : apiDetail;
                ComposeDeck.finishAppAction (startedAt, ComposeDeck.withDetail (ComposeDeck.formatFailures ("restart", failed), failureDetail), success);
                return 0;
            });
        }

        /*
         * Recreates an app's containers from its compose file, so edits
         * to the file or its .env values take effect. restartApp only
         * restarts the existing containers and never reads the file.
         */
        public static void recreateApp (ComposeApp app) {
            ComposeDeck.runSingleComposeOp (
                app,
                "Recreating %s…",
                "Recreating %s via compose…",
                "Failed to recreate %s",
                "Recreated %s",
                ComposeService.composeRecreate);
        }

        /*
         * Rebuilds the app's images and recreates its containers, so
         * Dockerfile and build context changes take effect too.
         */
        public static void rebuildApp (ComposeApp app) {
            ComposeDeck.runSingleComposeOp (
                app,
                "Rebuilding %s…",
                "Rebuilding %s via compose (this can take a while)…",
                "Failed to rebuild %s",
                "Rebuilt and recreated %s",
                ComposeService.composeRebuild);
        }
        /*
         * Removes the app's containers and networks, then starts it from
         * the compose file again.
         */
        public static void teardownApp (ComposeApp app) {
            ComposeDeck.runSingleComposeOp (
                app,
                "Restarting %s from scratch…",
                "Tearing down %s…",
                "Failed to restart %s from scratch",
                "Restarted %s from scratch",
                ComposeService.composeTeardown);
        }

        /*
         * Environment
         */

        /*
         * Records whether the app has a .env file and how many variables it
         * declares, so the details page can summarize it without reading
         * the file on every render.
         */
        public static void refreshAppEnvironment (ComposeApp app) {
            string path = Logic.EnvDocument.envPath (app.path);
            app.hasEnvFile = File.new_for_path (path).query_exists ();

            string? error;
            var document = Logic.EnvDocument.load (path, out error);
            app.envVarCount = document.entryCount ();
        }

        /*
         * Writes an edited .env document back to the app folder and refreshes
         * the cached summary. Errors are surfaced through State; callers
         * decide whether to report success or recreate the containers.
         */
        public static bool saveEnvDocument (ComposeApp app, Logic.EnvDocument document) {
            string path = Logic.EnvDocument.envPath (app.path);
            string? error;
            if (!document.save (path, out error)) {
                ComposeDeck.state.actionError = error != null
                    ? "Could not save .env: %s".printf (error)
                    : "Could not save .env.";
                ComposeDeck.state.changed ();
                return false;
            }

            foreach (var candidate in ComposeDeck.state.apps) {
                if (candidate.path == app.path) {
                    ComposeDeck.refreshAppEnvironment (candidate);
                }
            }
            ComposeDeck.state.changed ();
            return true;
        }

        /*
         * Opens a host path with the default handler. Used for app
         * folders and compose files; failures are silent because the
         * file manager may be unavailable in the sandbox.
         */
        public static void openPath (string path) {
            try {
                var file = GLib.File.new_for_path (path);
                GLib.AppInfo.launch_default_for_uri (file.get_uri (), null);
            } catch (Error e) {
                warning ("Could not open %s: %s".printf (path, e.message));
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
                if (GLib.File.new_for_path (candidate).query_exists ()) {
                    ComposeDeck.openPath (candidate);
                    return;
                }
            }
        }

        /*
         * Launches a published shortcut through the host so app-mode
         * browsers also work from inside the Flatpak sandbox. Falls
         * back to opening the URL directly.
         */
        public static void launchShortcut (Logic.AppShortcut shortcut) {
            string[] argv = { "flatpak-spawn", "--host", "gio", "launch", shortcut.path };
            try {
                var process = new GLib.Subprocess.newv (argv,
                    GLib.SubprocessFlags.STDOUT_SILENCE | GLib.SubprocessFlags.STDERR_SILENCE);
                if (process.wait_check (null)) return;
            } catch (Error e) {
                // Fall back to opening the URL directly.
            }

            if (shortcut.url == "") {
                ComposeDeck.state.actionError = "Could not open shortcut.";
                ComposeDeck.state.changed ();
                return;
            }

            try {
                GLib.AppInfo.launch_default_for_uri (shortcut.url, null);
            } catch (Error e) {
                ComposeDeck.state.actionError = "Could not open %s".printf (shortcut.url);
                ComposeDeck.state.changed ();
            }
        }

        /*
         * Removes containers belonging to this app's project that are no
         * longer declared in its compose file.
         */
        public static void removeOrphans (ComposeApp app) {
            if (ComposeDeck.state.actionInProgress) return;
            string appName = app.name;
            string appPath = app.path;
            ComposeDeck.beginAppAction ("Removing orphans from %s…".printf (appName), appName);

            int64 startedAt = GLib.get_monotonic_time();
            ComposeDeck.runDetached (() => {
                ComposeDeck.pushLog ("Checking %s for orphan containers…".printf (appName));
                var failed = new List<string> ();
                int removed = 0;
                int orphanCount = 0;

                var declared = ComposeYaml.scanServiceNames (appPath);
                var declaredNames = new HashTable<string, bool> (str_hash, str_equal);
                foreach (var name in declared) declaredNames.insert (name, true);

                // An empty declaration list means the compose files could
                // not be parsed; never treat every container as an orphan then.
                string? queryError = null;
                string? apiDetail = null;
                if (declared.length() > 0) {
                    ComposeDeck.removeOrphansForDeclared (appName, appPath, declaredNames, ref failed, ref apiDetail, ref removed, ref orphanCount, ref queryError);
                }

                string? error = queryError != null
                    ? queryError
                    : ComposeDeck.withDetail (ComposeDeck.formatFailures("remove", failed), apiDetail);
                string? success = null;
                if (error != null) {
                    success = null;
                } else if (orphanCount == 0) {
                    success = "No orphan containers found in %s".printf(appName);
                } else if (removed > 0) {
                    success = "Removed %d orphan%s from %s".printf(
                        removed, removed == 1 ? "" : "s", appName);
                }
                ComposeDeck.finishAppAction(startedAt, error, success);
                return 0;
            });
        }

        /*
         * Queries the engine and removes containers no longer declared.
         * Counts candidates, removals, and failures for the summary.
         */
        private static void removeOrphansForDeclared (string appName, string appPath, HashTable<string, bool> declaredNames, ref List<string> failed, ref string? apiDetail, ref int removed, ref int orphanCount, ref string? queryError) {
            string? sock = ComposeService.activeSocketPath ();
            if (sock == null && !ComposeService.ensureService ()) {
                queryError = "Could not query containers for %s".printf(appName);
                return;
            }
            bool queryOk = false;
            var all = ComposeService.listContainers (ComposeService.activeSocketPath (), out queryOk);
            if (!queryOk) {
                queryError = "Could not query containers for %s".printf(appName);
                return;
            }
            var services = ComposeDeck.selectAppContainers (all, appPath);
            foreach (var service in services) {
                if (service.containerName == "") continue;
                if (declaredNames.contains(service.name)) continue;
                orphanCount++;
                ComposeDeck.pushLog ("Removing orphan %s…".printf (service.name));
                string? detail = null;
                if (ComposeService.removeContainer(service.containerName, out detail)) {
                    removed++;
                    ComposeDeck.pushLog ("Removed orphan %s.".printf (service.name));
                } else {
                    failed.append(service.name);
                    if (apiDetail == null) apiDetail = detail;
                    ComposeDeck.pushLog ("Failed to remove %s%s".printf (
                        service.name, detail != null ? ": %s".printf (detail) : ""));
                }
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
            if (ComposeDeck.state.actionInProgress) return;
            string appName = app.name;
            string appPath = app.path;
            ComposeDeck.beginAppAction ("Allocating ports for %s…".printf (appName), appName);

            int64 startedAt = GLib.get_monotonic_time();
            ComposeDeck.runDetached (() => {
                ComposeDeck.pushLog ("Scanning ports for %s…".printf (appName));
                string? error = null;

                // Ports claimed elsewhere: other apps' .env values and
                // the ports their containers still claim. Stopped
                // containers count too: they can be restarted later.
                var taken = PortAllocator.collectTakenPorts (ComposeDeck.state.apps, appPath);

                // Desired values come from the app's own .env file.
                // ComposeDeck does not read any example file.
                string? envError;
                var document = Logic.EnvDocument.load (Logic.EnvDocument.envPath (appPath), out envError);
                if (envError != null) {
                    error = "Could not read .env: %s".printf (envError);
                    ComposeDeck.finishAppAction (startedAt, error, null);
                    return 0;
                }
                var keys = PortAllocator.portKeys (document);

                if (keys.length () == 0) {
                    ComposeDeck.finishAppAction (startedAt, null, "No PORT_ variables to allocate.");
                    return 0;
                }

                // This app's own live ports are exempt: recreating the
                // app replaces these containers, so they are not
                // conflicts. Stopped containers hold nothing and must
                // not block a move — including this app's own corpse
                // from a failed start.
                var ownLive = PortAllocator.ownLivePorts (app);

                GLib.List<string> assigned;
                string? assignError;
                bool changed = PortAllocator.assignPorts (document, keys, taken, ownLive, out assigned, out assignError);
                if (assignError != null) error = assignError;
                if (error != null) {
                    ComposeDeck.finishAppAction (startedAt, error, null);
                    return 0;
                }

                if (changed && !ComposeDeck.saveEnvDocument (app, document)) {
                    ComposeDeck.finishAppAction (startedAt, ComposeDeck.state.actionError, null);
                    return 0;
                }
                foreach (var assignment in assigned) {
                    ComposeDeck.pushLog ("Allocated %s.".printf (assignment));
                }

                // Dormant apps may still own containers baked with the old
                // bindings; Start would revive those instead of creating
                // fresh ones, so remove them now. Volumes are untouched.
                List<string> stale = new List<string> ();
                string? apiDetail = null;
                bool cleaned = false;
                if (changed && !app.running) {
                    cleaned = ComposeDeck.removeStaleContainers (app, out stale, out apiDetail);
                }
                if (stale.length () > 0) {
                    error = ComposeDeck.withDetail (
                        "Allocated ports but could not remove old containers: %s.".printf (ComposeDeck.joinNames (stale)), apiDetail);
                }
                ComposeDeck.finishPortAllocation (appName, appPath, app, assigned, changed, cleaned, startedAt, error);
                return 0;
            });
        }

        /*
         * Removes containers baked with the old bindings so Start cannot
         * revive them instead of creating fresh ones. Volumes are
         * untouched. Returns whether anything was removed.
         */
        private static bool removeStaleContainers (ComposeApp app, out List<string> stale, out string? apiDetail) {
            stale = new List<string> ();
            apiDetail = null;
            bool cleaned = false;
            foreach (var svc in app.services) {
                if (svc.containerName == "") continue;
                ComposeDeck.pushLog ("Removing stale %s…".printf (svc.name));
                string? detail = null;
                if (ComposeService.removeContainer (svc.containerName, out detail)) {
                    cleaned = true;
                } else {
                    stale.append (svc.name);
                    if (apiDetail == null) apiDetail = detail;
                }
            }
            return cleaned;
        }

        /*
         * Recreates a running app so new ports apply, then reports the
         * allocation with a counted success or the first error.
         */
        private static void finishPortAllocation (string appName, string appPath, ComposeApp app, GLib.List<string> assigned, bool changed, bool cleaned, int64 startedAt, string? error) {
            string? finalError = error;
            string? success = null;
            if (finalError == null && changed && app.running) {
                ComposeDeck.pushLog ("Recreating %s so new ports apply…".printf (appName));
                var logger = ComposeDeck.makeLogger ();
                string? detail = null;
                if (!ComposeService.composeRecreate (appPath, out detail, logger)) {
                    finalError = ComposeDeck.withDetail ("Allocated ports but failed to recreate %s.".printf (appName), detail);
                }
            }
            if (finalError == null && changed) {
                string summary = ComposeDeck.joinNames (assigned, ", ");
                if (app.running) {
                    success = "Allocated ports and recreated %s: %s.".printf (appName, summary);
                } else if (cleaned) {
                    success = "Allocated ports for %s: %s. Old containers removed; applies on next start.".printf (appName, summary);
                } else {
                    success = "Allocated ports for %s: %s. Applies on next start.".printf (appName, summary);
                }
            } else if (finalError == null) {
                success = "All ports for %s are already free.".printf (appName);
            }
            ComposeDeck.finishAppAction (startedAt, finalError, success);
        }

        /*
         * Per-app step of a bulk action. Reports through ctx: append
         * failures to ctx.failed (first engine detail wins), bump
         * ctx.affected when the app changed.
         */
        private delegate void BulkPerApp (ComposeApp app, BulkContext ctx);

        private class BulkContext : GLib.Object {
            public List<string> failed = new List<string> ();
            public string? firstDetail = null;
            public int affected = 0;
            public ComposeService.LogLineFunc? logger = null;
        }

        /*
         * Shared runner for bulk actions: same guard, title with empty
         * app scope (bulk logs show everywhere), detached worker, and
         * "%s %d app(s)" success plus failures-with-detail error.
         * The per-app step keeps its own log lines and failure names.
         */
        private static void runBulkAction (string title, string successNoun, string failVerb, bool needLogger, BulkPerApp perApp) {
            if (ComposeDeck.state.actionInProgress) return;
            ComposeDeck.beginAppAction (title, "");

            int64 startedAt = GLib.get_monotonic_time();
            ComposeDeck.runDetached (() => {
                var ctx = new BulkContext ();
                if (needLogger) ctx.logger = ComposeDeck.makeLogger ();
                foreach (var app in ComposeDeck.state.apps) {
                    perApp (app, ctx);
                }
                string? success = ctx.affected > 0
                    ? "%s %d app%s".printf (successNoun, ctx.affected, ctx.affected == 1 ? "" : "s")
                    : null;
                ComposeDeck.finishAppAction (startedAt, ComposeDeck.withDetail (ComposeDeck.formatFailures (failVerb, ctx.failed), ctx.firstDetail), success);
                return 0;
            });
        }

        public static void startAllApps () {
            ComposeDeck.runBulkAction ("Starting all apps…", "Started", "start", true, (app, ctx) => {
                string appName = app.name;
                bool changed = false;

                bool hasMissing = ComposeDeck.hasMissingContainers (app);

                if (hasMissing) {
                    string? detail = null;
                    changed = ComposeDeck.composeUpMissing (app, "Starting %s via compose…".printf (appName), ctx.logger, ctx.failed, out detail);
                    if (!changed) {
                        if (ctx.firstDetail == null) ctx.firstDetail = detail;
                    } else {
                        ComposeDeck.pushLog ("Started %s.".printf (appName));
                    }
                } else {
                    ComposeDeck.runOnServices (app, false, true, "Starting", "Started", "start", ComposeService.startContainer, ctx.failed, ref ctx.firstDetail, ref changed, appName, false, false);
                }
                if (changed) ctx.affected++;
            });
        }

        public static void stopAllApps () {
            ComposeDeck.runBulkAction ("Stopping all apps…", "Stopped", "stop", false, (app, ctx) => {
                bool changed = false;
                ComposeDeck.runOnServices (app, true, false, "Stopping", "Stopped", "stop", ComposeService.stopContainer, ctx.failed, ref ctx.firstDetail, ref changed, app.name, false, false);
                if (changed) ctx.affected++;
            });
        }

        public static void downAllApps () {
            ComposeDeck.runBulkAction ("Taking down all apps…", "Took down", "take down", true, (app, ctx) => {
                if (!app.hasContainers) return;
                ComposeDeck.pushLog ("Taking down %s via compose…".printf (app.name));
                string? detail = null;
                if (ComposeService.composeDown (app.path, out detail, ctx.logger)) {
                    ctx.affected++;
                } else {
                    ctx.failed.append (app.name);
                    if (ctx.firstDetail == null) ctx.firstDetail = detail;
                }
            });
        }

        public static void restartAllApps () {
            ComposeDeck.runBulkAction ("Restarting all apps…", "Restarted", "restart", true, (app, ctx) => {
                string appName = app.name;
                bool changed = false;

                bool hasMissing = ComposeDeck.hasMissingContainers (app);

                if (hasMissing) {
                    string? detail = null;
                    changed = ComposeDeck.composeUpMissing (app, "Starting %s via compose…".printf (appName), ctx.logger, ctx.failed, out detail);
                    if (!changed && ctx.firstDetail == null) ctx.firstDetail = detail;
                } else {
                    ComposeDeck.runOnServices (app, false, false, "Restarting", "Restarted", "restart", ComposeService.restartContainer, ctx.failed, ref ctx.firstDetail, ref changed, appName, false, false);
                }
                if (changed) ctx.affected++;
            });
        }


    }
}
