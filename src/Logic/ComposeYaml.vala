namespace Logic {
    /*
     * ComposeYaml — best-effort compose file reading for discovery and
     * enrichment. Indentation decides structure; scalars and ports are
     * read by ComposeScalar and ComposePorts. Extracted from ComposeDeck
     * so orchestration stays in ComposeDeck and parsing stays here.
     */
    public class ComposeYaml {

        /*
         * Service names in one compose file, in file order. Only the
         * top-level `services:` keys are read; nothing is resolved.
         */
        public static GLib.List<string> scanFileServiceNames (string file) {
            var names = new GLib.List<string>();
            string? scanText = FileUtil.readText(file);
            if (scanText == null) {
                return names;
            }
            bool inServices = false;
            int serviceIndent = -1;
            foreach (var line in scanText.split("\n")) {
                if (!ComposeYaml.scanServiceLine(line, ref names, ref inServices, ref serviceIndent)) {
                    break;
                }
            }
            return names;
        }

        /*
         * Scans one line of a compose file for a service name.
         * Returns false when the services section ends at top level,
         * which stops the file scan.
         */
        private static bool scanServiceLine (string line, ref GLib.List<string> names, ref bool inServices,
            ref int serviceIndent) {
            string trimmed = line.strip();
            if (trimmed == "" || trimmed.has_prefix("#")) {
                return true;
            }
            int indent = ComposeYaml.measureIndent(line);
            if (!inServices) {
                if (line.has_prefix("services:")) {
                    inServices = true;
                }
                return true;
            }
            if (indent == 0) {
                return false;
            }
            if (serviceIndent < 0) {
                serviceIndent = indent;
            }
            if (indent != serviceIndent) {
                return true;
            }
            ComposeYaml.appendServiceName(trimmed, ref names);
            return true;
        }

        /*
         * Appends one "name:" service line, skipping keyless and
         * nameless lines.
         */
        private static void appendServiceName (string trimmed, ref GLib.List<string> names) {
            int colon = trimmed.index_of(":");
            if (colon <= 0) {
                return;
            }
            string name = trimmed.substring(0, colon).strip();
            if (name == "") {
                return;
            }
            names.append(name);
        }

        /*
         * Counts the leading spaces of a raw compose line; tabs never
         * occur in the files this parser accepts.
         */
        internal static int measureIndent (string line) {
            int indent = 0;
            while (indent < line.length && line[indent] == ' ') {
                indent++;
            }
            return indent;
        }

        /*
         * Service names for one app in file order: the main compose
         * file plus its includes, deduplicated. This is the only
         * thing ComposeDeck still reads from compose files besides
         * finding them; everything else comes from the engine.
         */
        public static GLib.List<string> scanServiceNames (string path) {
            var names = new GLib.List<string>();
            var seen = new GLib.HashTable<string, bool>(GLib.str_hash, GLib.str_equal);
            string? filePath = ComposeFiles.composeFilePath(path);
            if (filePath == null) {
                return names;
            }
            foreach (var file in ComposeFiles.composeModelFiles(path, filePath)) {
                foreach (var name in ComposeYaml.scanFileServiceNames(file)) {
                    if (seen.contains(name)) {
                        continue;
                    }
                    seen.insert(name, true);
                    names.append(name);
                }
            }
            return names;
        }

        /*
         * A Podman-only override document passed on stdin (-f -) so the
         * shared compose file stays free of engine-specific keys. Carries
         * keep-id for every declared service so bind-mounted project files
         * stay owned by the invoking user. Null when no services could be
         * scanned; Docker never sees it.
         */
        public static string? composeOverrideStdin (string path) {
            var names = ComposeYaml.scanServiceNames(path);
            if (names.length() == 0) {
                return null;
            }
            var text = new GLib.StringBuilder("services:\n");
            foreach (var name in names) {
                text.append("  %s:\n".printf(name));
                text.append("    userns_mode: keep-id\n");
            }
            return text.str;
        }
    }
}
