namespace Logic {
    /*
     * ShortcutStore — managed .desktop shortcuts and app-mode browser
     * profiles. Extracted from ComposeDeck so orchestration stays in
     * ComposeDeck and shortcut files stay here.
     */
    public class ShortcutStore {
        /*
         * Entry names of managed shortcuts in one directory:
         * composedeck-* .desktop files, minus the path being saved.
         * Null when the directory cannot be opened.
         */
        internal static GLib.List<string>? managedShortcutEntries (string dirPath, string prefix,
            string excludePath = "") {
            var entries = new GLib.List<string>();
            try {
                var handle = GLib.Dir.open(dirPath);
                string? entry;
                while ((entry = handle.read_name()) != null) {
                    if (!entry.has_prefix(prefix) || !entry.has_suffix(".desktop")) {
                        continue;
                    }
                    if (excludePath != "" && dirPath + "/" + entry == excludePath) {
                        continue;
                    }
                    entries.append(entry);
                }
            } catch (GLib.Error e) {
                return null;
            }
            return entries;
        }

        /*
         * Produces the filename-safe part of a published shortcut name.
         */
        public static string shortcutSlug (string value) {
            string lower = value.down();
            var safe = new GLib.StringBuilder();
            for (int i = 0; i < lower.length; i++) {
                char ch = lower[i];
                if ((ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') || ch == '-' || ch == '.') {
                    safe.append_c(ch);
                } else {
                    safe.append_c('-');
                }
            }
            return safe.str;
        }

        /*
         * The basename of the managed shortcut file for one app and port.
         */
        public static string portShortcutFileName (string appName, uint port) {
            return "composedeck-%s-%u.desktop".printf(ShortcutStore.shortcutSlug(appName), port);
        }

        /*
         * The full path of the managed shortcut file for one app and
         * port. Uses the host data dir: inside Flatpak, XDG_DATA_HOME
         * points at the sandbox-private ~/.var/app/<id>/data.
         */
        public static string shortcutPathFor (string appName, uint port) {
            return GLib.Environment.get_home_dir() + "/.local/share/applications/" +
                ShortcutStore.portShortcutFileName(appName, port);
        }

        /*
         * A bundled icon to prefill the shortcut dialog: well-known
         * filenames inside the app folder, most specific first —
         * icon-<service>-<port>, then icon-<service>, then plain
         * icon, each preferring SVG over PNG. The container port is
         * the stable number the app author knows, so the match
         * survives host-port reallocation.
         */
        public static string probeAppIcon (string appPath, string service, int containerPort) {
            string[] candidates;
            if (service != "" && containerPort > 0) {
                candidates = {
                    "icon-%s-%d.svg".printf(service, containerPort),
                    "icon-%s-%d.png".printf(service, containerPort),
                    "icon-%s.svg".printf(service),
                    "icon-%s.png".printf(service),
                    "icon.svg",
                    "icon.png"
                };
            } else if (service != "") {
                candidates = {
                    "icon-%s.svg".printf(service),
                    "icon-%s.png".printf(service),
                    "icon.svg",
                    "icon.png"
                };
            } else {
                candidates = { "icon.svg", "icon.png" };
            }
            foreach (var file in candidates) {
                string candidate = appPath + "/" + file;
                if (GLib.File.new_for_path(candidate).query_exists()) {
                    return candidate;
                }
            }
            return "";
        }

        /*
         * Returns every shortcut ComposeDeck published for an app. The
         * managed files are named composedeck-<app>-<port>.desktop.
         */
        public static GLib.List<AppShortcut> listAppShortcuts (ComposeApp app) {
            var result = new GLib.List<AppShortcut>();
            string dirPath = GLib.Environment.get_home_dir() + "/.local/share/applications";
            string prefix = "composedeck-" + ShortcutStore.shortcutSlug(app.name) + "-";

            var entries = ShortcutStore.managedShortcutEntries(dirPath, prefix);
            if (entries != null) {
                foreach (var entry in entries) {
                    string portText = entry.substring(prefix.length, entry.length - prefix.length - 8);
                    int parsedPort = PortAllocator.parsePort(portText);
                    if (parsedPort == 0) {
                        continue;
                    }
                    uint port = (uint) parsedPort;
                    var shortcut = AppShortcut.load(dirPath + "/" + entry, port);
                    if (shortcut != null) {
                        result.append(shortcut);
                    }
                }
            }

            result.sort((a, b) => {
                if (a.port != b.port) {
                    return (int) a.port - (int) b.port;
                }
                return GLib.strcmp(a.name, b.name);
            });
            return result;
        }

        /*
         * Whether any managed shortcut already uses this display name.
         * Names stay free-form, but sharing one also shares the GNOME
         * Web profile behind it.
         */
        public static bool shortcutNameUsed (string name, string excludePath) {
            if (name == "") {
                return false;
            }
            string dirPath = GLib.Environment.get_home_dir() + "/.local/share/applications";
            var entries = ShortcutStore.managedShortcutEntries(dirPath, "composedeck-", excludePath);
            if (entries == null) {
                return false;
            }
            foreach (var entry in entries) {
                string path = dirPath + "/" + entry;
                string? rawText = FileUtil.readText(path);
                if (rawText == null) {
                    continue;
                }
                foreach (var line in rawText.split("\n")) {
                    if (line.has_prefix("Name=") && line.substring(5).strip() == name) {
                        return true;
                    }
                }
            }
            return false;
        }

        /*
         * Rewrites all ComposeDeck-managed shortcuts that open in app mode
         * so they use the currently selected browser.
         */
        public static int rewriteAppShortcuts () {
            var state = Application.getState();
            var browser = WebAppBrowser.resolve(state.webAppBrowser);
            if (browser == null) {
                state.actionError = "No app-mode browser is available for the existing shortcuts.";
                state.changed();
                return 0;
            }
            ShortcutLegacy.cleanupLegacyPortalEntries();
            string dirPath = GLib.Environment.get_home_dir() + "/.local/share/applications";
            int updated = 0;
            var entries = ShortcutStore.managedShortcutEntries(dirPath, "composedeck-");
            if (entries == null) {
                state.actionError = "Could not update the existing shortcuts.";
                state.changed();
                return 0;
            }
            foreach (var entry in entries) {
                if (ShortcutStore.rewriteShortcutEntry(dirPath, entry, browser)) {
                    updated++;
                }
            }
            if (updated > 0) {
                state.actionSuccess = "Updated %d shortcut%s.".printf(updated, updated == 1 ? "" : "s");
                state.changed();
            }
            return updated;
        }

        /*
         * Rewrites one managed shortcut into the current app-mode
         * browser form. Returns true when the file was rewritten.
         */
        private static bool rewriteShortcutEntry (string dirPath, string entry, WebAppBrowser browser) {
            string path = dirPath + "/" + entry;
            string? rawText = FileUtil.readText(path);
            if (rawText == null) {
                return false;
            }
            string content = rawText;
            if (!content.contains("X-ComposeDeck-OpenInOwnBrowser=true")) {
                return false;
            }
            string name = "";
            string icon = "";
            string url = "";
            ShortcutContent.parseShortcutFields(content, out name, out icon, out url);
            if (url == "") {
                return false;
            }
            string fileBase = entry.substring(0, entry.length - 8);
            if (name == "") {
                name = fileBase;
            }
            string newContent = ShortcutContent.buildOwnBrowserShortcut(browser, name, icon, url, fileBase);
            if (newContent == content) {
                return false;
            }
            return ShortcutStore.writeRewrittenEntry(path, newContent, browser, content, name);
        }

        /*
         * Writes one rebuilt shortcut and cleans the orphaned profile
         * it replaced. Returns false when nothing was written.
         */
        private static bool writeRewrittenEntry (string path, string newContent, WebAppBrowser browser, string content,
            string name) {
            string? writeError = null;
            if (!FileUtil.writeText(path, newContent, out writeError)) {
                return false;
            }
            ShortcutProfiles.cleanupStaleProfile(browser, content, name, path);
            return true;
        }

        /*
         * Writes (or rewrites) one managed .desktop shortcut, migrating
         * an app-mode profile when the name moves. Returns false with
         * an error message for the toast when nothing was written.
         */
        public static bool savePortShortcut (string appName, uint port, string name, string url, string icon,
            bool ownBrowser, out string? errorMessage) {
            errorMessage = null;
            string shortcutName;
            string shortcutUrl;
            string shortcutIcon;
            ShortcutStore.resolveShortcutFields(appName, port, name, url, icon, out shortcutName, out shortcutUrl, out shortcutIcon);
            if (!ShortcutStore.ensureApplicationsDir(out errorMessage)) {
                return false;
            }
            string path;
            string shortcutFileBase;
            ShortcutStore.prepareShortcutPath(appName, port, out path, out shortcutFileBase);
            string content;
            string oldProfileName = "";
            if (ownBrowser) {
                var browser = ShortcutProfiles.resolveOwnedBrowser(out errorMessage);
                if (browser == null) {
                    return false;
                }
                oldProfileName = ShortcutProfiles.migrateOwnedProfile(browser, path, shortcutName);
                content = ShortcutContent.buildOwnBrowserShortcut(browser, shortcutName, shortcutIcon, shortcutUrl, shortcutFileBase);
            } else {
                content = ShortcutContent.buildPlainShortcut(shortcutName, shortcutUrl, shortcutIcon);
            }
            return ShortcutStore.writeShortcutFile(path, content, oldProfileName, out errorMessage);
        }

        /*
         * Falls back to the app name, a localhost URL and the app
         * icon for blank fields, and prefixes bare hosts with http.
         */
        private static void resolveShortcutFields (string appName, uint port, string name, string url, string icon,
            out string shortcutName, out string shortcutUrl, out string shortcutIcon) {
            shortcutName = name != "" ? name : "%s — localhost:%u".printf(appName, port);
            shortcutUrl = url != "" ? url : "http://localhost:%u".printf(port);
            if (shortcutUrl.index_of("://") < 0) {
                shortcutUrl = "http://" + shortcutUrl;
            }
            shortcutIcon = icon != "" ? icon : "com.a2way.ComposeDeck";
        }

        /*
         * Makes sure the user applications folder exists. Returns
         * false with an error message when it cannot be created.
         */
        private static bool ensureApplicationsDir (out string? errorMessage) {
            errorMessage = null;
            try {
                var dir = GLib.File.new_for_path(GLib.Environment.get_home_dir() + "/.local/share/applications");
                if (!dir.query_exists()) {
                    dir.make_directory_with_parents(null);
                }
            } catch (GLib.Error e) {
                errorMessage = "Could not create the applications folder.";
                return false;
            }
            return true;
        }

        /*
         * Resolves the shortcut path and file base for one app port
         * and sweeps the legacy portal entry for the same segment.
         */
        private static void prepareShortcutPath (string appName, uint port, out string path,
            out string shortcutFileBase) {
            path = ShortcutStore.shortcutPathFor(appName, port);
            shortcutFileBase = GLib.Path.get_basename(path);
            if (shortcutFileBase.has_suffix(".desktop")) {
                shortcutFileBase = shortcutFileBase.substring(0, shortcutFileBase.length - 8);
            }
            ShortcutLegacy.cleanupLegacyPortalEntriesFor(ShortcutLegacy.legacySegment(appName, port));
        }

        /*
         * Writes the shortcut file and cleans the orphaned profile if
         * the old name is no longer shared. Returns false with an
         * error message when nothing was written.
         */
        private static bool writeShortcutFile (string path, string content, string oldProfileName,
            out string? errorMessage) {
            errorMessage = null;
            string? writeError = null;
            if (!FileUtil.writeText(path, content, out writeError)) {
                errorMessage = "Could not create the application shortcut.";
                return false;
            }
            if (oldProfileName != "" && !ShortcutProfiles.webAppProfileShared(oldProfileName, path)) {
                ShortcutProfiles.cleanupWebAppProfile(oldProfileName);
            }
            return true;
        }

        /*
         * Removes one managed .desktop shortcut and its orphaned
         * app-mode profile. Returns null when no shortcut exists
         * (nothing to do), false with an error message when removal
         * fails.
         */
        public static bool? removePortShortcut (string appName, uint port, out string? errorMessage) {
            errorMessage = null;
            string path = ShortcutStore.shortcutPathFor(appName, port);
            var file = GLib.File.new_for_path(path);
            if (!file.query_exists()) {
                return null;
            }
            string name;
            bool profileMode = ShortcutProfiles.readShortcutProfileMode(path, out name);
            if (!ShortcutStore.removeShortcutFile(file, out errorMessage)) {
                return false;
            }
            ShortcutStore.cleanupRemovedShortcut(appName, port, path, profileMode, name);
            return true;
        }

        /*
         * Deletes the shortcut file, with an error message when the
         * delete fails.
         */
        private static bool removeShortcutFile (GLib.File file, out string? errorMessage) {
            errorMessage = null;
            try {
                file.delete(null);
            } catch (GLib.Error e) {
                errorMessage = "Could not remove the application shortcut.";
                return false;
            }
            return true;
        }

        /*
         * Cleans the legacy portal entry and the orphaned profile, if
         * the removed shortcut owned one alone.
         */
        private static void cleanupRemovedShortcut (string appName, uint port, string path, bool profileMode,
            string name) {
            ShortcutLegacy.cleanupLegacyPortalEntriesFor(ShortcutLegacy.legacySegment(appName, port));
            if (profileMode && name != "" && !ShortcutProfiles.webAppProfileShared(name, path)) {
                ShortcutProfiles.cleanupWebAppProfile(name);
            }
        }
    }
}
