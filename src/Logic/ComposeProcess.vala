namespace Logic {
    /*
     * ComposeProcess — spawns the compose binary, feeds it an
     * optional stdin override, streams its merged output, and turns
     * a failure into the engine's own reason.
     */
    public class ComposeProcess {
        public const int DETAIL_SNIPPET_MAX = 400;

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
            ComposeRunner.LogLineFunc? onLine) {
            output = "";
            var full = new GLib.StringBuilder();
            try {
                var process = ComposeProcess.spawnComposeProcess(path, argv, stdinText);
                if (stdinText != null) {
                    ComposeProcess.feedComposeStdin(process, stdinText);
                }
                ComposeProcess.drainComposeOutput(process, full, onLine);
                process.wait(null);
                output = full.str.strip();
                return process.get_exit_status();
            } catch (GLib.Error e) {
                return ComposeProcess.reportComposeFailure(e, onLine, out output);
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
        private static void drainComposeOutput (GLib.Subprocess process, GLib.StringBuilder full, ComposeRunner.LogLineFunc? onLine) {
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
        private static int reportComposeFailure (GLib.Error e, ComposeRunner.LogLineFunc? onLine, out string output) {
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
            if (detail.length > ComposeProcess.DETAIL_SNIPPET_MAX) {
                detail = detail.substring(0, ComposeProcess.DETAIL_SNIPPET_MAX) + "…";
            }
            return detail;
        }
    }
}
