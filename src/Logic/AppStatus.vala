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
                return NEVER;
            }
            if (runningCount == serviceCount) {
                return RUNNING;
            }
            if (runningCount > 0) {
                return PARTIAL;
            }
            return STOPPED;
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
