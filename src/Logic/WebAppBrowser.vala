
namespace Logic {
    /*
     * WebAppBrowser — a host browser that can open a URL in app mode.
     */
    public class WebAppBrowser {
        private static GLib.List<WebAppBrowser> cachedBrowsers = new GLib.List<WebAppBrowser>();
        private static bool hasProbe = false;

        public string id { get; private set; }
        public string name { get; private set; }
        public string execPrefix { get; private set; }
        public bool equalsFlag { get; private set; }
        public bool profileMode { get; private set; }
        public string profilePrefix { get; private set; }

        public WebAppBrowser (string id, string name, string execPrefix, bool equalsFlag,
                              bool profileMode = false, string profilePrefix = "") {
            this.id = id;
            this.name = name;
            this.execPrefix = execPrefix;
            this.equalsFlag = equalsFlag;
            this.profileMode = profileMode;
            this.profilePrefix = profilePrefix;
        }

        public string buildExec (string url, string desktopId = "") {
            string safe = url.replace("\"", "%22").replace("\n", "");
            if (this.profileMode) {
                if (desktopId == "") {
                    return "";
                }
                string safeId = desktopId.replace("\"", "%22").replace("\n", "");
                return "%s --application-mode=%s.desktop \"%s\"".printf(this.execPrefix, safeId, safe);
            }
            if (this.equalsFlag) {
                return "%s --app=\"%s\"".printf(this.execPrefix, safe);
            }
            return "%s --application-mode \"%s\"".printf(this.execPrefix, safe);
        }

        /*
         * Probes the host for installed browsers that support app mode.
         * Flatpak browsers are included; GNOME Web uses --application-mode.
         */
        public static void invalidateDetection () {
            WebAppBrowser.hasProbe = false;
            WebAppBrowser.cachedBrowsers = new GLib.List<WebAppBrowser>();
        }

        public static GLib.List<WebAppBrowser> detect () {
            var result = new GLib.List<WebAppBrowser>();

            if (!WebAppBrowser.hasProbe) {
                string probe = WebAppBrowser.probeHost();
                WebAppBrowser.hasProbe = true;
                var seenNames = new GLib.HashTable<string, bool>(GLib.str_hash, GLib.str_equal);
                foreach (var rawLine in probe.split("\n")) {
                    string line = rawLine.strip();
                    if (line == "") {
                        continue;
                    }
                    var browser = WebAppBrowser.fromDetection(line);
                    if (browser == null) {
                        continue;
                    }
                    if (seenNames.contains(browser.name)) {
                        continue;
                    }
                    seenNames.insert(browser.name, true);
                    WebAppBrowser.cachedBrowsers.append(browser);
                }
            }

            foreach (var browser in WebAppBrowser.cachedBrowsers) {
                result.append(browser);
            }
            return result;
        }

        private static string probeHost () {
            string script =
                "for b in chromium chromium-browser google-chrome google-chrome-stable " +
                "brave-browser microsoft-edge microsoft-edge-stable vivaldi vivaldi-stable " +
                "epiphany; do command -v \"$b\" >/dev/null 2>&1 && echo \"bin:$b\"; done; " +
                "installed=$(flatpak list --app --columns=application 2>/dev/null | tr '\\n' ' '); " +
                "for id in org.chromium.Chromium com.google.Chrome com.brave.Browser " +
                "com.microsoft.Edge com.vivaldi.Vivaldi org.gnome.Epiphany org.gnome.Ephemeral; " +
                "do case \" $installed \" in *\" $id \"*) echo \"flatpak:$id\";; esac; done";
            string[] argv = { "flatpak-spawn", "--host", "timeout", "5", "sh", "-c", script };

            try {
                var process = new GLib.Subprocess.newv(
                    argv,
                    GLib.SubprocessFlags.STDOUT_PIPE | GLib.SubprocessFlags.STDERR_SILENCE);
                string? output = null;
                string? err = null;
                process.communicate_utf8(null, null, out output, out err);
                return output != null ? output : "";
            } catch (GLib.Error e) {
                return "";
            }
        }

        private static GLib.HashTable<string, WebAppBrowser>? browserTable = null;

