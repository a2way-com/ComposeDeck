
namespace Logic {
    public class State : GLib.Object {
        public GLib.List<ComposeApp> apps = new GLib.List<ComposeApp>();
        public ComposeApp? selectedApp = null;
        public bool actionInProgress = false;
        public string actionTitle = "";
        public string actionApp = "";
        public string actionLog = "";
        public string actionStatus = "";
        public string? actionError = null;
        public string? actionSuccess = null;
        public bool engineReachable = true;
        public int64 lastUpdated = 0;

        public const string READINESS_CHECKING = "checking";
        public const string READINESS_READY = "ready";
        public const string READINESS_PARTIAL = "partial";
        public const string READINESS_UNREACHABLE = "unreachable";

        private GLib.HashTable<string, string> readinessStates =
            new GLib.HashTable<string, string>(GLib.str_hash, GLib.str_equal);
        public string appsDir { get; set; }
        public string containerEngine = "auto";
        public string shortNameFallback = "docker.io";
        public string shortNameFallbackCustom = "";
        public int refreshInterval = DEFAULT_REFRESH_INTERVAL;
        public bool pinnedFirst = true;
        public int windowWidth = DEFAULT_WINDOW_WIDTH;
        public int windowHeight = DEFAULT_WINDOW_HEIGHT;
        public string webAppBrowser = "";
        public GLib.List<string> pinnedApps = new GLib.List<string>();

        private const string SETTINGS_DIR = ".ComposeDeck";
        private const string SETTINGS_FILE = "settings.jsonc";
        private const int LOG_MAX_CHARS = 20000;
        private const int DEFAULT_REFRESH_INTERVAL = 10;
        private const int DEFAULT_WINDOW_WIDTH = 1000;
        private const int DEFAULT_WINDOW_HEIGHT = 700;

        public State () {
            this.apps = new GLib.List<ComposeApp>();
            this.selectedApp = null;
            string home = GLib.Environment.get_home_dir();
            this.appsDir = home + "/Apps";
            this.loadSettings();
        }

        public bool overviewSelected { get { return this.selectedApp == null; } }

        /*
         * The action verb to show for an app while an action runs, or
         * "" when no per-app action targets it. Bulk actions carry an
         * empty actionApp and never override per-app status.
         */
        public string statusFor (string appName) {
            if (!this.actionInProgress || this.actionStatus == "" || this.actionApp == "") {
                return "";
            }
            if (this.actionApp == appName) {
                return this.actionStatus;
            }
            return "";
        }

        /*
         * Readiness of an app's published ports: "" when it has never
         * been probed, else checking, ready or unreachable. The port
         * probe replaces engine healthchecks as the readiness signal.
         */
        public string readinessFor (string appName) {
            string? state = this.readinessStates.lookup(appName);
            return state != null ? state : "";
        }

        public void setReadiness (string appName, string state) {
            if (state == "") {
                this.readinessStates.remove(appName);
            } else {
                this.readinessStates.insert(appName, state);
            }
            this.changed();
        }

        public void clearReadiness (string appName) {
            this.readinessStates.remove(appName);
        }

        public void clearAllReadiness () {
            this.readinessStates.remove_all();
        }

        private string? consumeAndClear (ref string? field) {
            string? value = field;
            field = null;
            return value;
        }

        /*
         * Returns the pending action error, if any, and clears it so the
         * same failure is only surfaced once.
         */
        public string? consumeActionError () {
            return this.consumeAndClear(ref this.actionError);
        }

        /*
         * Returns the pending success message, if any, and clears it so the
         * same message is only surfaced once.
         */
        public string? consumeActionSuccess () {
            return this.consumeAndClear(ref this.actionSuccess);
        }

        public bool isPinned (string name) {
            foreach (var pinned in this.pinnedApps) {
                if (pinned == name) {
                    return true;
                }
            }
            return false;
        }

        public void togglePin (string name) {
            if (this.isPinned(name)) {
                var updated = new GLib.List<string>();
                foreach (var pinned in this.pinnedApps) {
                    if (pinned != name) {
                        updated.append(pinned);
                    }
                }
                this.pinnedApps = (owned) updated;
            } else {
                this.pinnedApps.append(name);
            }
            this.saveSettings();
        }

        private string settings_path () {
            string home = GLib.Environment.get_home_dir();
            return home + "/" + SETTINGS_DIR + "/" + SETTINGS_FILE;
        }

        private void ensureSettingsDir () {
            string dir = GLib.Path.get_dirname(this.settings_path());
            if (GLib.File.new_for_path(dir).query_exists()) {
                return;
            }
            try {
                GLib.File.new_for_path(dir).make_directory_with_parents();
            } catch (GLib.Error e) {
                GLib.warning("Could not create settings dir: %s".printf(e.message));
            }
        }

        public void loadSettings () {
            var file = GLib.File.new_for_path(this.settings_path());
            if (!file.query_exists()) {
                return;
            }
            string? contents = FileUtil.readText(this.settings_path());
            if (contents == null) {
                return;
            }
            try {
                var obj = this.parseSettingsObject(contents);
                if (obj == null) {
                    return;
                }
                this.readPathSettings(obj);
                this.readRefreshSettings(obj);
                this.readWindowSettings(obj);
                this.readEngineSettings(obj);
                this.readPinnedApps(obj);
            } catch (GLib.Error e) {
                GLib.warning("Ignoring malformed settings: %s".printf(e.message));
            }
        }

