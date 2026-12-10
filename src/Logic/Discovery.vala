
namespace Logic {
    /*
     * Discovery — finds compose projects under the apps folder,
     * enriches them with engine state, and publishes the result to
     * State. Runs on a worker thread; overlapping requests collapse
     * into one follow-up refresh. Extracted from ComposeDeck so
     * orchestration stays in action code and discovery stays here.
     */
    public class Discovery {
        private static int64 lastPoll = 0;

        /*
         * Rediscovery timer: re-runs discovery once the configured
         * refresh interval has elapsed since the last poll.
         */
        public static void startPolling () {
            GLib.Timeout.add_seconds(1, () => {
                int64 now = GLib.get_monotonic_time() / 1000 / 1000;
                if (now - Discovery.lastPoll >= Application.getState().refreshInterval) {
                    Discovery.lastPoll = now;
                    Discovery.discoverApps();
                }
                return true;
            });
        }

        /*
         * Blocking discovery: scans ~/Apps/ and queries the container engine
         * for every app. Always runs off the GTK main thread. reachable is
         * false when the engine could not be queried; failedPaths then names
         * the apps whose last known state must be kept.
         */
        public static bool fetchApps (out GLib.List<ComposeApp> apps, GLib.HashTable<string, bool> failedPaths) {
            apps = new GLib.List<ComposeApp>();
            string appsDir = Application.getState().appsDir;
            GLib.List<AppService> allContainers;
            bool queryOk;
            bool reachable = Discovery.probeEngineContainers(out allContainers, out queryOk);
            Discovery.scanAppsDirectory(appsDir, allContainers, queryOk, failedPaths, ref apps);
            Discovery.sortAppsByName(ref apps);
            return reachable;
        }

        /*
         * Probes the engine once and lists every container unfiltered;
         * each app picks its own containers from the origin labels
         * below. Returns reachability; an unreachable engine makes
         * every app look empty.
         */
        private static bool probeEngineContainers (out GLib.List<AppService> allContainers, out bool queryOk) {
            bool reachable = Engine.ensureService();
            allContainers = Engine.listContainers(out queryOk);
            return reachable;
        }

        /*
         * Scans the apps folder for compose projects, skipping hidden
         * entries, non-directories and folders without a compose
         * file. A missing folder simply yields no apps.
         */
        private static void scanAppsDirectory (string appsDir, GLib.List<AppService> allContainers, bool queryOk,
            GLib.HashTable<string, bool> failedPaths, ref GLib.List<ComposeApp> apps) {
            try {
                var handle = GLib.Dir.open(appsDir);
                string? entry;
                uint seen = 0;
                while ((entry = handle.read_name()) != null) {
                    seen++;
                    var app = Discovery.tryBuildApp(appsDir, entry, allContainers, queryOk, failedPaths);
                    if (app != null) {
                        apps.append(app);
                    }
                }
                GLib.debug("ComposeDeck: folder '%s' had %u entries, kept %u apps".printf(appsDir, seen,
                    apps.length()));
            } catch (GLib.Error e) {
                GLib.warning("ComposeDeck: cannot scan apps folder '%s': %s".printf(appsDir, e.message));
            }
        }

        /*
         * Builds one app from a folder entry, or null when the entry
         * is not a compose project directory.
         */
        private static ComposeApp? tryBuildApp (string appsDir, string? entry, GLib.List<AppService> allContainers,
            bool queryOk, GLib.HashTable<string, bool> failedPaths) {
            if (entry == null || entry.has_prefix(".")) {
                return null;
            }
            string path = appsDir + "/" + entry;
            var file = GLib.File.new_for_path(path);
            var kind = file.query_file_type(GLib.FileQueryInfoFlags.NONE);
            if (kind != GLib.FileType.DIRECTORY) {
                GLib.debug("ComposeDeck: skipped '%s' (not a directory, type %d)".printf(path, (int) kind));
                return null;
            }
            string? compose = ComposeFiles.composeFilePath(path);
            if (compose == null) {
                GLib.debug("ComposeDeck: skipped '%s' (no compose.yaml/yml found)".printf(path));
                return null;
            }
            GLib.debug("ComposeDeck: kept '%s' via %s".printf(path, compose));
            return DiscoveryBuilder.buildApp(entry, path, allContainers, queryOk, failedPaths);
        }

