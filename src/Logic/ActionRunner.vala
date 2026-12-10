
namespace Logic {
    /*
     * ActionRunner — shared machinery for app actions: busy state and
     * log plumbing, background threads, failure toasts, per-service
     * and single-compose runners, and the bulk-action runner. Used by
     * the single- and bulk-action entry points; owns no apps itself.
     */
    public class ActionRunner {
        public const int64 MIN_VISIBLE_MS = 700;
        private const uint HEARTBEAT_INTERVAL_MS = 5000;
        private const int64 HEARTBEAT_QUIET_US = 5000000;
        private const int64 HEARTBEAT_CALM_QUIET_US = 15000000;
        private const int HEARTBEAT_CALM_AFTER_S = 60;

        private static uint heartbeatSource = 0;
        private static int64 heartbeatStartedAt = 0;
        private static int64 heartbeatLastLineAt = 0;
        private static string lastPushedLine = "";

        public delegate bool ContainerAction (string containerName, out string? detail);

        /*
         * Per-app step of a bulk action. Reports through ctx: append
         * failures to ctx.failed (first engine detail wins), bump
         * ctx.affected when the app changed.
         */
        public delegate void BulkPerApp (ComposeApp app, BulkContext ctx);

        /*
         * Marks a user-triggered app action as running. The details page
         * renders its spinner and button visibility from this flag, and
         * the progress log renders title and streamed lines from it.
         * appLabel scopes the log: an app name for single-app actions,
         * "" for bulk actions shown everywhere.
         */
        public static void beginAppAction (string title, string appLabel) {
            Application.getState().actionInProgress = true;
            Application.getState().actionTitle = title;
            Application.getState().actionApp = appLabel;
            Application.getState().actionLog = "";
            ActionRunner.lastPushedLine = "";
            Application.getState().actionStatus = ActionRunner.statusLabelFor(title);
            Application.getState().actionError = null;
            Application.getState().actionSuccess = null;
            if (appLabel == "") {
                Application.getState().clearAllReadiness();
            } else {
                Application.getState().clearReadiness(appLabel);
            }
            ActionRunner.startHeartbeat();
            Application.getState().changed();
        }

        /*
         * Marks the app's published ports as being probed, then lets the
         * engine class run the probe. The result is the readiness state
         * the views render, so views never probe ports themselves.
         */
        public static void startReadiness (string appName, ComposeApp app) {
            EngineReadiness.beginReadiness(appName, app.services);
        }

        /*
         * Forwards one worker-thread log line to the GTK main thread,
         * where it is appended to State and surfaced via
         * actionLogChanged without rebuilding the service list.
         * Consecutive exact duplicates are dropped: compose providers
         * repeat some progress lines, which adds nothing.
         */
        public static void pushLog (string line) {
            string text = line;
            GLib.MainContext.default().invoke(() => {
                ActionRunner.heartbeatLastLineAt = GLib.get_monotonic_time();
                if (text == ActionRunner.lastPushedLine) {
                    return false;
                }
                ActionRunner.lastPushedLine = text;
                Application.getState().appendActionLog(text);
                return false;
            });
        }

        /*
         * Runs a worker body off the GTK thread. Replaces the copied
         * new GLib.Thread<int> blocks previously spread across every
         * app action and the discovery refresh.
         */
        public static void runDetached (owned GLib.ThreadFunc<int> body) {
            new GLib.Thread<int>(null, (owned) body);
        }

        public static ComposeRunner.LogLineFunc makeLogger () {
            ComposeRunner.LogLineFunc logger = (line) => {
                ActionRunner.pushLog(line);
            };
            return logger;
        }

