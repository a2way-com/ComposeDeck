
namespace Logic {
    /*
     * BulkActions — user-triggered actions over all apps. Each step
     * runs through ActionRunner's shared bulk runner; the class owns
     * no global state itself.
     */
    public class BulkActions {
        /*
         * Bulk start or restart of one app: compose up when containers
         * are missing, otherwise the per-service API call. startAll
         * additionally logs the compose success; restartAll stays quiet
         * there to match its single-app counterpart's terser log.
         */
        private static void startOrRestartOne (ComposeApp app, BulkContext ctx, bool onlyStopped,
            string verbGerund, string verbPast, string verbBase, ActionRunner.ContainerAction action, bool logStarted) {
            string appName = app.name;
            bool changed = false;

            bool hasMissing = app.hasMissingContainers;

            if (hasMissing) {
                string? detail = null;
                changed = ActionRunner.composeUpMissing(app, "Starting %s via compose…".printf(appName), ctx.logger,
                    ctx.failed, out detail);
                if (!changed) {
                    if (ctx.firstDetail == null) {
                        ctx.firstDetail = detail;
                    }
                } else if (logStarted) {
                    ActionRunner.pushLog("Started %s.".printf(appName));
                }
            } else {
                ActionRunner.runOnServices(app, false, onlyStopped, verbGerund, verbPast, verbBase, action, ctx.failed,
                    ref ctx.firstDetail, ref changed, appName, false, false);
            }
            if (changed) {
                ctx.affected++;
                ActionRunner.startReadiness(appName, app);
            }
        }

        public static void startAllApps () {
            ActionRunner.runBulkAction("Starting all apps…", "Started", "start", true, (app, ctx) => {
                BulkActions.startOrRestartOne(app, ctx, true, "Starting", "Started", "start", ContainerApi.startContainer, true);
            });
        }

        public static void stopAllApps () {
            ActionRunner.runBulkAction("Stopping all apps…", "Stopped", "stop", false, (app, ctx) => {
                bool changed = false;
                ActionRunner.runOnServices(app, true, false, "Stopping", "Stopped", "stop", ContainerApi.stopContainer,
                    ctx.failed, ref ctx.firstDetail, ref changed, app.name, false, false);
                if (changed) {
                    ctx.affected++;
                }
            });
        }

        public static void downAllApps () {
            ActionRunner.runBulkAction("Taking down all apps…", "Took down", "take down", true, (app, ctx) => {
                if (!app.hasContainers) {
                    return;
                }
                ActionRunner.pushLog("Taking down %s via compose…".printf(app.name));
                string? detail = null;
                if (ComposeRunner.composeDown(app.path, out detail, ctx.logger)) {
                    ctx.affected++;
                } else {
                    ctx.failed.append(app.name);
                    if (ctx.firstDetail == null) {
                        ctx.firstDetail = detail;
                    }
                }
            });
        }

        public static void restartAllApps () {
            ActionRunner.runBulkAction("Restarting all apps…", "Restarted", "restart", true, (app, ctx) => {
                BulkActions.startOrRestartOne(app, ctx, false, "Restarting", "Restarted", "restart", ContainerApi.restartContainer,
                    false);
            });
        }
    }
}
