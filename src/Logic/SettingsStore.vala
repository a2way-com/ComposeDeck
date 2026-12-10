namespace Logic {
    /*
     * SettingsStore — loads and saves the persisted State settings
     * (apps folder, browser, engine, registry fallback, poll
     * interval, pinning and window size) as JSONC under
     * ~/.ComposeDeck.
     */
    public class SettingsStore {
        private const string SETTINGS_DIR = ".ComposeDeck";
        private const string SETTINGS_FILE = "settings.jsonc";

        private static string settingsPath () {
            string home = GLib.Environment.get_home_dir();
            return home + "/" + SettingsStore.SETTINGS_DIR + "/" + SettingsStore.SETTINGS_FILE;
        }

        private static void ensureSettingsDir () {
            string dir = GLib.Path.get_dirname(SettingsStore.settingsPath());
            if (GLib.File.new_for_path(dir).query_exists()) {
                return;
            }
            try {
                GLib.File.new_for_path(dir).make_directory_with_parents();
            } catch (GLib.Error e) {
                GLib.warning("Could not create settings dir: %s".printf(e.message));
            }
        }

        public static void load (State state) {
            var file = GLib.File.new_for_path(SettingsStore.settingsPath());
            if (!file.query_exists()) {
                return;
            }
            string? contents = FileUtil.readText(SettingsStore.settingsPath());
            if (contents == null) {
                return;
            }
            try {
                var obj = SettingsStore.parseSettingsObject(contents);
                if (obj == null) {
                    return;
                }
                SettingsStore.readPathSettings(state, obj);
                SettingsStore.readRefreshSettings(state, obj);
                SettingsStore.readWindowSettings(state, obj);
                SettingsStore.readEngineSettings(state, obj);
                SettingsStore.readPinnedApps(state, obj);
            } catch (GLib.Error e) {
                GLib.warning("Ignoring malformed settings: %s".printf(e.message));
            }
        }

        /*
         * Parses the settings JSONC into its root object, or null
         * when the document has no object at the top.
         */
        private static Json.Object? parseSettingsObject (string contents) throws GLib.Error {
            string text = SettingsStore.stripJsoncComments(contents);
            var parser = new Json.Parser();
            parser.load_from_data(text, -1);
            var root = parser.get_root();
            if (root == null) {
                return null;
            }
            return root.get_object();
        }

        /*
         * Strip // line comments and block comments from a JSONC
         * document so it can be parsed by Json.Parser.
         */
        private static string stripJsoncComments (string text) {
            var result = new GLib.StringBuilder();
            int i = 0;
            while (i < text.length) {
                if (i + 1 < text.length && text[i] == '/' && text[i + 1] == '/') {
                    while (i < text.length && text[i] != '\n') {
                        i++;
                    }
                } else if (i + 1 < text.length && text[i] == '/' && text[i + 1] == '*') {
                    i += 2;
                    while (i + 1 < text.length && !(text[i] == '*' && text[i + 1] == '/')) {
                        i++;
                    }
                    i += 2;
                } else {
                    result.append_c(text[i]);
                    i++;
                }
            }
            return result.str;
        }

        /*
         * Reads the path-like settings: apps folder, preferred
         * browser and custom registry fallback.
         */
        private static void readPathSettings (State state, Json.Object obj) {
            if (obj.has_member("appsDir")) {
                state.appsDir = SettingsStore.normalizeAppsDir(obj.get_string_member("appsDir"));
            }
            if (obj.has_member("webAppBrowser")) {
                state.webAppBrowser = obj.get_string_member("webAppBrowser");
            }
            if (obj.has_member("shortNameFallbackCustom")) {
                state.shortNameFallbackCustom = obj.get_string_member("shortNameFallbackCustom");
            }
        }

        /*
         * Normalizes a user-supplied apps folder: trims whitespace,
         * expands a leading ~/ to the home directory, drops trailing
         * slashes. Empty falls back to ~/Apps. Lets typing "~/Apps"
         * in Settings work instead of silently scanning nothing.
         */
        public static string normalizeAppsDir (string raw) {
            string trimmed = raw.strip();
            if (trimmed == "") {
                return GLib.Environment.get_home_dir() + "/Apps";
            }
            string expanded = trimmed;
            if (expanded == "~") {
                expanded = GLib.Environment.get_home_dir();
            } else if (expanded.has_prefix("~/")) {
                expanded = GLib.Environment.get_home_dir() + expanded.substring(1);
            } else if (expanded == "$HOME") {
                expanded = GLib.Environment.get_home_dir();
            } else if (expanded.has_prefix("$HOME/")) {
                expanded = GLib.Environment.get_home_dir() + expanded.substring(5);
            }
            while (expanded.length > 1 && expanded.has_suffix("/")) {
                expanded = expanded.substring(0, expanded.length - 1);
            }
            return expanded;
        }

        /*
         * Sets the apps folder from user input, normalizing ~/ and
         * trailing slashes so the stored path always scans.
         */
        public static void updateAppsDir (State state, string raw) {
            state.appsDir = SettingsStore.normalizeAppsDir(raw);
        }

        /*
         * Reads the refresh settings, clamping the poll interval
         * back to the default when it is not positive.
         */
        private static void readRefreshSettings (State state, Json.Object obj) {
            if (obj.has_member("refreshInterval")) {
                state.refreshInterval = (int) obj.get_int_member("refreshInterval");
                if (state.refreshInterval < 1) {
                    state.refreshInterval = State.DEFAULT_REFRESH_INTERVAL;
                }
            }
            if (obj.has_member("pinnedFirst")) {
                state.pinnedFirst = obj.get_boolean_member("pinnedFirst");
            }
        }

        /*
         * Reads the persisted window size.
         */
        private static void readWindowSettings (State state, Json.Object obj) {
            if (obj.has_member("windowWidth")) {
                state.windowWidth = (int) obj.get_int_member("windowWidth");
            }
            if (obj.has_member("windowHeight")) {
                state.windowHeight = (int) obj.get_int_member("windowHeight");
            }
        }

        /*
         * Reads the engine settings, keeping only known engines and
         * registry hosts so a hand-edited file cannot break startup.
         */
        private static void readEngineSettings (State state, Json.Object obj) {
            if (obj.has_member("containerEngine")) {
                string engine = obj.get_string_member("containerEngine");
                if (engine == "podman" || engine == "docker") {
                    state.containerEngine = engine;
                }
            }
            if (obj.has_member("shortNameFallback")) {
                string fallback = obj.get_string_member("shortNameFallback").strip().down();
                if (fallback == "" || RegistryPolicy.isRegistryHost(fallback)) {
                    state.shortNameFallback = fallback;
                }
            }
        }

        /*
         * Reads the pinned app names in saved order.
         */
        private static void readPinnedApps (State state, Json.Object obj) {
            if (!obj.has_member("pinned")) {
                return;
            }
            var pinnedArray = obj.get_array_member("pinned");
            for (int i = 0; i < pinnedArray.get_length(); i++) {
                state.pinnedApps.append(pinnedArray.get_string_element(i));
            }
        }

        public static void save (State state) {
            SettingsStore.ensureSettingsDir();
            var builder = new Json.Builder();
            builder.begin_object();
            builder.set_member_name("appsDir");
            builder.add_string_value(state.appsDir);
            SettingsStore.writeDisplaySettings(state, builder);
            SettingsStore.writeEngineSettings(state, builder);
            SettingsStore.writePinnedApps(state, builder);
            builder.end_object();
            SettingsStore.writeSettingsJson(builder);
        }

        /*
         * Writes the display settings: poll interval, pinning,
         * window size.
         */
        private static void writeDisplaySettings (State state, Json.Builder builder) {
            builder.set_member_name("refreshInterval");
            builder.add_int_value(state.refreshInterval);
            builder.set_member_name("pinnedFirst");
            builder.add_boolean_value(state.pinnedFirst);
            builder.set_member_name("windowWidth");
            builder.add_int_value(state.windowWidth);
            builder.set_member_name("windowHeight");
            builder.add_int_value(state.windowHeight);
        }

        /*
         * Writes the engine settings: browser, engine, registry
         * fallback and its custom value.
         */
        private static void writeEngineSettings (State state, Json.Builder builder) {
            builder.set_member_name("webAppBrowser");
            builder.add_string_value(state.webAppBrowser);
            builder.set_member_name("containerEngine");
            builder.add_string_value(state.containerEngine);
            builder.set_member_name("shortNameFallback");
            builder.add_string_value(state.shortNameFallback);
            builder.set_member_name("shortNameFallbackCustom");
            builder.add_string_value(state.shortNameFallbackCustom);
        }

        /*
         * Writes the pinned app names in order.
         */
        private static void writePinnedApps (State state, Json.Builder builder) {
            builder.set_member_name("pinned");
            builder.begin_array();
            foreach (var pinned in state.pinnedApps) {
                builder.add_string_value(pinned);
            }
            builder.end_array();
        }

        /*
         * Serializes the document and writes the settings file,
         * warning once when it cannot be written.
         */
        private static void writeSettingsJson (Json.Builder builder) {
            var generator = new Json.Generator();
            generator.set_root(builder.get_root());
            size_t len;
            string json = generator.to_data(out len);
            string? error;
            if (!FileUtil.writeText(SettingsStore.settingsPath(), json, out error)) {
                GLib.warning("Could not save settings: %s".printf(error ?? "unknown error"));
            }
        }
    }
}
