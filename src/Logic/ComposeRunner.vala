
namespace Logic {
    /*
     * ComposeRunner — runs the compose binary matching the detected
     * engine: argv building, Podman stdin overrides, fallback and
     * short-name retry handling, output capture, and the per-action
     * up/down/wipe/recreate/rebuild/teardown entry points. Engine
     * detection and sockets stay in ComposeService.
     */
    public class ComposeRunner {
        public const int DETAIL_SNIPPET_MAX = 400;
        public const string OP_UP = "up";
        public const string OP_DOWN = "down";
        /*
         * Synthetic op: not a real compose subcommand. runComposeCommand
         * maps it to down --remove-orphans --volumes --rmi all.
         */
        public const string OP_WIPE = "wipe";

        /*
         * One live output line from a compose run. Invoked on the
         * worker thread that runs the compose binary; callers forward
         * to the GTK main thread before touching State.
         */
        public delegate void LogLineFunc (string line);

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
        private static string[] composeTail (string subcommand, bool forceRecreate, bool build) {
            if (subcommand == OP_WIPE) {
                return { "down", "--remove-orphans", "--volumes", "--rmi", "all" };
            } else if (subcommand == OP_DOWN) {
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
        private static void applyPodmanScope (string path, ref string[] primary, ref string[] fallback,
            out string? overrideStdin) {
            overrideStdin = null;
            if (ComposeService.activeEngineType() != ContainerEngine.PODMAN) {
                return;
            }
            overrideStdin = ComposeYaml.composeOverrideStdin(path);
            if (overrideStdin != null) {
                primary = withExtraFile(primary, "-");
                fallback = withExtraFile(fallback, "-");
                /*
                 * The wrapper's provider notice would otherwise land in
                 * captured output on every run; silence it at the source.
                 */
                primary = withEnv(primary, "--env=PODMAN_COMPOSE_WARNING_LOGS=false");
                fallback = withEnv(fallback, "--env=PODMAN_COMPOSE_WARNING_LOGS=false");
            }
            string? usernsConf = ensureContainersConf();
            if (usernsConf != null) {
                string userNsEnv = "--env=CONTAINERS_CONF=" + usernsConf;
                primary = withEnv(primary, userNsEnv);
                fallback = withEnv(fallback, userNsEnv);
            }
        }

        /*
         * Runs the primary binary, falling back to the alternate on
         * failure. Collects each run's actionable tail; true on the
         * first success.
         */
        private static bool runWithFallback (string path, string[] primary, string[] fallback, string cli,
            string fallbackCli, string? stdinText, LogLineFunc? onLine, out string primaryOutput,
            out string fallbackOutput, GLib.List<string> details) {
            primaryOutput = "";
            fallbackOutput = "";
            int primaryStatus = runCompose(path, primary, out primaryOutput, stdinText, onLine);
            if (primaryStatus == 0) {
                return true;
            }

            if (onLine != null) {
                onLine("Primary (%s) failed, trying %s…".printf(cli, fallbackCli));
            }
            int fallbackStatus = runCompose(path, fallback, out fallbackOutput, stdinText, onLine);
            if (fallbackStatus == 0) {
                return true;
            }

            if (primaryOutput != "") {
                details.append(composeDetail(primaryOutput));
            }
            if (fallbackOutput != "" && fallbackOutput != primaryOutput) {
                details.append(composeDetail(fallbackOutput));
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
        private static bool tryShortNameFallback (string path, string[] primary, string[] fallback, string? stdinText,
            string primaryOutput, string fallbackOutput, LogLineFunc? onLine, GLib.List<string> details,
            out string retryPrimaryOutput, out string retryFallbackOutput) {
            string registry;
            string? retryEnv = prepareRetryEnv(primaryOutput, fallbackOutput, onLine, out registry);
            if (retryEnv == null) {
                retryPrimaryOutput = "";
                retryFallbackOutput = "";
                return false;
            }
            if (runShortNameRetry(path, primary, fallback, stdinText, onLine, retryEnv, out retryPrimaryOutput,
                out retryFallbackOutput)) {
                return true;
            }
            collectRetryDetails(primaryOutput, fallbackOutput, retryPrimaryOutput, retryFallbackOutput, details);
            return false;
        }

        /*
         * Prepares the registry-fallback retry: Podman only, only for
         * short-name failures, and only with a fallback config. Returns
         * the extra env assignment, or null when no retry applies.
         */
        private static string? prepareRetryEnv (string primaryOutput, string fallbackOutput, LogLineFunc? onLine,
            out string registry) {
            registry = "";
            if (ComposeService.activeEngineType() != ContainerEngine.PODMAN) {
                return null;
            }
            if (!isShortNameFailure(primaryOutput) && !isShortNameFailure(fallbackOutput)) {
                return null;
            }
            registry = ComposeService.shortNameFallbackValue();
            string? conf = registry != "" ? ensureFallbackConf(registry) : null;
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
            LogLineFunc? onLine, string retryEnv, out string retryPrimaryOutput, out string retryFallbackOutput) {
            retryPrimaryOutput = "";
            retryFallbackOutput = "";
            if (runCompose(path, withEnv(primary, retryEnv), out retryPrimaryOutput, stdinText, onLine) == 0) {
                return true;
            }
            if (runCompose(path, withEnv(fallback, retryEnv), out retryFallbackOutput, stdinText, onLine) == 0) {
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
                details.append(composeDetail(retryPrimaryOutput));
            }
            if (retryFallbackOutput != "" && retryFallbackOutput != primaryOutput &&
                retryFallbackOutput != fallbackOutput && retryFallbackOutput != retryPrimaryOutput) {
                details.append(composeDetail(retryFallbackOutput));
            }
        }

        /*
         * Logs every distinct full output for diagnosis, then folds the
         * collected tails into one toast-sized detail. The
         * implementations fail differently: the primary names the cause
         * while the fallback's tail reflects the final state, so every
         * distinct tail is kept and none hides the cause.
         */
        private static void finishWithFailure (string subcommand, string path, string primaryOutput,
            string fallbackOutput, string retryPrimaryOutput, string retryFallbackOutput, GLib.List<string> details,
            out string? detail) {
            detail = null;
            logDistinctOutputs(subcommand, path, primaryOutput, fallbackOutput, retryPrimaryOutput,
                retryFallbackOutput);
            string report = joinFailureDetails(details);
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

        /*
         * Runs the compose binary matching the detected engine on the
         * host via flatpak-spawn. Used when the compose file declares
         * services that have no containers yet. Runs from the app
         * directory so relative volumes (./data) and the .env file
         * resolve against the project, not ComposeDeck's cwd; --directory
         * sets the host-side cwd while set_cwd sets the sandbox side.
         * Output (stdout and stderr merged) is captured so callers can
         * report the engine's own reason on failure instead of a bare
         * exit status; without it a failed pull looks identical to a
         * missing binary and the user must dig through the Flatpak log.
         * Each output line is also forwarded to onLine as it arrives,
         * so the UI can stream live progress instead of showing only
         * a spinner until the run finishes.
         */
        public static int runCompose (string path, string[] argv, out string output, string? stdinText,
            LogLineFunc? onLine) {
            output = "";
            var full = new GLib.StringBuilder();
            try {
                var process = spawnComposeProcess(path, argv, stdinText);
                if (stdinText != null) {
                    feedComposeStdin(process, stdinText);
                }
                drainComposeOutput(process, full, onLine);
                process.wait(null);
                output = full.str.strip();
                return process.get_exit_status();
            } catch (GLib.Error e) {
                return reportComposeFailure(e, onLine, out output);
            }
        }

        /*
         * Spawns the compose process with piped output, and a piped
         * stdin when an override document must be fed to it.
         */
        private static GLib.Subprocess spawnComposeProcess (string path, string[] argv,
            string? stdinText) throws GLib.Error {
            GLib.SubprocessFlags flags = GLib.SubprocessFlags.STDOUT_PIPE | GLib.SubprocessFlags.STDERR_MERGE;
            if (stdinText != null) {
                flags |= GLib.SubprocessFlags.STDIN_PIPE;
            }
            var launcher = new GLib.SubprocessLauncher(flags);
            launcher.set_cwd(path);
            return launcher.spawnv(argv);
        }

        /*
         * Feeds the stdin override document. Best-effort: the run
         * below reports the real failure.
         */
        private static void feedComposeStdin (GLib.Subprocess process, string stdinText) {
            try {
                var stdinPipe = process.get_stdin_pipe();
                if (stdinPipe == null) {
                    return;
                }
                uint8[] bytes = stdinText.data[0:stdinText.length];
                stdinPipe.write_all(bytes, null);
                stdinPipe.close(null);
            } catch (GLib.Error e) {
                /*
                 * The override is best-effort; the run below
                 * reports the real failure.
                 */
            }
        }

        /*
         * Drains process output into the capture buffer with live
         * lines to the log. A read failure surfaces as a failed run
         * below.
         */
        private static void drainComposeOutput (GLib.Subprocess process, GLib.StringBuilder full, LogLineFunc? onLine) {
            try {
                var stdoutPipe = process.get_stdout_pipe();
                if (stdoutPipe == null) {
                    return;
                }
                var dis = new GLib.DataInputStream(stdoutPipe);
                string? rawLine = null;
                while ((rawLine = dis.read_line_utf8(null)) != null) {
                    full.append(rawLine + "\n");
                    string stripped = rawLine.strip();
                    if (stripped != "" && onLine != null) {
                        onLine(stripped);
                    }
                }
            } catch (GLib.Error e) {
                // A read failure surfaces as a failed run below.
            }
        }

        /*
         * Maps a spawn failure to output text and a -1 status,
         * echoing the message to the log when it is not empty.
         */
        private static int reportComposeFailure (GLib.Error e, LogLineFunc? onLine, out string output) {
            string message = e.message.strip();
            output = message;
            if (onLine != null && message != "") {
                onLine(message);
            }
            return -1;
        }

        /*
         * The actionable tail of compose output for an error toast: the
         * last few distinct lines, capped so the toast stays readable.
         * Podman repeats one line per image it fails to pull, so
         * consecutive duplicates are collapsed.
         */
        public static string composeDetail (string output) {
            var kept = new GLib.List<string>();
            string previous = "";
            foreach (var raw in output.split("\n")) {
                string line = raw.strip();
                if (line == "" || line == previous) {
                    continue;
                }
                previous = line;
                kept.append(line);
            }
            int total = (int) kept.length();
            int start = int.max(0, total - 4);
            var text = new GLib.StringBuilder();
            for (int i = start; i < total; i++) {
                if (text.len > 0) {
                    text.append(" ");
                }
                text.append(kept.nth_data(i));
            }
            string detail = text.str.strip();
            if (detail.length > DETAIL_SNIPPET_MAX) {
                detail = detail.substring(0, DETAIL_SNIPPET_MAX) + "…";
            }
            return detail;
        }

        /*
         * Writes one generated policy file under ComposeDeck's own
         * settings directory, which the Flatpak shares with the host.
         * Never installed as host policy. Returns the path or null.
         */
        public static string? writeSettingsFile (string name, string content) {
            string path = GLib.Environment.get_home_dir() + "/.ComposeDeck/" + name;
            try {
                var dir = GLib.File.new_for_path(GLib.Environment.get_home_dir() + "/.ComposeDeck");
                if (!dir.query_exists()) {
                    dir.make_directory(null);
                }
                GLib.FileUtils.set_contents(path, content);
                return path;
            } catch (GLib.Error e) {
                GLib.warning("Could not write %s: %s".printf(name, e.message));
                return null;
            }
        }

        /*
         * Writes the registry-fallback policy ComposeDeck passes to the
         * compose runs it spawns: permissive mode over the single
         * configured fallback registry, so an unqualified name resolves
         * without a terminal prompt instead of failing. Lives in
         * ComposeDeck's own settings directory, which the Flatpak shares
         * with the host, and is never installed as host policy.
         */
        public static string? ensureFallbackConf (string registry) {
            string content = "# Generated by ComposeDeck. Registry fallback for short image\n" +
                "# names, used only for compose runs ComposeDeck spawns when the\n" +
                "# host policy refuses an unqualified name without a TTY.\n" +
                "unqualified-search-registries = [\"%s\"]\n".printf(registry) +
                "short-name-mode = \"permissive\"\n";
            return writeSettingsFile("registries-fallback.conf", content);
        }

        /*
         * Copies a flatpak-spawn argv and inserts one --env override right
         * after --host, so only that run sees it. Requires the wrapper
         * shape argv[0] == flatpak-spawn, argv[1] == --host.
         */
        public static string[] withEnv (string[] argv, string envArg) {
            assert (argv.length >= 2 && argv[0] == "flatpak-spawn" && argv[1] == "--host");
            var scoped = new string[argv.length + 1];
            scoped[0] = argv[0];
            scoped[1] = argv[1];
            scoped[2] = envArg;
            for (int i = 2; i < argv.length; i++) {
                scoped[i + 1] = argv[i];
            }
            return scoped;
        }

        /*
         * Writes the user-namespace policy ComposeDeck passes to the
         * Podman compose runs it spawns: container UIDs map to the
         * invoking user, so files created in bind-mounted project
         * directories stay owned by that user instead of a subuid.
         * Lives in ComposeDeck's own settings directory, which the
         * Flatpak shares with the host, and is never installed as host
         * policy. Docker runs never see it.
         */
        public static string? ensureContainersConf () {
            string content = "# Generated by ComposeDeck. Scoped user namespace for compose\n" +
                "# runs ComposeDeck spawns: container UIDs map to the invoking\n" +
                "# user, so bind-mounted project files stay owned by that user.\n" +
                "[containers]\n" +
                "userns = \"keep-id\"\n";
            return writeSettingsFile("containers.conf", content);
        }

        /*
         * Copies a compose argv and appends an extra "-f <file>" right
         * after the main "-f <compose file>" pair, so the override merges
         * over the base file. "<file>" may be "-" to read the override
         * document from stdin instead of the filesystem.
         */
        public static string[] withExtraFile (string[] argv, string extra) {
            int at = -1;
            for (int i = 0; i + 1 < argv.length; i++) {
                if (argv[i] == "-f") {
                    at = i + 2;
                    break;
                }
            }
            if (at < 0) {
                return argv;
            }
            var extended = new string[argv.length + 2];
            for (int i = 0; i < at; i++) {
                extended[i] = argv[i];
            }
            extended[at] = "-f";
            extended[at + 1] = extra;
            for (int i = at; i < argv.length; i++) {
                extended[i + 2] = argv[i];
            }
            return extended;
        }

        /*
         * A readable form of the compose invocation for the progress
         * log, without the flatpak-spawn wrapper noise.
         */
        public static string displayComposeCommand (string cli, string subcommand, bool forceRecreate, bool build) {
            if (subcommand == OP_WIPE) {
                return "%s compose down --remove-orphans --volumes --rmi all".printf(cli);
            }
            if (subcommand == OP_DOWN) {
                return "%s compose down --remove-orphans".printf(cli);
            }
            if (build) {
                return "%s compose up -d --force-recreate --build".printf(cli);
            }
            if (forceRecreate) {
                return "%s compose up -d --force-recreate".printf(cli);
            }
            return "%s compose up -d".printf(cli);
        }

        /*
         * One compose argv with the flatpak-spawn wrapper. The tail
         * holds the real compose verb and flags; primary and fallback
         * differ only in the binary name.
         */
        public static string[] composeArgv (string cliName, string directoryArg, string filePath, string[] tail) {
            var argv = new string[] { "flatpak-spawn", "--host", directoryArg, cliName, "compose", "-f", filePath };
            foreach (var arg in tail) {
                argv += arg;
            }
            return argv;
        }

        public static bool runComposeCommand (string path, string subcommand, bool forceRecreate, bool build,
            out string? detail, LogLineFunc? onLine = null) {
            detail = null;
            string? filePath = resolveComposeFile(path, onLine);
            if (filePath == null) {
                return false;
            }
            string cli;
            string fallbackCli;
            if (!selectComposeClis(out cli, out fallbackCli)) {
                return false;
            }
            string[] primary;
            string[] fallback;
            buildComposeArgvs(cli, fallbackCli, path, filePath, subcommand, forceRecreate, build, out primary,
                out fallback);
            string? overrideStdin;
            applyPodmanScope(path, ref primary, ref fallback, out overrideStdin);
            if (onLine != null) {
                onLine("$ %s".printf(displayComposeCommand(cli, subcommand, forceRecreate, build)));
            }
            var details = new GLib.List<string>();
            string primaryOutput;
            string fallbackOutput;
            string retryPrimaryOutput = "";
            string retryFallbackOutput = "";
            if (runComposeAttempts(path, primary, fallback, cli, fallbackCli, overrideStdin, onLine, out details,
                out primaryOutput, out fallbackOutput, out retryPrimaryOutput, out retryFallbackOutput)) {
                return true;
            }
            finishWithFailure(subcommand, path, primaryOutput, fallbackOutput, retryPrimaryOutput, retryFallbackOutput,
                details, out detail);
            return false;
        }

        /*
         * Runs the primary compose invocation and the short-name
         * fallback, stopping at the first success. Retry outputs stay
         * empty unless the fallback ran.
         */
        private static bool runComposeAttempts (string path, string[] primary, string[] fallback, string cli,
            string fallbackCli, string? overrideStdin, LogLineFunc? onLine, out GLib.List<string> details,
            out string primaryOutput, out string fallbackOutput, out string retryPrimaryOutput,
            out string retryFallbackOutput) {
            details = new GLib.List<string>();
            retryPrimaryOutput = "";
            retryFallbackOutput = "";
            if (runWithFallback(path, primary, fallback, cli, fallbackCli, overrideStdin, onLine, out primaryOutput,
                out fallbackOutput, details)) {
                return true;
            }
            if (tryShortNameFallback(path, primary, fallback, overrideStdin, primaryOutput, fallbackOutput, onLine,
                details, out retryPrimaryOutput, out retryFallbackOutput)) {
                return true;
            }
            return false;
        }

        /*
         * Resolves the compose file and a reachable engine, reporting
         * the stop reason through the log when either is missing.
         * Returns null when the command cannot run.
         */
        private static string? resolveComposeFile (string path, LogLineFunc? onLine) {
            string? filePath = ComposeYaml.composeFilePath(path);
            if (filePath == null) {
                if (onLine != null) {
                    onLine("No compose file found.");
                }
                return null;
            }
            if (!ComposeService.ensureService()) {
                if (onLine != null) {
                    onLine("No container engine reachable.");
                }
                return null;
            }
            return filePath;
        }

        /*
         * Picks the compose CLIs for the active engine. Returns false
         * for an unknown engine, which callers treat as a failure.
         */
        private static bool selectComposeClis (out string cli, out string fallbackCli) {
            ContainerEngine engine = ComposeService.activeEngineType();
            if (engine == ContainerEngine.PODMAN) {
                cli = "podman";
                fallbackCli = "podman-compose";
                return true;
            }
            if (engine == ContainerEngine.DOCKER) {
                cli = "docker";
                fallbackCli = "docker-compose";
                return true;
            }
            cli = "";
            fallbackCli = "";
            return false;
        }

        /*
         * Builds the primary and fallback compose argv from the tail
         * for one action.
         */
        private static void buildComposeArgvs (string cli, string fallbackCli, string path, string filePath,
            string subcommand, bool forceRecreate, bool build, out string[] primary, out string[] fallback) {
            string directoryArg = "--directory=" + path;
            string[] tail = composeTail(subcommand, forceRecreate, build);
            primary = composeArgv(cli, directoryArg, filePath, tail);
            fallback = composeArgv(fallbackCli, directoryArg, filePath, tail);
        }

        public static bool composeUp (string path, out string? detail, LogLineFunc? onLine = null) {
            detail = null;
            return runComposeCommand(path, OP_UP, false, false, out detail, onLine);
        }

        /*
         * Recreates every container from the compose file. A plain
         * compose up only replaces services whose configuration changed;
         * the force flag rebuilds them all so edits reliably take effect.
         */
        public static bool composeRecreate (string path, out string? detail, LogLineFunc? onLine = null) {
            detail = null;
            return runComposeCommand(path, OP_UP, true, false, out detail, onLine);
        }

        /*
         * Also rebuilds images declared with build: sections, so
         * Dockerfile and build context changes reach the containers.
         */
        public static bool composeRebuild (string path, out string? detail, LogLineFunc? onLine = null) {
            detail = null;
            return runComposeCommand(path, OP_UP, true, true, out detail, onLine);
        }

        /*
         * Removes the project's containers and networks, along with
         * services dropped from the file. Volumes are kept.
         */
        public static bool composeDown (string path, out string? detail, LogLineFunc? onLine = null) {
            detail = null;
            return runComposeCommand(path, OP_DOWN, false, false, out detail, onLine);
        }

        /*
         * Full wipe: removes containers, networks, orphans, named
         * volumes and images, leaving nothing of the app in the
         * engine. Bind-mounted files, .env and compose files are
         * never touched. Start recreates everything from scratch.
         */
        public static bool composeWipe (string path, out string? detail, LogLineFunc? onLine = null) {
            detail = null;
            return runComposeCommand(path, OP_WIPE, false, false, out detail, onLine);
        }

        /*
         * Removes the project's containers and networks, along with
         * services dropped from the file, then starts it again.
         */
        public static bool composeTeardown (string path, out string? detail, LogLineFunc? onLine = null) {
            detail = null;
            if (!runComposeCommand(path, OP_DOWN, false, false, out detail, onLine)) {
                return false;
            }
            if (onLine != null) {
                onLine("Teardown complete, starting again…");
            }
            return composeUp(path, out detail, onLine);
        }
    }
}
