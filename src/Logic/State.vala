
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
        public int refreshInterval = State.DEFAULT_REFRESH_INTERVAL;
        public bool pinnedFirst = true;
        public int windowWidth = State.DEFAULT_WINDOW_WIDTH;
        public int windowHeight = State.DEFAULT_WINDOW_HEIGHT;
        public string webAppBrowser = "";
        public GLib.List<string> pinnedApps = new GLib.List<string>();

        private const string SETTINGS_DIR = ".ComposeDeck";
        private const string SETTINGS_FILE = "settings.jsonc";
        private const int LOG_MAX_CHARS = 20000;
        internal const int DEFAULT_REFRESH_INTERVAL = 10;
        internal const int DEFAULT_WINDOW_WIDTH = 1000;
        internal const int DEFAULT_WINDOW_HEIGHT = 700;

        public State () {
            this.apps = new GLib.List<ComposeApp>();
            this.selectedApp = null;
            string home = GLib.Environment.get_home_dir();
            this.appsDir = home + "/Apps";
            SettingsStore.load(this);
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
            SettingsStore.save(this);
        }

        public signal void changed ();

        public signal void actionLogChanged ();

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
            if (this.actionLog.length > State.LOG_MAX_CHARS) {
                int cut = this.actionLog.length - State.LOG_MAX_CHARS;
                int nl = this.actionLog.index_of("\n", cut);
                if (nl >= 0) {
                    this.actionLog = this.actionLog.substring(nl + 1);
                } else {
                    this.actionLog = this.actionLog.substring(cut);
                }
            }
            this.actionLogChanged();
        }

        public void clearActionLog () {
            this.actionTitle = "";
            this.actionApp = "";
            this.actionLog = "";
            this.actionStatus = "";
        }
    }
}
