namespace Logic {
    /*
     * ComposeFallback — retries a compose run with the fallback CLI
     * when the primary one fails, including Podman's short-image-name
     * refusal, and reports the combined failure detail.
     */
    public class ComposeFallback {
        /*
         * Whether compose output shows Podman refusing a short image
         * name without a terminal to prompt on.
         */
        public static bool isShortNameFailure (string output) {
            string text = output.down();
            return text.contains("short-name") || text.contains("short name");
        }

        /*
         * The compose argv tail for one action: down variants remove,
         * up variants recreate. Shared by both binaries.
         */
        internal static string[] composeTail (string subcommand, bool forceRecreate, bool build) {
            if (subcommand == ComposeRunner.OP_WIPE) {
                return { "down", "--remove-orphans", "--volumes", "--rmi", "all" };
            } else if (subcommand == ComposeRunner.OP_DOWN) {
                return { "down", "--remove-orphans" };
            } else if (build) {
                return { "up", "-d", "--force-recreate", "--build" };
            } else if (forceRecreate) {
                return { "up", "-d", "--force-recreate" };
            }
            return { "up", "-d" };
        }

        /*
         * Podman-only argv scoping: an override document on stdin (-f -)
         * so the shared compose file stays free of engine-specific keys,
         * plus the containers.conf user namespace. Docker runs pass
         * through untouched.
         */
        internal static void applyPodmanScope (string path, ref string[] primary, ref string[] fallback,
            out string? overrideStdin) {
            overrideStdin = null;
            if (Engine.activeEngineType() != ContainerEngine.PODMAN) {
                return;
            }
            overrideStdin = ComposeYaml.composeOverrideStdin(path);
            if (overrideStdin != null) {
                primary = ComposeRunner.withExtraFile(primary, "-");
                fallback = ComposeRunner.withExtraFile(fallback, "-");
                /*
                 * The wrapper's provider notice would otherwise land in
                 * captured output on every run; silence it at the source.
                 */
                primary = ComposeRunner.withEnv(primary, "--env=PODMAN_COMPOSE_WARNING_LOGS=false");
                fallback = ComposeRunner.withEnv(fallback, "--env=PODMAN_COMPOSE_WARNING_LOGS=false");
            }
            string? usernsConf = ComposeSettings.ensureContainersConf();
            if (usernsConf != null) {
                string userNsEnv = "--env=CONTAINERS_CONF=" + usernsConf;
                primary = ComposeRunner.withEnv(primary, userNsEnv);
                fallback = ComposeRunner.withEnv(fallback, userNsEnv);
            }
        }

        /*
         * Runs the primary binary, falling back to the alternate on
         * failure. Collects each run's actionable tail; true on the
         * first success.
         */
        internal static bool runWithFallback (string path, string[] primary, string[] fallback, string cli,
            string fallbackCli, string? stdinText, ComposeRunner.LogLineFunc? onLine, out string primaryOutput,
            out string fallbackOutput, GLib.List<string> details) {
            primaryOutput = "";
            fallbackOutput = "";
            int primaryStatus = ComposeProcess.runCompose(path, primary, out primaryOutput, stdinText, onLine);
            if (primaryStatus == 0) {
                return true;
            }

            if (onLine != null) {
                onLine("Primary (%s) failed, trying %s…".printf(cli, fallbackCli));
            }
            int fallbackStatus = ComposeProcess.runCompose(path, fallback, out fallbackOutput, stdinText, onLine);
            if (fallbackStatus == 0) {
                return true;
            }

            if (primaryOutput != "") {
                details.append(ComposeProcess.composeDetail(primaryOutput));
            }
            if (fallbackOutput != "" && fallbackOutput != primaryOutput) {
                details.append(ComposeProcess.composeDetail(fallbackOutput));
            }
            return false;
        }

        /*
         * Both implementations failed on a short image name under
         * Podman: retry with the configured fallback registry before
         * giving up. Hosts whose policy already resolves the name
         * never reach this; Docker never does. True when a retry
         * recovered the run.
         */
        internal static bool tryShortNameFallback (string path, string[] primary, string[] fallback, string? stdinText,
            string primaryOutput, string fallbackOutput, ComposeRunner.LogLineFunc? onLine, GLib.List<string> details,
            out string retryPrimaryOutput, out string retryFallbackOutput) {
            string registry;
            string? retryEnv = ComposeFallback.prepareRetryEnv(primaryOutput, fallbackOutput, onLine, out registry);
            if (retryEnv == null) {
                retryPrimaryOutput = "";
                retryFallbackOutput = "";
                return false;
            }
            if (ComposeFallback.runShortNameRetry(path, primary, fallback, stdinText, onLine, retryEnv, out retryPrimaryOutput,
                out retryFallbackOutput)) {
                return true;
            }
            ComposeFallback.collectRetryDetails(primaryOutput, fallbackOutput, retryPrimaryOutput, retryFallbackOutput, details);
            return false;
        }