        /*
         * Refreshes app state after an action and clears the in-progress
         * flag. The flag is held for a minimum time so that fast local
         * container actions still produce visible feedback.
         */
        public static void finishAppAction (int64 startedAt, string? error = null, string? success = null) {
            var failedPaths = new GLib.HashTable<string, bool>(GLib.str_hash, GLib.str_equal);
            GLib.List<ComposeApp> apps;
            bool reachable = Discovery.fetchApps(out apps, failedPaths);

            GLib.MainContext.default().invoke(() => {
                ActionRunner.stopHeartbeat();
                Discovery.applyApps((owned) apps, failedPaths, reachable);
                Application.getState().actionError = error;
                Application.getState().actionSuccess = success;
                if (error != null) {
                    Application.getState().appendActionLog("Failed: %s".printf(error));
                } else if (success != null) {
                    Application.getState().appendActionLog(success);
                }

                int64 elapsedMs = (GLib.get_monotonic_time() - startedAt) / 1000;
                if (elapsedMs < ActionRunner.MIN_VISIBLE_MS) {
                    GLib.Timeout.add((uint) (ActionRunner.MIN_VISIBLE_MS - elapsedMs), () => {
                        Application.getState().actionInProgress = false;
                        Application.getState().changed();
                        return false;
                    });
                } else {
                    Application.getState().actionInProgress = false;
                    Application.getState().changed();
                }
                return false;
            });
        }

        /*
         * First word of an action title, used as the app's status verb
         * while the action runs ("Starting", "Recreating", …).
         */
        private static string statusLabelFor (string title) {
            if (title.has_prefix("Taking down")) {
                return "Taking down";
            }
            int space = (int) title.index_of(" ");
            if (space <= 0) {
                return "";
            }
            return title.substring(0, space);
        }

        /*
         * While an action runs and compose has printed nothing for a
         * while, append a line with the elapsed time so the log never
         * looks frozen.
         */
        private static void startHeartbeat () {
            ActionRunner.stopHeartbeat();
            ActionRunner.heartbeatStartedAt = GLib.get_monotonic_time();
            ActionRunner.heartbeatLastLineAt = ActionRunner.heartbeatStartedAt;
            ActionRunner.heartbeatSource = GLib.Timeout.add(ActionRunner.HEARTBEAT_INTERVAL_MS, ActionRunner.heartbeatTick);
        }

        private static void stopHeartbeat () {
            if (ActionRunner.heartbeatSource == 0) {
                return;
            }
            GLib.Source.remove(ActionRunner.heartbeatSource);
            ActionRunner.heartbeatSource = 0;
        }

        private static bool heartbeatTick () {
            var state = Application.getState();
            if (!state.actionInProgress) {
                ActionRunner.heartbeatSource = 0;
                return false;
            }
            int64 now = GLib.get_monotonic_time();
            int elapsed = (int) ((now - ActionRunner.heartbeatStartedAt) / 1000000);
            int64 quietNeeded = elapsed >= ActionRunner.HEARTBEAT_CALM_AFTER_S
                ? ActionRunner.HEARTBEAT_CALM_QUIET_US
                : ActionRunner.HEARTBEAT_QUIET_US;
            if (now - ActionRunner.heartbeatLastLineAt < quietNeeded) {
                return true;
            }
            ActionRunner.heartbeatLastLineAt = now;
            state.appendActionLog("… still working (%d s)".printf(elapsed));
            return true;
        }

        /*
         * Joins names for single-line toasts and summaries.
         */
        public static string joinNames (GLib.List<string> names, string separator = ", ") {
            var text = new GLib.StringBuilder();
            foreach (var name in names) {
                if (text.len > 0) {
                    text.append(separator);
                }
                text.append(name);
            }
            return text.str;
        }

        /*
         * Builds a single-line toast message for the services whose action
         * failed, or returns null when every action succeeded.
         */
        public static string? formatFailures (string verb, GLib.List<string> failed) {
            if (failed.length() == 0) {
                return null;
            }
            return "Failed to %s: %s".printf(verb, ActionRunner.joinNames(failed));
        }

        /*
         * Appends the engine's own failure detail to a toast message, so
         * a failed compose run names its cause (e.g. short-name
         * resolution) instead of leaving a bare "Failed to ...".
         */
        public static string? withDetail (string? message, string? detail) {
            if (message == null || detail == null || detail == "") {
                return message;
            }
            return "%s: %s".printf(message, detail);
        }

