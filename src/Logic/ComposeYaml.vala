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
            string? name = ComposeYaml.keyOf(trimmed);
            if (name != null) {
                names.append(name);
            }
        }

        /*
         * The key before the first colon of a trimmed YAML line, or
         * null when the line has no key.
         */
        private static string? keyOf (string trimmed) {
            int colon = trimmed.index_of(":");
            if (colon <= 0) {
                return null;
            }
            string key = trimmed.substring(0, colon).strip();
            return key == "" ? null : key;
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
         * The effective userns_mode per service across the app's compose
         * files, in merge order so a later file wins. Services without an
         * explicit userns_mode are absent.
         */
        public static GLib.HashTable<string, string> scanUserNsModes (string path) {
            var modes = new GLib.HashTable<string, string>(GLib.str_hash, GLib.str_equal);
            string? filePath = ComposeFiles.composeFilePath(path);
            if (filePath == null) {
                return modes;
            }
            foreach (var file in ComposeFiles.composeModelFiles(path, filePath)) {
                string? modelText = FileUtil.readText(file);
                if (modelText != null) {
                    ComposeYaml.scanFileUserNsModes(modelText, modes);
                }
            }
            return modes;
        }

        /*
         * Scans one compose file's services for userns_mode keys and
         * records the last value per service. Indentation decides
         * structure, as in the service-name scan.
         */
        private static void scanFileUserNsModes (string modelText, GLib.HashTable<string, string> modes) {
            bool inServices = false;
            int serviceIndent = -1;
            string? service = null;
            foreach (var line in modelText.split("\n")) {
                string trimmed = line.strip();
                if (trimmed == "" || trimmed.has_prefix("#")) {
                    continue;
                }
                int indent = ComposeYaml.measureIndent(line);
                if (!inServices) {
                    if (line.has_prefix("services:")) {
                        inServices = true;
                    }
                    continue;
                }
                if (indent == 0) {
                    break;
                }
                if (serviceIndent < 0) {
                    serviceIndent = indent;
                }
                if (indent == serviceIndent) {
                    service = ComposeYaml.keyOf(trimmed);
                    continue;
                }
                if (service == null) {
                    continue;
                }
                string? mode = ComposeYaml.usernsModeOf(trimmed);
                if (mode == null) {
                    continue;
                }
                if (mode == "") {
                    modes.remove(service);
                } else {
                    modes.replace(service, mode);
                }
            }
        }

        /*
         * The value of one userns_mode line, unquoted and without a
         * trailing comment. Null when the line is not a userns_mode key;
         * empty when the key carries no value, which clears an earlier
         * file's setting.
         */
        private static string? usernsModeOf (string trimmed) {
            string prefix = "userns_mode:";
            if (!trimmed.has_prefix(prefix)) {
                return null;
            }
            string value = trimmed.substring(prefix.length).strip();
            int comment = value.index_of(" #");
            if (comment >= 0) {
                value = value.substring(0, comment).strip();
            }
            if (value.length >= 2) {
                string first = value.substring(0, 1);
                string last = value.substring(value.length - 1, 1);
                if ((first == "\"" && last == "\"") || (first == "'" && last == "'")) {
                    value = value.substring(1, value.length - 2);
                }
            }
            return value;
        }

        /*
         * A Podman-only override document passed on stdin (-f -) so the
         * shared compose file stays free of engine-specific keys. Carries
         * keep-id for every declared service that does not set its own
         * userns_mode, so bind-mounted project files stay owned by the
         * invoking user without clobbering a service's mapping (such as
         * keep-id:uid=10000,gid=10000). Null when no service needs it;
         * Docker never sees it.
         */
        public static string? composeOverrideStdin (string path) {
            var names = ComposeYaml.scanServiceNames(path);
            if (names.length() == 0) {
                return null;
            }
            var declaredModes = ComposeYaml.scanUserNsModes(path);
            var text = new GLib.StringBuilder("services:\n");
            int added = 0;
            foreach (var name in names) {
                if (declaredModes.contains(name)) {
                    continue;
                }
                text.append("  %s:\n".printf(name));
                text.append("    userns_mode: keep-id\n");
                added++;
            }
            return added == 0 ? null : text.str;
        }
    }
}