        /*
         * Prepares the registry-fallback retry: Podman only, only for
         * short-name failures, and only with a fallback config. Returns
         * the extra env assignment, or null when no retry applies.
         */
        private static string? prepareRetryEnv (string primaryOutput, string fallbackOutput, ComposeRunner.LogLineFunc? onLine,
            out string registry) {
            registry = "";
            if (Engine.activeEngineType() != ContainerEngine.PODMAN) {
                return null;
            }
            if (!ComposeFallback.isShortNameFailure(primaryOutput) && !ComposeFallback.isShortNameFailure(fallbackOutput)) {
                return null;
            }
            registry = RegistryPolicy.shortNameFallbackValue();
            string? conf = registry != "" ? ComposeSettings.ensureFallbackConf(registry) : null;
            if (conf == null) {
                return null;
            }
            if (onLine != null) {
                onLine("Retrying with registry fallback (%s)…".printf(registry));
            }
            return "--env=CONTAINERS_REGISTRIES_CONF=" + conf;
        }

        /*
         * Retries the compose run against the fallback registry, first
         * with the primary binary then the fallback one.
         */
        private static bool runShortNameRetry (string path, string[] primary, string[] fallback, string? stdinText,
            ComposeRunner.LogLineFunc? onLine, string retryEnv, out string retryPrimaryOutput, out string retryFallbackOutput) {
            retryPrimaryOutput = "";
            retryFallbackOutput = "";
            if (ComposeProcess.runCompose(path, ComposeRunner.withEnv(primary, retryEnv), out retryPrimaryOutput, stdinText, onLine) == 0) {
                return true;
            }
            if (ComposeProcess.runCompose(path, ComposeRunner.withEnv(fallback, retryEnv), out retryFallbackOutput, stdinText, onLine) == 0) {
                return true;
            }
            return false;
        }

        /*
         * Keeps every distinct retry tail for the error toast, so the
         * fallback tail cannot hide the primary's cause.
         */
        private static void collectRetryDetails (string primaryOutput, string fallbackOutput, string retryPrimaryOutput,
            string retryFallbackOutput, GLib.List<string> details) {
            if (retryPrimaryOutput != "" && retryPrimaryOutput != primaryOutput &&
                retryPrimaryOutput != fallbackOutput) {
                details.append(ComposeProcess.composeDetail(retryPrimaryOutput));
            }
            if (retryFallbackOutput != "" && retryFallbackOutput != primaryOutput &&
                retryFallbackOutput != fallbackOutput && retryFallbackOutput != retryPrimaryOutput) {
                details.append(ComposeProcess.composeDetail(retryFallbackOutput));
            }
        }

        /*
         * Logs every distinct full output for diagnosis, then folds the
         * collected tails into one toast-sized detail. The
         * implementations fail differently: the primary names the cause
         * while the fallback's tail reflects the final state, so every
         * distinct tail is kept and none hides the cause.
         */
        internal static void finishWithFailure (string subcommand, string path, string primaryOutput,
            string fallbackOutput, string retryPrimaryOutput, string retryFallbackOutput, GLib.List<string> details,
            out string? detail) {
            detail = null;
            ComposeFallback.logDistinctOutputs(subcommand, path, primaryOutput, fallbackOutput, retryPrimaryOutput,
                retryFallbackOutput);
            string report = ComposeFallback.joinFailureDetails(details);
            if (report != "") {
                detail = report;
            }
        }

        /*
         * Logs every distinct full output for diagnosis, capping each
         * at 2000 chars.
         */
        private static void logDistinctOutputs (string subcommand, string path, string primaryOutput,
            string fallbackOutput, string retryPrimaryOutput, string retryFallbackOutput) {
            var seen = new GLib.HashTable<string, bool>(GLib.str_hash, GLib.str_equal);
            foreach (var full in new string[] { primaryOutput, fallbackOutput, retryPrimaryOutput,
                retryFallbackOutput }) {
                string text = full.strip();
                if (text == "" || seen.contains(text)) {
                    continue;
                }
                seen.insert(text, true);
                if (text.length > 2000) {
                    text = text.substring(0, 2000) + "…";
                }
                GLib.warning("compose %s failed for %s: %s", subcommand, path, text);
            }
        }

        /*
         * Folds the collected detail tails into one toast-sized
         * report, capped with an ellipsis.
         */
        private static string joinFailureDetails (GLib.List<string> details) {
            string report = "";
            foreach (var part in details) {
                if (part == "") {
                    continue;
                }
                report = report != "" ? report + " / " + part : part;
                if (report.length > 450) {
                    break;
                }
            }
            if (report.length > 450) {
                report = report.substring(0, 450) + "…";
            }
            return report;
        }
    }
}
