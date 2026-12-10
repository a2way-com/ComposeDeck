namespace Logic {
    /*
     * AppStatus — single place for app/service status colors and labels.
     * Hex colors and "Never started / Running / All stopped" strings were
     * previously copied across AppRow, OverviewCard, AppDetailsPage,
     * OverviewPage and AppServiceSection.
     */
    public class AppStatus {
        public const string RUNNING = "#4CAF50";
        public const string STOPPED = "#F44336";
        public const string PARTIAL = "#FFA500";
        public const string NEVER = "#9E9E9E";

        public static string dotColorForCounts (int serviceCount, int runningCount) {
            if (serviceCount == 0) {
                return AppStatus.NEVER;
            }
            if (runningCount == serviceCount) {
                return AppStatus.RUNNING;
            }
            if (runningCount > 0) {
                return AppStatus.PARTIAL;
            }
            return AppStatus.STOPPED;
        }

        public static string labelForCounts (int serviceCount, int runningCount) {
            if (serviceCount == 0) {
                return "Never started";
            }
            if (runningCount == serviceCount) {
                return "Running";
            }
            if (runningCount > 0) {
                return "%d of %d running".printf(runningCount, serviceCount);
            }
            return "All stopped";
        }

        /*
         * App-level status: the running action verb wins, then the
         * published-port probe, then the plain container counts.
         * Engine healthchecks are deliberately not consulted; they are
         * unreliable on hosts where the scheduler cannot enter the
         * container.
         */
        public static string labelForApp (ComposeApp app, string actionLabel, string readiness) {
            if (actionLabel != "") {
                return actionLabel;
            }
            if (app.running) {
                if (readiness == State.READINESS_CHECKING) {
                    return "Starting";
                }
                if (readiness == State.READINESS_UNREACHABLE) {
                    return "Not reachable";
                }
                if (readiness == State.READINESS_PARTIAL) {
                    return "Partly reachable";
                }
            }
            return AppStatus.labelForCounts(app.serviceCount, app.runningCount);
        }

        public static string dotColorForApp (ComposeApp app, string actionLabel, string readiness) {
            if (actionLabel != "") {
                return AppStatus.PARTIAL;
            }
            if (app.running && (readiness == State.READINESS_CHECKING
                || readiness == State.READINESS_UNREACHABLE
                || readiness == State.READINESS_PARTIAL)) {
                return AppStatus.PARTIAL;
            }
            return AppStatus.dotColorForCounts(app.serviceCount, app.runningCount);
        }

        /*
         * Per-service dot: running is green unless the app's published
         * ports are still being probed or did not answer.
         */
        public static string dotColorForService (AppService service, string readiness) {
            if (!service.running) {
                return service.statusText == "Not created" ? AppStatus.NEVER : AppStatus.STOPPED;
            }
            if (readiness == State.READINESS_CHECKING || readiness == State.READINESS_UNREACHABLE
                || readiness == State.READINESS_PARTIAL) {
                return AppStatus.PARTIAL;
            }
            return AppStatus.RUNNING;
        }

        public static int rankForCounts (int serviceCount, int runningCount) {
            if (serviceCount == 0) {
                return 2;
            }
            if (runningCount == serviceCount) {
                return 0;
            }
            if (runningCount > 0) {
                return 1;
            }
            return 2;
        }

        public static string rankLabelForCounts (int serviceCount, int runningCount) {
            if (serviceCount == 0) {
                return "never started";
            }
            if (runningCount == serviceCount) {
                return "running";
            }
            if (runningCount > 0) {
                return "%d of %d services running".printf(runningCount, serviceCount);
            }
            return "stopped";
        }

        /*
         * "Updated just now / %d s ago / %d min ago" caption shared by the
         * overview and details pages.
         */
        public static string freshnessLabel (int64 lastUpdated) {
            if (lastUpdated == 0) {
                return "";
            }
            int64 now = GLib.get_monotonic_time() / 1000 / 1000;
            int64 age = now - lastUpdated;
            if (age <= 1) {
                return "Updated just now";
            }
            if (age < 60) {
                return "Updated %d s ago".printf((int) age);
            }
            return "Updated %d min ago".printf((int) (age / 60));
        }
    }
}
