
namespace Logic {
    /*
     * ComposeRunner — runs the compose binary matching the detected
     * engine: argv building, Podman stdin overrides, fallback and
     * short-name retry handling, output capture, and the per-action
     * up/down/wipe/recreate/rebuild/teardown entry points. Engine
     * detection and sockets stay in Engine.
     */
    public class ComposeRunner {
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
         * Copies a compose argv and appends an extra "-f <file>" right
         * after the last "-f <compose file>" pair, so the override merges
         * over every file given before it. "<file>" may be "-" to read
         * the override document from stdin instead of the filesystem.
         */
        public static string[] withExtraFile (string[] argv, string extra) {
            int at = -1;
            for (int i = 0; i + 1 < argv.length; i++) {
                if (argv[i] == "-f") {
                    at = i + 2;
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
            if (subcommand == ComposeRunner.OP_WIPE) {
                return "%s compose down --remove-orphans --volumes --rmi all".printf(cli);
            }
            if (subcommand == ComposeRunner.OP_DOWN) {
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
         * One compose argv with the flatpak-spawn wrapper. Every compose
         * file gets its own -f, in merge order; the tail holds the real
         * compose verb and flags. primary and fallback differ only in
         * the binary name.
         */
        public static string[] composeArgv (string cliName, string directoryArg, GLib.List<string> filePaths, string[] tail) {
            var argv = new string[] { "flatpak-spawn", "--host", directoryArg, cliName, "compose" };
            foreach (var filePath in filePaths) {
                argv += "-f";
                argv += filePath;
            }
            foreach (var arg in tail) {
                argv += arg;
            }
            return argv;
        }

        public static bool runComposeCommand (string path, string subcommand, bool forceRecreate, bool build,
            out string? detail, LogLineFunc? onLine = null) {
            detail = null;
            GLib.List<string> filePaths = ComposeRunner.resolveComposeFiles(path, onLine);
            if (filePaths.length() == 0) {
                return false;
            }
            string cli;
            string fallbackCli;
            if (!ComposeRunner.selectComposeClis(out cli, out fallbackCli)) {
                return false;
            }
            string[] primary;
            string[] fallback;
            ComposeRunner.buildComposeArgvs(cli, fallbackCli, path, filePaths, subcommand, forceRecreate, build, out primary,
                out fallback);
            string? overrideStdin;
            ComposeFallback.applyPodmanScope(path, ref primary, ref fallback, out overrideStdin);
            if (onLine != null) {
                onLine("$ %s".printf(ComposeRunner.displayComposeCommand(cli, subcommand, forceRecreate, build)));
            }
            var details = new GLib.List<string>();
            string primaryOutput;
            string fallbackOutput;
            string retryPrimaryOutput = "";
            string retryFallbackOutput = "";
            if (ComposeRunner.runComposeAttempts(path, primary, fallback, cli, fallbackCli, overrideStdin, onLine, out details,
                out primaryOutput, out fallbackOutput, out retryPrimaryOutput, out retryFallbackOutput)) {
                return true;
            }
            ComposeFallback.finishWithFailure(subcommand, path, primaryOutput, fallbackOutput, retryPrimaryOutput, retryFallbackOutput,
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
            if (ComposeFallback.runWithFallback(path, primary, fallback, cli, fallbackCli, overrideStdin, onLine, out primaryOutput,
                out fallbackOutput, details)) {
                return true;
            }
            if (ComposeFallback.tryShortNameFallback(path, primary, fallback, overrideStdin, primaryOutput, fallbackOutput, onLine,
                details, out retryPrimaryOutput, out retryFallbackOutput)) {
                return true;
            }
            return false;
        }

        /*
         * Resolves the compose files and a reachable engine, reporting
         * the stop reason through the log when either is missing.
         * Returns an empty list when the command cannot run.
         */
        private static GLib.List<string> resolveComposeFiles (string path, LogLineFunc? onLine) {
            GLib.List<string> filePaths = ComposeFiles.composeFilePaths(path);
            if (filePaths.length() == 0) {
                if (onLine != null) {
                    onLine("No compose file found.");
                }
                return filePaths;
            }
            if (!Engine.ensureService()) {
                if (onLine != null) {
                    onLine("No container engine reachable.");
                }
                return new GLib.List<string>();
            }
            return filePaths;
        }

        /*
         * Picks the compose CLIs for the active engine. Returns false
         * for an unknown engine, which callers treat as a failure.
         */
        private static bool selectComposeClis (out string cli, out string fallbackCli) {
            ContainerEngine engine = Engine.activeEngineType();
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
         * for one action, passing every compose file in merge order.
         */
        private static void buildComposeArgvs (string cli, string fallbackCli, string path, GLib.List<string> filePaths,
            string subcommand, bool forceRecreate, bool build, out string[] primary, out string[] fallback) {
            string directoryArg = "--directory=" + path;
            string[] tail = ComposeFallback.composeTail(subcommand, forceRecreate, build);
            primary = ComposeRunner.composeArgv(cli, directoryArg, filePaths, tail);
            fallback = ComposeRunner.composeArgv(fallbackCli, directoryArg, filePaths, tail);
        }

        public static bool composeUp (string path, out string? detail, LogLineFunc? onLine = null) {
            detail = null;
            return ComposeRunner.runComposeCommand(path, ComposeRunner.OP_UP, false, false, out detail, onLine);
        }

        /*
         * Recreates every container from the compose file. A plain
         * compose up only replaces services whose configuration changed;
         * the force flag rebuilds them all so edits reliably take effect.
         */
        public static bool composeRecreate (string path, out string? detail, LogLineFunc? onLine = null) {
            detail = null;
            return ComposeRunner.runComposeCommand(path, ComposeRunner.OP_UP, true, false, out detail, onLine);
        }

        /*
         * Also rebuilds images declared with build: sections, so
         * Dockerfile and build context changes reach the containers.
         */
        public static bool composeRebuild (string path, out string? detail, LogLineFunc? onLine = null) {
            detail = null;
            return ComposeRunner.runComposeCommand(path, ComposeRunner.OP_UP, true, true, out detail, onLine);
        }

        /*
         * Removes the project's containers and networks, along with
         * services dropped from the file. Volumes are kept.
         */
        public static bool composeDown (string path, out string? detail, LogLineFunc? onLine = null) {
            detail = null;
            return ComposeRunner.runComposeCommand(path, ComposeRunner.OP_DOWN, false, false, out detail, onLine);
        }

        /*
         * Full wipe: removes containers, networks, orphans, named
         * volumes and images, leaving nothing of the app in the
         * engine. Bind-mounted files, .env and compose files are
         * never touched. Start recreates everything from scratch.
         */
        public static bool composeWipe (string path, out string? detail, LogLineFunc? onLine = null) {
            detail = null;
            return ComposeRunner.runComposeCommand(path, ComposeRunner.OP_WIPE, false, false, out detail, onLine);
        }

        /*
         * Removes the project's containers and networks, along with
         * services dropped from the file, then starts it again.
         */
        public static bool composeTeardown (string path, out string? detail, LogLineFunc? onLine = null) {
            detail = null;
            if (!ComposeRunner.runComposeCommand(path, ComposeRunner.OP_DOWN, false, false, out detail, onLine)) {
                return false;
            }
            if (onLine != null) {
                onLine("Teardown complete, starting again…");
            }
            return ComposeRunner.composeUp(path, out detail, onLine);
        }
    }
}