        private static void insertBinBrowsers (GLib.HashTable<string, WebAppBrowser> table) {
            table.insert("bin:chromium", new WebAppBrowser("bin:chromium", "Chromium", "chromium", true));
            table.insert("bin:chromium-browser",
                new WebAppBrowser("bin:chromium-browser", "Chromium", "chromium-browser", true));
            table.insert("bin:google-chrome",
                new WebAppBrowser("bin:google-chrome", "Google Chrome", "google-chrome", true));
            table.insert("bin:google-chrome-stable",
                new WebAppBrowser("bin:google-chrome-stable", "Google Chrome", "google-chrome-stable", true));
            table.insert("bin:brave-browser", new WebAppBrowser("bin:brave-browser", "Brave", "brave-browser", true));
            table.insert("bin:microsoft-edge",
                new WebAppBrowser("bin:microsoft-edge", "Microsoft Edge", "microsoft-edge", true));
            table.insert("bin:microsoft-edge-stable",
                new WebAppBrowser("bin:microsoft-edge-stable", "Microsoft Edge", "microsoft-edge-stable", true));
            table.insert("bin:vivaldi", new WebAppBrowser("bin:vivaldi", "Vivaldi", "vivaldi", true));
            table.insert("bin:vivaldi-stable",
                new WebAppBrowser("bin:vivaldi-stable", "Vivaldi", "vivaldi-stable", true));
            table.insert("bin:epiphany",
                new WebAppBrowser("bin:epiphany", "GNOME Web", "epiphany", false, true, "org.gnome.Epiphany.WebApp_"));
        }

        private static void insertFlatpakBrowsers (GLib.HashTable<string, WebAppBrowser> table) {
            table.insert("flatpak:org.chromium.Chromium",
                new WebAppBrowser("flatpak:org.chromium.Chromium", "Chromium (Flatpak)",
                    "flatpak run org.chromium.Chromium", true));
            table.insert("flatpak:com.google.Chrome",
                new WebAppBrowser("flatpak:com.google.Chrome", "Google Chrome (Flatpak)",
                    "flatpak run com.google.Chrome", true));
            table.insert("flatpak:com.brave.Browser",
                new WebAppBrowser("flatpak:com.brave.Browser", "Brave (Flatpak)", "flatpak run com.brave.Browser",
                    true));
            table.insert("flatpak:com.microsoft.Edge",
                new WebAppBrowser("flatpak:com.microsoft.Edge", "Microsoft Edge (Flatpak)",
                    "flatpak run com.microsoft.Edge", true));
            table.insert("flatpak:com.vivaldi.Vivaldi",
                new WebAppBrowser("flatpak:com.vivaldi.Vivaldi", "Vivaldi (Flatpak)", "flatpak run com.vivaldi.Vivaldi",
                    true));
            table.insert("flatpak:org.gnome.Epiphany",
                new WebAppBrowser("flatpak:org.gnome.Epiphany", "GNOME Web (Flatpak)", "flatpak run org.gnome.Epiphany",
                    false, true, "org.gnome.Epiphany.WebApp_"));
            table.insert("flatpak:org.gnome.Ephemeral",
                new WebAppBrowser("flatpak:org.gnome.Ephemeral", "GNOME Web (Flatpak)",
                    "flatpak run org.gnome.Ephemeral", false, true, "org.gnome.Ephemeral.WebApp_"));
        }

        private static GLib.HashTable<string, WebAppBrowser> detectionTable () {
            if (WebAppBrowser.browserTable != null) {
                return WebAppBrowser.browserTable;
            }
            var table = new GLib.HashTable<string, WebAppBrowser>(GLib.str_hash, GLib.str_equal);
            WebAppBrowser.insertBinBrowsers(table);
            WebAppBrowser.insertFlatpakBrowsers(table);
            WebAppBrowser.browserTable = table;
            return table;
        }

        private static WebAppBrowser? fromDetection (string line) {
            return WebAppBrowser.detectionTable().lookup(line);
        }

        /*
         * Resolves the preferred browser id, or the first detected browser
         * when no preference is set. Returns null when nothing is available
         * or the preferred browser is no longer installed.
         */
        public static WebAppBrowser? resolve (string preferredId) {
            if (preferredId != "") {
                /*
                 * Trust the stored ID without probing the host; Settings is
                 * the place where the installed-browser list is refreshed.
                 */
                return WebAppBrowser.fromDetection(preferredId);
            }

            var browsers = WebAppBrowser.detect();
            if (browsers.length() == 0) {
                return null;
            }
            return browsers.nth_data(0);
        }
    }
}
