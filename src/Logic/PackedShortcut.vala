using GLib;
using Json;

namespace Logic {
    /*
     * PackedShortcut — one shortcut suggestion an app ships in its
     * shortcuts.json. Service and container port identify what to
     * link; everything address-like resolves per install, so one
     * manifest works for every copy of the app.
     *
     * Manifest schema (shortcuts.json in the app folder, JSONC):
     *
     * {
     *   "shortcuts": [
     *     {
     *       "service": "web",
     *       "port": 3000,
     *       "name": "My App",
     *       "path": "/",
     *       "icon": "logo.svg",
     *       "ownBrowser": false
     *     }
     *   ]
     * }
     *
     * Only service and port are required. Name defaults to
     * "<app> — localhost:<port>", path to "/", icon to the
     * ComposeDeck icon. Relative icons resolve against the app
     * folder. Entries that do not validate are skipped.
     */
    public class PackedShortcut : GLib.Object {
        public string service = "";
        public int port = 0;
        public string name = "";
        public string path = "/";
        public string icon = "";
        public bool ownBrowser = false;

        private static string optString (Json.Object entry, string member) {
            if (!entry.has_member (member)) return "";
            string? value = entry.get_string_member (member);
            if (value == null) return "";
            return value.strip ();
        }

        public static GLib.List<PackedShortcut> loadFor (string appPath) {
            var result = new GLib.List<PackedShortcut> ();
            var file = GLib.File.new_for_path (appPath + "/shortcuts.json");
            if (!file.query_exists ()) return result;

            try {
                uint8[] raw;
                string etag;
                file.load_contents (null, out raw, out etag);
                string text = ComposeDeck.strip_jsonc_comments ((string) raw);
                var parser = new Json.Parser ();
                parser.load_from_data (text, -1);
                var root = parser.get_root ();
                var obj = root != null ? root.get_object () : null;
                if (obj == null || !obj.has_member ("shortcuts")) return result;
                var array = obj.get_array_member ("shortcuts");
                if (array == null) return result;

                for (int i = 0; i < array.get_length (); i++) {
                    var entry = array.get_object_element (i);
                    if (entry == null) continue;
                    if (!entry.has_member ("service") || !entry.has_member ("port")) continue;
                    var suggestion = new PackedShortcut ();
                    suggestion.service = PackedShortcut.optString (entry, "service");
                    if (suggestion.service == "") continue;
                    suggestion.port = (int) entry.get_int_member ("port");
                    if (suggestion.port <= 0 || suggestion.port > 65535) continue;
                    suggestion.name = PackedShortcut.optString (entry, "name");
                    suggestion.path = PackedShortcut.optString (entry, "path");
                    if (suggestion.path == "") suggestion.path = "/";
                    suggestion.icon = PackedShortcut.optString (entry, "icon");
                    if (entry.has_member ("ownBrowser")) {
                        suggestion.ownBrowser = entry.get_boolean_member ("ownBrowser");
                    }
                    result.append (suggestion);
                }
            } catch (Error e) {
                // No manifest, no suggestions.
            }
            return result;
        }

        /*
         * The app's published host port for this suggestion's container
         * port, or 0 when the service is dormant or unpublished.
         */
        public uint resolvePublicPort (ComposeApp app) {
            foreach (var svc in app.services) {
                if (svc.name != this.service) continue;
                foreach (var published in svc.ports) {
                    if (published.protocol != "tcp") continue;
                    if (published.privatePort == this.port && published.publicPort > 0) {
                        return (uint) published.publicPort;
                    }
                }
            }
            return 0;
        }

        public string buildUrl (uint publicPort) {
            string suffix = this.path;
            if (suffix == "") suffix = "/";
            if (!suffix.has_prefix ("/")) suffix = "/" + suffix;
            return "http://localhost:%u%s".printf (publicPort, suffix);
        }

        /*
         * The icon to prefill: repo-relative files resolve against the
         * app folder, theme names and absolute paths pass through.
         * Missing files fall back to the default icon.
         */
        public string resolveIcon (string appPath) {
            if (this.icon == "") return "";
            if (this.icon.has_prefix ("/")) return this.icon;
            if (!this.icon.contains ("/")) {
                // Bare filename: prefer a repo file, else treat as a theme name.
                string candidate = appPath + "/" + this.icon;
                if (GLib.File.new_for_path (candidate).query_exists ()) return candidate;
                return this.icon;
            }
            string nested = appPath + "/" + this.icon;
            if (GLib.File.new_for_path (nested).query_exists ()) return nested;
            return "";
        }
    }
}
