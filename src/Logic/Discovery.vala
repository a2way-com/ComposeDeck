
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
                if (now - lastPoll >= Application.getState().refreshInterval) {
                    lastPoll = now;
                    discoverApps();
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

            // Probe the engine once; if it's unreachable every app looks empty.
            bool reachable = ComposeService.ensureService();
            string? sock = reachable ? ComposeService.activeSocketPath() : null;

            /*
             * One unfiltered container list serves every app; each app
             * picks its own containers from the origin labels below.
             */
            bool queryOk = false;
            var allContainers = ContainerApi.listContainers(sock, out queryOk);

            try {
                var handle = GLib.Dir.open(appsDir);
                string? entry;
                while ((entry = handle.read_name()) != null) {
                    if (entry == null || entry.has_prefix(".")) {
                        continue;
                    }
                    string path = appsDir + "/" + entry;
                    var file = GLib.File.new_for_path(path);
                    if (file.query_file_type(FileQueryInfoFlags.NOFOLLOW_SYMLINKS) != FileType.DIRECTORY) {
                        continue;
                    }
                    if (ComposeYaml.composeFilePath(path) == null) {
                        continue;
                    }

                    var app = buildApp(entry, path, allContainers, queryOk, failedPaths);
                    if (app != null) {
                        apps.append(app);
                    }
                }
            } catch (GLib.Error e) {
                // ~/Apps/ may not exist yet
            }

            apps.sort((a, b) => {
                if (a.name < b.name) {
                    return -1;
                }
                if (a.name > b.name) {
                    return 1;
                }
                return 0;
            });
            return reachable;
        }
        /*
         * Builds one discovered app: declared services, orphans,
         * enrichment, counts, ordering, and environment summary.
         * Returns null when the folder holds no compose project.
         */
        private static ComposeApp? buildApp (string entry, string path, GLib.List<AppService> allContainers, bool queryOk, GLib.HashTable<string, bool> failedPaths) {
            if (!queryOk) {
                failedPaths.insert(path, true);
            }

            /*
             * Services declared in the compose files but with no
             * container yet, so they can be surfaced and created.
             */
            var declared = ComposeYaml.scanServiceNames(path);
            var declaredNames = new GLib.HashTable<string, bool>(GLib.str_hash, GLib.str_equal);
            foreach (var name in declared) {
                declaredNames.insert(name, true);
            }

            var services = selectAppContainers(allContainers, path);

            /*
             * Containers whose service is no longer in the compose
             * file are orphans; keep them visible until removed.
             */
            int orphanCount = 0;
            foreach (var svc in services) {
                if (declared.length() == 0 || svc.containerName == "") {
                    continue;
                }
                if (declaredNames.contains(svc.name)) {
                    continue;
                }
                svc.orphan = true;
                orphanCount++;
            }

            var existingNames = new GLib.HashTable<string, bool>(GLib.str_hash, GLib.str_equal);
            foreach (var svc in services) {
                existingNames.insert(svc.name, true);
            }
            foreach (var name in declared) {
                if (!existingNames.contains(name)) {
                    var missing = new AppService(name, false);
                    missing.statusText = "Not created";
                    services.append(missing);
                }
            }

            /*
             * Declared image and ports for services the engine
             * knows nothing about yet, so a never-run app still
             * shows checkable rows and shortcut actions.
             */
            ComposeYaml.enrichDeclaredServices(path, services);

            int runningCount = 0;
            foreach (var svc in services) {
                if (svc.running) {
                    runningCount++;
                }
            }
            bool anyRunning = runningCount > 0;
            var app = new ComposeApp(entry, path, anyRunning);

            /*
             * The live project label when anything runs, the file
             * fallback for dormant apps.
             */
            string projectName = "";
            foreach (var svc in services) {
                if (svc.projectLabel != "") {
                    projectName = svc.projectLabel;
                    break;
                }
            }
            if (projectName == "") {
                projectName = ComposeYaml.composeProjectName(path);
            }
            app.projectName = projectName;
            app.runningCount = runningCount;
            app.serviceCount = (int) services.length();
            app.orphanCount = orphanCount;
            app.services = (owned) services;
            app.services.sort((a, b) => {
                if (a.name < b.name) {
                    return -1;
                }
                if (a.name > b.name) {
                    return 1;
                }
                return 0;
            });

            /*
             * Reorder by compose file order; unknown services stay
             * in the alphabetical fallback order.
             */
            if (declared.length() > 0) {
                var ordered = new GLib.List<AppService>();
                var used = new GLib.HashTable<string, bool>(GLib.str_hash, GLib.str_equal);
                foreach (var name in declared) {
                    foreach (var svc in app.services) {
                        if (svc.name == name && !used.contains(name)) {
                            ordered.append(svc);
                            used.insert(name, true);
                            break;
                        }
                    }
                }
                foreach (var svc in app.services) {
                    if (!used.contains(svc.name)) {
                        ordered.append(svc);
                    }
                }
                app.services = (owned) ordered;
            }

            refreshAppEnvironment(app);
            return app;
        }

        /*
         * Whether an engine container belongs to one app directory:
         * any of its compose files lives there, or it runs with that
         * directory as its working directory.
         */
        private static bool originMatches (AppService svc, string path, string filePath) {
            if (svc.workingDir != "" && svc.workingDir == path) {
                return true;
            }
            if (svc.configFiles == "") {
                return false;
            }
            foreach (var entry in svc.configFiles.split(",")) {
                string file = entry.strip();
                if (file == "") {
                    continue;
                }
                if (file == filePath) {
                    return true;
                }
                if (GLib.Path.get_dirname(file) == path) {
                    return true;
                }
            }
            return false;
        }

        /*
         * Splits the engine's container list into one app's services.
         * Origin labels decide; engines without them simply show
         * their services as not created.
         */
        public static GLib.List<AppService> selectAppContainers (GLib.List<AppService> all, string path) {
            var mine = new GLib.List<AppService>();
            string? filePath = ComposeYaml.composeFilePath(path);
            if (filePath == null) {
                return mine;
            }
            foreach (var svc in all) {
                if (originMatches(svc, path, filePath)) {
                    mine.append(svc);
                }
            }
            return mine;
        }

        /*
         * Applies a completed discovery on the GTK main thread. Apps whose
         * engine query failed keep their previous object, so a transient
         * engine outage does not render every container as stopped.
         */
        public static void applyApps (GLib.List<ComposeApp> apps, GLib.HashTable<string, bool> failedPaths, bool reachable) {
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

            string? selectedPath = (Application.getState().selectedApp != null) ? Application.getState().selectedApp.path : null;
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
            lastPoll = GLib.get_monotonic_time() / 1000 / 1000;
            refreshMutex.lock();
            if (refreshInProgress) {
                refreshQueued = true;
                refreshMutex.unlock();
                return;
            }
            refreshInProgress = true;
            refreshMutex.unlock();

            ActionRunner.runDetached(() => {
                var failedPaths = new GLib.HashTable<string, bool>(GLib.str_hash, GLib.str_equal);
                GLib.List<ComposeApp> apps;
                bool reachable = fetchApps(out apps, failedPaths);

                bool scheduleAgain = false;
                GLib.MainContext.default().invoke(() => {
                    applyApps((owned) apps, failedPaths, reachable);
                    Application.getState().changed();

                    refreshMutex.lock();
                    if (refreshQueued) {
                        refreshQueued = false;
                        scheduleAgain = true;
                    }
                    refreshInProgress = false;
                    refreshMutex.unlock();

                    if (scheduleAgain) {
                        discoverApps();
                    }
                    return false;
                });
                return 0;
            });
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
