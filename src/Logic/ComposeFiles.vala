namespace Logic {
    /*
     * ComposeFiles — finding an app's compose files: the main file,
     * its override, their case-insensitive variants, the project
     * name, and the model files merged through top-level includes.
     */
    public class ComposeFiles {
        /*
         * The compose file ComposeDeck uses for an app folder, or null when
         * the folder has none.
         */
        public static string? composeFilePath (string path) {
            string[] composeNames = {
                "compose.yaml", "compose.yml",
                "docker-compose.yaml", "docker-compose.yml"
            };
            foreach (var composeName in composeNames) {
                string candidate = path + "/" + composeName;
                if (GLib.File.new_for_path(candidate).query_exists()) {
                    return candidate;
                }
            }
            return ComposeFiles.composeFilePathCaseInsensitive(path, composeNames);
        }

        /*
         * The override file that merges over the main compose file, or
         * null when the folder has none. Mirrors compose's default
         * discovery order: compose.override.yml, compose.override.yaml,
         * docker-compose.override.yml, docker-compose.override.yaml.
         */
        public static string? composeOverridePath (string path) {
            string[] overrideNames = {
                "compose.override.yml", "compose.override.yaml",
                "docker-compose.override.yml", "docker-compose.override.yaml"
            };
            foreach (var overrideName in overrideNames) {
                string candidate = path + "/" + overrideName;
                if (GLib.File.new_for_path(candidate).query_exists()) {
                    return candidate;
                }
            }
            return ComposeFiles.composeFilePathCaseInsensitive(path, overrideNames);
        }

        /*
         * Every compose file for an app folder in merge order: the main
         * file followed by its override. Empty when the folder has no
         * compose file.
         */
        public static GLib.List<string> composeFilePaths (string path) {
            var files = new GLib.List<string>();
            string? mainFile = ComposeFiles.composeFilePath(path);
            if (mainFile == null) {
                return files;
            }
            files.append(mainFile);
            string? overrideFile = ComposeFiles.composeOverridePath(path);
            if (overrideFile != null) {
                files.append(overrideFile);
            }
            return files;
        }

        /*
         * Case-insensitive fallback for compose file names
         * (Compose.yaml, Docker-Compose.yml, ...). Scans the folder
         * once and matches entries ignoring case.
         */
        private static string? composeFilePathCaseInsensitive (string path, string[] composeNames) {
            try {
                var handle = GLib.Dir.open(path);
                string? entry;
                while ((entry = handle.read_name()) != null) {
                    string lowered = entry.down();
                    foreach (var composeName in composeNames) {
                        if (lowered == composeName) {
                            return path + "/" + entry;
                        }
                    }
                }
            } catch (GLib.Error e) {
            }
            return null;
        }

        /*
         * Reads the top-level "name:" from the compose files (the
         * override wins, as in compose's merge), falling back to the
         * folder name. Podman and Docker label containers with this
         * project name.
         */
        public static string composeProjectName (string path) {
            string fallback = GLib.Path.get_basename(path).down();
            string? filePath = ComposeFiles.composeFilePath(path);
            if (filePath == null) {
                return fallback;
            }
            string name = ComposeFiles.projectNameInFile(filePath);
            string? overrideFile = ComposeFiles.composeOverridePath(path);
            if (overrideFile != null) {
                string overrideName = ComposeFiles.projectNameInFile(overrideFile);
                if (overrideName != "") {
                    name = overrideName;
                }
            }
            if (name == "") {
                return fallback;
            }
            return name;
        }

        /*
         * Reads one compose file's top-level project name. Empty when
         * the file is unreadable or sets no name.
         */
        private static string projectNameInFile (string filePath) {
            string? projText = FileUtil.readText(filePath);
            if (projText == null) {
                return "";
            }
            return ComposeFiles.scanTopLevelName(projText);
        }

        /*
         * Scans the compose file's top-level lines for a "name:" key.
         * Only unindented lines count; nested names belong to
         * services. Empty when the file sets no project name.
         */
        private static string scanTopLevelName (string modelText) {
            foreach (var rawLine in modelText.split("\n")) {
                if (rawLine.length == 0) {
                    continue;
                }
                // Only top-level keys: no leading whitespace.
                if (rawLine[0] == ' ' || rawLine[0] == '\t') {
                    continue;
                }
                string? name = ComposeFiles.parseTopLevelName(rawLine);
                if (name != null) {
                    return name;
                }
            }
            return "";
        }

        /*
         * Parses one top-level line as a "name:" key: exact key match,
         * comment stripped, quotes removed. Null when the line carries
         * no usable project name.
         */
        private static string? parseTopLevelName (string rawLine) {
            if (!rawLine.has_prefix("name")) {
                return null;
            }
            int colon = rawLine.index_of(":");
            if (colon < 0) {
                return null;
            }
            if (rawLine.substring(0, colon).strip() != "name") {
                return null;
            }
            string value = rawLine.substring(colon + 1).strip();
            int comment = value.index_of(" #");
            if (comment >= 0) {
                value = value.substring(0, comment).strip();
            }
            if (value.length >= 2) {
                if ((value[0] == '"' && value[value.length - 1] == '"') ||
                    (value[0] == '\'' && value[value.length - 1] == '\'')) {
                    value = value.substring(1, value.length - 2);
                }
            }
            if (value == "") {
                return null;
            }
            return value;
        }

        /*
         * The files the engines merge into one model for this app: the
         * main compose file, its override, and everything their
         * top-level `include:` names. Relative paths resolve against
         * the app directory, matching compose itself.
         */
        public static GLib.List<string> composeModelFiles (string path, string filePath) {
            var files = new GLib.List<string>();
            ComposeFiles.appendModelFile(ref files, path, filePath);
            string? overrideFile = ComposeFiles.composeOverridePath(path);
            if (overrideFile != null) {
                ComposeFiles.appendModelFile(ref files, path, overrideFile);
            }
            return files;
        }

        /*
         * Appends one compose file and the files its top-level
         * `include:` names, in merge order.
         */
        private static void appendModelFile (ref GLib.List<string> files, string path, string filePath) {
            files.append(filePath);
            string? modelText = FileUtil.readText(filePath);
            if (modelText != null) {
                ComposeFiles.collectIncludeFiles(modelText, path, ref files);
            }
        }

        /*
         * Collects the files listed under a top-level "include:" key.
         * Only indented "-" items count; quoting, "path:" keys and
         * trailing comments are stripped by normalizeIncludeItem.
         */
        private static void collectIncludeFiles (string modelText, string path, ref GLib.List<string> files) {
            bool inInclude = false;
            foreach (var line in modelText.split("\n")) {
                if (line.length == 0) {
                    continue;
                }
                if (line[0] != ' ' && line[0] != '\t') {
                    inInclude = (line == "include:");
                    continue;
                }
                if (!inInclude) {
                    continue;
                }
                string trimmed = line.strip();
                if (!trimmed.has_prefix("-")) {
                    continue;
                }
                string item = ComposeFiles.normalizeIncludeItem(trimmed.substring(1).strip(), path);
                if (item != "") {
                    files.append(item);
                }
            }
        }

        /*
         * Normalizes one include item: "path:" keys, trailing comments
         * and quotes go away, relative paths resolve against the app
         * folder. Empty when nothing usable remains.
         */
        private static string normalizeIncludeItem (string rawItem, string path) {
            string item = rawItem;
            if (item.has_prefix("path:")) {
                item = item.substring(5).strip();
            }
            int comment = item.index_of(" #");
            if (comment >= 0) {
                item = item.substring(0, comment).strip();
            }
            if (item.length >= 2 && item.has_prefix("\"") && item.has_suffix("\"")) {
                item = item.substring(1, item.length - 2);
            } else if (item.length >= 2 && item.has_prefix("'") && item.has_suffix("'")) {
                item = item.substring(1, item.length - 2);
            }
            if (item == "") {
                return "";
            }
            if (item.has_prefix("/")) {
                return item;
            }
            return path + "/" + item;
        }
    }
}