        /*
         * Sorts apps by name for a stable sidebar.
         */
        private static void sortAppsByName (ref GLib.List<ComposeApp> apps) {
            apps.sort((a, b) => {
                if (a.name < b.name) {
                    return -1;
                }
                if (a.name > b.name) {
                    return 1;
                }
                return 0;
            });
        }

        /*
         * Applies a completed discovery on the GTK main thread. Apps whose
         * engine query failed keep their previous object, so a transient
         * engine outage does not render every container as stopped.
         */
        public static void applyApps (GLib.List<ComposeApp> apps, GLib.HashTable<string, bool> failedPaths,
            bool reachable) {
            var previous = new GLib.HashTable<string, ComposeApp>(GLib.str_hash, GLib.str_equal);
            foreach (var app in Application.getState().apps) {
                previous.insert(app.path, app);
            }

            var merged = new GLib.List<ComposeApp>();
            foreach (var app in apps) {
                ComposeApp? old = previous.lookup(app.path);
                if (old != null && failedPaths.contains(app.path)) {
                    merged.append(old);
                } else {
                    merged.append(app);
                }
            }

            Application.getState().apps = (owned) merged;
            Application.getState().engineReachable = reachable;
            Application.getState().lastUpdated = GLib.get_monotonic_time() / 1000 / 1000;

            string? selectedPath = (Application.getState().selectedApp != null)
                ? Application.getState().selectedApp.path
                : null;
            if (selectedPath != null) {
                ComposeApp? found = null;
                foreach (var app in Application.getState().apps) {
                    if (app.path == selectedPath) { found = app; break; }
                }
                Application.getState().selectedApp = found;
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
            Discovery.lastPoll = GLib.get_monotonic_time() / 1000 / 1000;
            Discovery.refreshMutex.lock();
            if (Discovery.refreshInProgress) {
                Discovery.refreshQueued = true;
                Discovery.refreshMutex.unlock();
                return;
            }
            Discovery.refreshInProgress = true;
            Discovery.refreshMutex.unlock();

            ActionRunner.runDetached(() => {
                return Discovery.discoverAppsInBackground();
            });
        }

        /*
         * Runs one discovery pass on a worker thread: fetch every app,
         * then publish the result on the GTK main thread. A queued
         * follow-up refresh runs right after this one.
         */
        private static int discoverAppsInBackground () {
            var failedPaths = new GLib.HashTable<string, bool>(GLib.str_hash, GLib.str_equal);
            GLib.List<ComposeApp> apps;
            bool reachable = Discovery.fetchApps(out apps, failedPaths);

            bool scheduleAgain = false;
            GLib.MainContext.default().invoke(() => {
                Discovery.applyApps((owned) apps, failedPaths, reachable);
                Application.getState().changed();

                Discovery.refreshMutex.lock();
                if (Discovery.refreshQueued) {
                    Discovery.refreshQueued = false;
                    scheduleAgain = true;
                }
                Discovery.refreshInProgress = false;
                Discovery.refreshMutex.unlock();

                if (scheduleAgain) {
                    Discovery.discoverApps();
                }
                return false;
            });
            return 0;
        }

        /*
         * Records whether the app has a .env file and how many variables it
         * declares, so the details page can summarize it without reading
         * the file on every render.
         */
        public static void refreshAppEnvironment (ComposeApp app) {
            string path = EnvDocument.envPath(app.path);
            app.hasEnvFile = GLib.File.new_for_path(path).query_exists();

            string? error;
            var document = EnvDocument.load(path, out error);
            app.envVarCount = document.entryCount();
        }

    }
}
