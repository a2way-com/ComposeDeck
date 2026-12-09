namespace Logic {
    /*
     * DiscoveryBuilder — turns the engine's container list and an
     * app folder into one ComposeApp: declared services, orphans,
     * compose enrichment, counts, ordering and environment summary.
     */
    internal class DiscoveryBuilder {
        /*
         * Builds one discovered app: declared services, orphans,
         * enrichment, counts, ordering, and environment summary.
         * Returns null when the folder holds no compose project.
         */
        internal static ComposeApp? buildApp (string entry, string path, GLib.List<AppService> allContainers,
            bool queryOk, GLib.HashTable<string, bool> failedPaths) {
            if (!queryOk) {
                failedPaths.insert(path, true);
            }
            var declared = ComposeYaml.scanServiceNames(path);
            var declaredNames = DiscoveryBuilder.declaredNameSet(declared);
            var services = DiscoveryBuilder.selectAppContainers(allContainers, path);
            int orphanCount = DiscoveryBuilder.markOrphans(services, declared, declaredNames);
            DiscoveryBuilder.appendMissingServices(ref services, declared);
            ComposeEnrichment.enrichDeclaredServices(path, services);
            int runningCount = DiscoveryBuilder.countRunning(services);
            var app = new ComposeApp(entry, path, runningCount > 0);
            app.projectName = DiscoveryBuilder.resolveProjectName(path, services);
            app.runningCount = runningCount;
            app.serviceCount = (int) services.length();
            app.orphanCount = orphanCount;
            app.services = (owned) services;
            DiscoveryBuilder.sortServicesAlphabetically(ref app.services);
            unowned GLib.List<AppService> current = app.services;
            app.services = DiscoveryBuilder.orderByComposeFile(current, declared);
            Discovery.refreshAppEnvironment(app);
            return app;
        }

        /*
         * Indexes declared service names for membership checks below.
         */
        private static GLib.HashTable<string, bool> declaredNameSet (GLib.List<string> declared) {
            var declaredNames = new GLib.HashTable<string, bool>(GLib.str_hash, GLib.str_equal);
            foreach (var name in declared) {
                declaredNames.insert(name, true);
            }
            return declaredNames;
        }

        /*
         * Flags containers whose service is no longer in the compose
         * file as orphans; they stay visible until removed. Returns
         * the orphan count.
         */
        private static int markOrphans (GLib.List<AppService> services, GLib.List<string> declared,
            GLib.HashTable<string, bool> declaredNames) {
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
            return orphanCount;
        }

        /*
         * Adds "Not created" entries for declared services the engine
         * knows nothing about yet, so they can be surfaced and created.
         */
        private static void appendMissingServices (ref GLib.List<AppService> services, GLib.List<string> declared) {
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
        }

        /*
         * Counts the running services of one app.
         */
        private static int countRunning (GLib.List<AppService> services) {
            int runningCount = 0;
            foreach (var svc in services) {
                if (svc.running) {
                    runningCount++;
                }
            }
            return runningCount;
        }

        /*
         * Picks the live project label when anything runs, falling back
         * to the compose file project name for dormant apps.
         */
        private static string resolveProjectName (string path, GLib.List<AppService> services) {
            foreach (var svc in services) {
                if (svc.projectLabel != "") {
                    return svc.projectLabel;
                }
            }
            return ComposeFiles.composeProjectName(path);
        }

        /*
         * Sorts services alphabetically as the fallback order.
         */
        private static void sortServicesAlphabetically (ref GLib.List<AppService> services) {
            services.sort((a, b) => {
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
         * Reorders services by compose file order; unknown services
         * stay in the alphabetical fallback order.
         */
        private static GLib.List<AppService> orderByComposeFile (GLib.List<AppService> services,
            GLib.List<string> declared) {
            var ordered = new GLib.List<AppService>();
            var used = new GLib.HashTable<string, bool>(GLib.str_hash, GLib.str_equal);
            foreach (var name in declared) {
                foreach (var svc in services) {
                    if (svc.name == name && !used.contains(name)) {
                        ordered.append(svc);
                        used.insert(name, true);
                        break;
                    }
                }
            }
            foreach (var svc in services) {
                if (!used.contains(svc.name)) {
                    ordered.append(svc);
                }
            }
            return ordered;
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
            string? filePath = ComposeFiles.composeFilePath(path);
            if (filePath == null) {
                return mine;
            }
            foreach (var svc in all) {
                if (DiscoveryBuilder.originMatches(svc, path, filePath)) {
                    mine.append(svc);
                }
            }
            return mine;
        }
    }
}
