namespace Logic {
    /*
     * OrphanActions — removes containers belonging to an app's
     * compose project that are no longer declared in its compose
     * file, and reports the outcome in State.
     */
    public class OrphanActions {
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
                return OrphanActions.removeOrphansJob(app, appName, appPath, startedAt);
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
                OrphanActions.removeOrphansForDeclared(appName, appPath, declaredNames, ref failed, ref apiDetail, ref removed,
                    ref orphanCount, ref queryError);
            }
            OrphanActions.finishOrphanRemoval(startedAt, failed, apiDetail, removed, orphanCount, appName, queryError);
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
            var all = OrphanActions.queryAppContainers(appName, out error);
            if (all == null) {
                queryError = error;
                return;
            }
            var services = DiscoveryBuilder.selectAppContainers(all, appPath);
            foreach (var service in services) {
                if (service.containerName == "") {
                    continue;
                }
                if (declaredNames.contains(service.name)) {
                    continue;
                }
                orphanCount++;
                OrphanActions.removeOrphanService(service, ref failed, ref apiDetail, ref removed);
            }
        }

        /*
         * Lists every container once for the orphan scan. Null with an
         * error message when the engine cannot be queried.
         */
        private static GLib.List<AppService>? queryAppContainers (string appName, out string? queryError) {
            queryError = null;
            bool queryOk = false;
            var all = Engine.listContainers(out queryOk);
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
    }
}