        /*
         * Runs one container API call over matching services with uniform
         * logging: a start line, a done line, or a failed line naming the
         * engine's detail. onlyRunning/onlyStopped select the subset;
         * both false covers every service. scope names the app in bulk
         * logs; single-app logs leave it empty. Bulk runners pass
         * logDone/logFailed as false to keep their terse
         * start-lines-only shape.
         */
        public static void runOnServices (ComposeApp app, bool onlyRunning, bool onlyStopped, string verbGerund,
            string verbPast, string verbBase, ContainerAction action, GLib.List<string> failed, ref string? firstDetail,
            ref bool changed, string scope = "", bool logDone = true, bool logFailed = true) {
            string where = scope != "" ? " (%s)".printf(scope) : "";
            foreach (var service in app.services) {
                if (onlyRunning && !service.running) {
                    continue;
                }
                if (onlyStopped && service.running) {
                    continue;
                }
                ActionRunner.pushLog("%s %s%s…".printf(verbGerund, service.name, where));
                string? detail = null;
                if (action(service.containerName, out detail)) {
                    changed = true;
                    if (logDone) {
                        ActionRunner.pushLog("%s %s.".printf(verbPast, service.name));
                    }
                } else {
                    failed.append(service.name);
                    if (firstDetail == null) {
                        firstDetail = detail;
                    }
                    if (logFailed) {
                        ActionRunner.pushLog("Failed to %s %s%s".printf(
                        verbBase, service.name, detail != null ? ": %s".printf(detail) : ""));
                    }
                }
            }
        }

        /*
         * Brings up an app whose containers are missing via compose,
         * logging the given start line. Records the app on failure and
         * reports whether anything changed.
         */
        public static bool composeUpMissing (ComposeApp app, string startLog, ComposeRunner.LogLineFunc? logger,
            GLib.List<string> failed, out string? detail) {
            ActionRunner.pushLog(startLog);
            bool changed = ComposeRunner.composeUp(app.path, out detail, logger);
            if (!changed) {
                failed.append(app.name);
            }
            return changed;
        }

        /*
         * Single compose call running off the GTK thread: begin, push one
         * log line, run, then finish with matching failure/success toasts.
         * Covers down, wipe, recreate, rebuild, and teardown without
         * copying the thread boilerplate into each action.
         */
        public delegate bool ComposeRunFunc (string path, out string? detail, ComposeRunner.LogLineFunc? onLine);

        public static void runSingleComposeOp (ComposeApp app, string actionTitle, string logLine, string failMessage,
            string successMessage, ComposeRunFunc run, bool awaitReadiness = false) {
            if (Application.getState().actionInProgress) {
                return;
            }
            string appName = app.name;
            string appPath = app.path;
            ActionRunner.beginAppAction(actionTitle.printf(appName), appName);

            int64 startedAt = GLib.get_monotonic_time();
            ActionRunner.runDetached(() => {
                ActionRunner.pushLog(logLine.printf(appName));
                var logger = ActionRunner.makeLogger();
                string? detail = null;
                bool ok = run(appPath, out detail, logger);
                if (ok && awaitReadiness) {
                    ActionRunner.startReadiness(appName, app);
                }
                string? error = ok ? null : ActionRunner.withDetail(failMessage.printf(appName), detail);
                string? success = ok ? successMessage.printf(appName) : null;
                ActionRunner.finishAppAction(startedAt, error, success);
                return 0;
            });
        }

        /*
         * Shared runner for bulk actions: same guard, title with empty
         * app scope (bulk logs show everywhere), detached worker, and
         * "%s %d app(s)" success plus failures-with-detail error.
         * The per-app step keeps its own log lines and failure names.
         */
        public static void runBulkAction (string title, string successNoun, string failVerb, bool needLogger,
            BulkPerApp perApp) {
            if (Application.getState().actionInProgress) {
                return;
            }
            ActionRunner.beginAppAction(title, "");

            int64 startedAt = GLib.get_monotonic_time();
            ActionRunner.runDetached(() => {
                var ctx = new BulkContext();
                if (needLogger) {
                    ctx.logger = ActionRunner.makeLogger();
                }
                foreach (var app in Application.getState().apps) {
                    perApp(app, ctx);
                }
                string? success = ctx.affected > 0
                    ? "%s %d app%s".printf(successNoun, ctx.affected, ctx.affected == 1 ? "" : "s")
                    : null;
                ActionRunner.finishAppAction(startedAt, ActionRunner.withDetail(ActionRunner.formatFailures(failVerb, ctx.failed), ctx.firstDetail), success);
                return 0;
            });
        }
    }
}