        /*
         * Parses the settings JSONC into its root object, or null
         * when the document has no object at the top.
         */
        private Json.Object? parseSettingsObject (string contents) throws GLib.Error {
            string text = stripJsoncComments(contents);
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
        private void readPathSettings (Json.Object obj) {
            if (obj.has_member("appsDir")) {
                this.appsDir = normalizeAppsDir(obj.get_string_member("appsDir"));
            }
            if (obj.has_member("webAppBrowser")) {
                this.webAppBrowser = obj.get_string_member("webAppBrowser");
            }
            if (obj.has_member("shortNameFallbackCustom")) {
                this.shortNameFallbackCustom = obj.get_string_member("shortNameFallbackCustom");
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
        public void updateAppsDir (string raw) {
            this.appsDir = normalizeAppsDir(raw);
        }

        /*
         * Reads the refresh settings, clamping the poll interval
         * back to the default when it is not positive.
         */
        private void readRefreshSettings (Json.Object obj) {
            if (obj.has_member("refreshInterval")) {
                this.refreshInterval = (int) obj.get_int_member("refreshInterval");
                if (this.refreshInterval < 1) {
                    this.refreshInterval = DEFAULT_REFRESH_INTERVAL;
                }
            }
            if (obj.has_member("pinnedFirst")) {
                this.pinnedFirst = obj.get_boolean_member("pinnedFirst");
            }
        }

        /*
         * Reads the persisted window size.
         */
        private void readWindowSettings (Json.Object obj) {
            if (obj.has_member("windowWidth")) {
                this.windowWidth = (int) obj.get_int_member("windowWidth");
            }
            if (obj.has_member("windowHeight")) {
                this.windowHeight = (int) obj.get_int_member("windowHeight");
            }
        }

        /*
         * Reads the engine settings, keeping only known engines and
         * registry hosts so a hand-edited file cannot break startup.
         */
        private void readEngineSettings (Json.Object obj) {
            if (obj.has_member("containerEngine")) {
                string engine = obj.get_string_member("containerEngine");
                if (engine == "podman" || engine == "docker") {
                    this.containerEngine = engine;
                }
            }
            if (obj.has_member("shortNameFallback")) {
                string fallback = obj.get_string_member("shortNameFallback").strip().down();
                if (fallback == "" || RegistryPolicy.isRegistryHost(fallback)) {
                    this.shortNameFallback = fallback;
                }
            }
        }

        /*
         * Reads the pinned app names in saved order.
         */
        private void readPinnedApps (Json.Object obj) {
            if (!obj.has_member("pinned")) {
                return;
            }
            var pinnedArray = obj.get_array_member("pinned");
            for (int i = 0; i < pinnedArray.get_length(); i++) {
                this.pinnedApps.append(pinnedArray.get_string_element(i));
            }
        }

        public void saveSettings () {
            this.ensureSettingsDir();
            var builder = new Json.Builder();
            builder.begin_object();
            builder.set_member_name("appsDir");
            builder.add_string_value(this.appsDir);
            this.writeDisplaySettings(builder);
            this.writeEngineSettings(builder);
            this.writePinnedApps(builder);
            builder.end_object();
            this.writeSettingsJson(builder);
        }

        /*
         * Writes the display settings: poll interval, pinning,
         * window size.
         */
        private void writeDisplaySettings (Json.Builder builder) {
            builder.set_member_name("refreshInterval");
            builder.add_int_value(this.refreshInterval);
            builder.set_member_name("pinnedFirst");
            builder.add_boolean_value(this.pinnedFirst);
            builder.set_member_name("windowWidth");
            builder.add_int_value(this.windowWidth);
            builder.set_member_name("windowHeight");
            builder.add_int_value(this.windowHeight);
        }

        /*
         * Writes the engine settings: browser, engine, registry
         * fallback and its custom value.
         */
        private void writeEngineSettings (Json.Builder builder) {
            builder.set_member_name("webAppBrowser");
            builder.add_string_value(this.webAppBrowser);
            builder.set_member_name("containerEngine");
            builder.add_string_value(this.containerEngine);
            builder.set_member_name("shortNameFallback");
            builder.add_string_value(this.shortNameFallback);
            builder.set_member_name("shortNameFallbackCustom");
            builder.add_string_value(this.shortNameFallbackCustom);
        }

        /*
         * Writes the pinned app names in order.
         */
        private void writePinnedApps (Json.Builder builder) {
            builder.set_member_name("pinned");
            builder.begin_array();
            foreach (var pinned in this.pinnedApps) {
                builder.add_string_value(pinned);
            }
            builder.end_array();
        }

        /*
         * Serializes the document and writes the settings file,
         * warning once when it cannot be written.
         */
        private void writeSettingsJson (Json.Builder builder) {
            var generator = new Json.Generator();
            generator.set_root(builder.get_root());
            size_t len;
            string json = generator.to_data(out len);
            string? error;
            if (!FileUtil.writeText(this.settings_path(), json, out error)) {
                GLib.warning("Could not save settings: %s".printf(error ?? "unknown error"));
            }
        }

        public signal void changed ();

        public signal void action_log_changed ();

        /*
         * Appends one line to the live action log. Must run on the GTK
         * main thread; worker threads forward through MainContext.invoke.
         */
        public void appendActionLog (string line) {
            if (this.actionLog == "") {
                this.actionLog = line;
            } else {
                this.actionLog += "\n" + line;
            }
            /*
             * Keep the buffer bounded so a chatty compose run cannot
             * grow it without limit; keep the tail the user reads.
             */
            if (this.actionLog.length > LOG_MAX_CHARS) {
                int cut = this.actionLog.length - LOG_MAX_CHARS;
                int nl = this.actionLog.index_of("\n", cut);
                if (nl >= 0) {
                    this.actionLog = this.actionLog.substring(nl + 1);
                } else {
                    this.actionLog = this.actionLog.substring(cut);
                }
            }
            this.action_log_changed();
        }

        public void clearActionLog () {
            this.actionTitle = "";
            this.actionApp = "";
            this.actionLog = "";
            this.actionStatus = "";
        }

    }
}
