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
        private static GLib.List<string>? managedShortcutEntries (string dirPath, string prefix, string excludePath = "") {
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
            return "composedeck-%s-%u.desktop".printf(shortcutSlug(appName), port);
        }

        /*
         * The full path of the managed shortcut file for one app and
         * port. Uses the host data dir: inside Flatpak, XDG_DATA_HOME
         * points at the sandbox-private ~/.var/app/<id>/data.
         */
        public static string shortcutPathFor (string appName, uint port) {
            return GLib.Environment.get_home_dir() + "/.local/share/applications/" +
                portShortcutFileName(appName, port);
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
            string prefix = "composedeck-" + shortcutSlug(app.name) + "-";

            var entries = managedShortcutEntries(dirPath, prefix);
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
                return strcmp(a.name, b.name);
            });
            return result;
        }

        /*
         * Builds a managed shortcut entry that opens the URL in app mode.
         */
        public static string buildOwnBrowserShortcut (WebAppBrowser browser, string name, string icon, string url, string fileBase) {
            string safeName = name.replace("\n", " ").replace("\r", " ");
            string safeUrl = url.replace("\"", "%22").replace("\n", "");
            string safeIcon = icon.replace("\n", " ").replace("\r", " ");

            string execLine;
            string wmClass = "";
            if (browser.profileMode) {
                execLine = browser.buildExec(safeUrl, fileBase);
                wmClass = browser.profilePrefix + GLib.Checksum.compute_for_string(GLib.ChecksumType.SHA1, safeName);
            } else {
                execLine = browser.buildExec(safeUrl, "");
            }

            string content = "[Desktop Entry]\n" +
                "Version=1.0\n" +
                "Type=Application\n" +
                "Name=%s\n".printf(safeName) +
                "Comment=Open %s\n".printf(safeName) +
                "Exec=%s\n".printf(execLine) +
                "Icon=%s\n".printf(safeIcon) +
                "Terminal=false\n" +
                "Categories=Network;\n" +
                "X-ComposeDeck-OpenInOwnBrowser=true\n";
            if (wmClass != "") {
                content += "StartupWMClass=%s\n".printf(wmClass);
            }
            return content;
        }

        /*
         * Directories that may contain GNOME Web app profiles.
         */
        private static string[] profileBases () {
            string home = GLib.Environment.get_home_dir();
            return {
                home + "/.local/share",
                home + "/.cache",
                home + "/.config",
                home + "/.var/app/org.gnome.Epiphany/data",
                home + "/.var/app/org.gnome.Epiphany/cache",
                home + "/.var/app/org.gnome.Epiphany/config",
                home + "/.var/app/org.gnome.Ephemeral/data",
                home + "/.var/app/org.gnome.Ephemeral/cache",
                home + "/.var/app/org.gnome.Ephemeral/config"
            };
        }

        /*
         * Builds the legacy app/port segment used by the old portal layout.
         */
        public static string legacySegment (string appName, uint port) {
            string lower = appName.down();
            var safe = new GLib.StringBuilder();
            for (int i = 0; i < lower.length; i++) {
                char ch = lower[i];
                if ((ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9')) {
                    safe.append_c(ch);
                } else {
                    safe.append_c('_');
                }
            }
            return safe.str + "_" + port.to_string();
        }

        private static void deleteRecursively (GLib.File file) {
            try {
                if (file.query_file_type(GLib.FileQueryInfoFlags.NOFOLLOW_SYMLINKS, null) != GLib.FileType.DIRECTORY) {
                    file.delete(null);
                    return;
                }
                var enumerator = file.enumerate_children(
                    "standard::name,standard::type",
                    GLib.FileQueryInfoFlags.NOFOLLOW_SYMLINKS, null);
                GLib.FileInfo? info;
                while ((info = enumerator.next_file(null)) != null) {
                    var child = file.get_child(info.get_name());
                    if (info.get_file_type() == GLib.FileType.DIRECTORY) {
                        deleteRecursively(child);
                    } else {
                        try {
                            child.delete(null);
                        } catch (GLib.Error e) {
                            // Ignore individual files.
                        }
                    }
                }
                enumerator.close(null);
                file.delete(null);
            } catch (GLib.Error e) {
                // Ignore.
            }
        }

        /*
         * Removes legacy portal files and profiles for one app/port.
         */
        public static void cleanupLegacyPortalEntriesFor (string segment) {
            string home = GLib.Environment.get_home_dir();
            string[] dirs = {
                home + "/.local/share/applications",
                home + "/.local/share/xdg-desktop-portal/applications"
            };
            string[] prefixes = {
                "org.gnome.Epiphany.WebApp_",
                "org.gnome.Ephemeral.WebApp_"
            };

            foreach (var dirPath in dirs) {
                foreach (var prefix in prefixes) {
                    var file = GLib.File.new_for_path(dirPath + "/" + prefix + "composedeck_" + segment + ".desktop");
                    if (!file.query_exists()) {
                        continue;
                    }
                    try {
                        file.delete(null);
                    } catch (GLib.Error e) {
                        // Ignore.
                    }
                }
            }

            foreach (var baseDir in profileBases()) {
                foreach (var prefix in prefixes) {
                    var profile = GLib.File.new_for_path(baseDir + "/" + prefix + "composedeck_" + segment);
                    if (profile.query_exists()) {
                        deleteRecursively(profile);
                    }
                }
            }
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
            var entries = managedShortcutEntries(dirPath, "composedeck-", excludePath);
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
         * Whether another managed shortcut still uses the same web app name.
         */
        public static bool webAppProfileShared (string name, string excludePath) {
            if (name == "") {
                return false;
            }
            string dirPath = GLib.Environment.get_home_dir() + "/.local/share/applications";
            var entries = managedShortcutEntries(dirPath, "composedeck-", excludePath);
            if (entries == null) {
                return false;
            }
            foreach (var entry in entries) {
                string path = dirPath + "/" + entry;
                string? rawText = FileUtil.readText(path);
                if (rawText == null) {
                    continue;
                }
                string other = rawText;
                if (!other.contains("X-ComposeDeck-OpenInOwnBrowser=true")) {
                    continue;
                }
                if (!other.contains("--application-mode")) {
                    continue;
                }
                foreach (var line in other.split("\n")) {
                    if (line.has_prefix("Name=") && line.substring(5).strip() == name) {
                        return true;
                    }
                }
            }
            return false;
        }

        /*
         * Removes the GNOME Web profile for a shortcut name.
         */
        public static void cleanupWebAppProfile (string name) {
            if (name == "") {
                return;
            }
            string hash = GLib.Checksum.compute_for_string(GLib.ChecksumType.SHA1, name);
            string[] prefixes = {
                "org.gnome.Epiphany.WebApp_",
                "org.gnome.Ephemeral.WebApp_"
            };
            foreach (var baseDir in profileBases()) {
                foreach (var prefix in prefixes) {
                    var profile = GLib.File.new_for_path(baseDir + "/" + prefix + hash);
                    if (profile.query_exists()) {
                        deleteRecursively(profile);
                    }
                }
            }
        }

        /*
         * Removes desktop entries left by the old GNOME Web portal layout.
         */
        public static void cleanupLegacyPortalEntries () {
            string home = GLib.Environment.get_home_dir();
            string[] dirs = {
                home + "/.local/share/applications",
                home + "/.local/share/xdg-desktop-portal/applications"
            };
            string[] prefixes = {
                "org.gnome.Epiphany.WebApp_composedeck_",
                "org.gnome.Ephemeral.WebApp_composedeck_"
            };

            foreach (var dirPath in dirs) {
                try {
                    var handle = GLib.Dir.open(dirPath);
                    string? entry;
                    while ((entry = handle.read_name()) != null) {
                        bool match = false;
                        foreach (var prefix in prefixes) {
                            if (entry.has_prefix(prefix)) {
                                match = true;
                                break;
                            }
                        }
                        if (!match) {
                            continue;
                        }
                        try {
                            GLib.File.new_for_path(dirPath + "/" + entry).delete(null);
                        } catch (GLib.Error e) {
                            // Ignore individual failures.
                        }
                    }
                } catch (GLib.Error e) {
                    // Directory may not exist.
                }
            }

            foreach (var baseDir in profileBases()) {
                try {
                    var handle = GLib.Dir.open(baseDir);
                    string? entry;
                    while ((entry = handle.read_name()) != null) {
                        bool match = false;
                        foreach (var prefix in prefixes) {
                            if (entry.has_prefix(prefix)) {
                                match = true;
                                break;
                            }
                        }
                        if (match) {
                            deleteRecursively(GLib.File.new_for_path(baseDir + "/" + entry));
                        }
                    }
                } catch (GLib.Error e) {
                    // Directory may not exist.
                }
            }
        }

        /*
         * Moves GNOME Web profile data when a shortcut's name changes.
         */
        public static void moveWebAppProfile (string oldName, string newName) {
            if (oldName == "" || newName == "" || oldName == newName) {
                return;
            }

            string oldHash = GLib.Checksum.compute_for_string(GLib.ChecksumType.SHA1, oldName);
            string newHash = GLib.Checksum.compute_for_string(GLib.ChecksumType.SHA1, newName);
            string[] prefixes = {
                "org.gnome.Epiphany.WebApp_",
                "org.gnome.Ephemeral.WebApp_"
            };
            foreach (var baseDir in profileBases()) {
                foreach (var prefix in prefixes) {
                    var oldProfile = GLib.File.new_for_path(baseDir + "/" + prefix + oldHash);
                    var newProfile = GLib.File.new_for_path(baseDir + "/" + prefix + newHash);
                    if (!oldProfile.query_exists() || newProfile.query_exists()) {
                        continue;
                    }
                    try {
                        oldProfile.move(newProfile, GLib.FileCopyFlags.NONE, null, null);
                    } catch (GLib.Error e) {
                        // Leave the old profile in place.
                    }
                }
            }
        }

        /*
         * Extracts the last quoted URL from a desktop Exec line.
         */
        public static string extractExecUrl (string line) {
            string last = "";
            int pos = 0;
            while (true) {
                int q1 = line.index_of("\"", pos);
                if (q1 < 0) {
                    break;
                }
                int q2 = line.index_of("\"", q1 + 1);
                if (q2 < 0) {
                    break;
                }
                last = line.substring(q1 + 1, q2 - q1 - 1);
                pos = q2 + 1;
            }
            int http = last.index_of("http://");
            if (http < 0) {
                http = last.index_of("https://");
            }
            if (http > 0) {
                last = last.substring(http);
            }
            return last;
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

            cleanupLegacyPortalEntries();
            string dirPath = GLib.Environment.get_home_dir() + "/.local/share/applications";
            int updated = 0;

            var entries = managedShortcutEntries(dirPath, "composedeck-");
            if (entries == null) {
                state.actionError = "Could not update the existing shortcuts.";
                state.changed();
                return 0;
            }
            foreach (var entry in entries) {
                string path = dirPath + "/" + entry;

                string? rawText = FileUtil.readText(path);
                if (rawText == null) {
                    continue;
                }
                string content = rawText;
                if (!content.contains("X-ComposeDeck-OpenInOwnBrowser=true")) {
                    continue;
                }

                string name = "";
                string icon = "";
                string url = "";
                foreach (var line in content.split("\n")) {
                    if (line.has_prefix("Name=")) {
                        name = line.substring(5).strip();
                    } else if (line.has_prefix("Icon=")) {
                        icon = line.substring(5).strip();
                    } else if (line.has_prefix("Exec=")) {
                        url = extractExecUrl(line);
                    }
                }
                if (url == "") {
                    continue;
                }
                if (name == "") {
                    name = entry.substring(0, entry.length - 8);
                }

                string fileBase = entry.substring(0, entry.length - 8);
                string newContent = buildOwnBrowserShortcut(browser, name, icon, url, fileBase);
                if (newContent == content) {
                    continue;
                }

                string? writeError = null;
                if (FileUtil.writeText(path, newContent, out writeError)) {
                    if (!browser.profileMode && content.contains("--application-mode") && name != ""
                        && !webAppProfileShared(name, path)) {
                        cleanupWebAppProfile(name);
                    }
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
         * A plain (non app-mode) managed .desktop entry that opens the
         * URL with the default handler.
         */
        public static string buildPlainShortcut (string name, string url, string icon) {
            string safeName = name.replace("\n", " ").replace("\r", " ");
            string safeUrl = url.replace("\"", "%22").replace("\n", "");
            string safeIcon = icon.replace("\n", " ").replace("\r", " ");
            return "[Desktop Entry]\n" +
                "Version=1.0\n" +
                "Type=Application\n" +
                "Name=%s\n".printf(safeName) +
                "Comment=Open %s\n".printf(safeName) +
                "Exec=xdg-open \"%s\"\n".printf(safeUrl) +
                "Icon=%s\n".printf(safeIcon) +
                "Terminal=false\n" +
                "Categories=Network;\n";
        }

        /*
         * The Name= value of an existing app-mode shortcut, or "" when
         * the file is missing, unreadable, or not an app-mode entry.
         * Used to migrate or clean up the browser profile on rename.
         */
        private static string readAppModeShortcutName (string path) {
            string? text = FileUtil.readText(path);
            if (text == null || !text.contains("--application-mode")) {
                return "";
            }
            string name = "";
            foreach (var line in text.split("\n")) {
                if (line.has_prefix("Name=")) {
                    name = line.substring(5).strip();
                }
            }
            return name;
        }

        /*
         * Writes (or rewrites) one managed .desktop shortcut, migrating
         * an app-mode profile when the name moves. Returns false with
         * an error message for the toast when nothing was written.
         */
        public static bool savePortShortcut (string appName, uint port, string name, string url, string icon, bool ownBrowser, out string? errorMessage) {
            errorMessage = null;
            string shortcutName = name != "" ? name : "%s — localhost:%u".printf(appName, port);
            string shortcutUrl = url != "" ? url : "http://localhost:%u".printf(port);
            if (shortcutUrl.index_of("://") < 0) {
                shortcutUrl = "http://" + shortcutUrl;
            }
            string shortcutIcon = icon != "" ? icon : "com.a2way.ComposeDeck";

            try {
                var dir = GLib.File.new_for_path(GLib.Environment.get_home_dir() + "/.local/share/applications");
                if (!dir.query_exists()) {
                    dir.make_directory_with_parents(null);
                }
            } catch (GLib.Error e) {
                errorMessage = "Could not create the applications folder.";
                return false;
            }

            string path = shortcutPathFor(appName, port);
            string shortcutFileBase = GLib.Path.get_basename(path);
            if (shortcutFileBase.has_suffix(".desktop")) {
                shortcutFileBase = shortcutFileBase.substring(0, shortcutFileBase.length - 8);
            }

            cleanupLegacyPortalEntriesFor(legacySegment(appName, port));

            string oldProfileName = "";
            string content;
            if (ownBrowser) {
                var browser = WebAppBrowser.resolve(Application.getState().webAppBrowser);
                if (browser == null) {
                    errorMessage = "No app-mode browser found. Install Chromium, Chrome, Brave, Edge, Vivaldi, or GNOME Web.";
                    return false;
                }

                var existing = GLib.File.new_for_path(path);
                if (existing.query_exists()) {
                    string oldName = readAppModeShortcutName(path);
                    if (oldName != "") {
                        if (browser.profileMode) {
                            string newName = shortcutName.replace("\n", " ").replace("\r", " ");
                            moveWebAppProfile(oldName, newName);
                        } else {
                            oldProfileName = oldName;
                        }
                    }
                }

                content = buildOwnBrowserShortcut(browser, shortcutName, shortcutIcon, shortcutUrl, shortcutFileBase);
            } else {
                content = buildPlainShortcut(shortcutName, shortcutUrl, shortcutIcon);
            }

            string? writeError = null;
            if (!FileUtil.writeText(path, content, out writeError)) {
                errorMessage = "Could not create the application shortcut.";
                return false;
            }

            if (oldProfileName != "" && !webAppProfileShared(oldProfileName, path)) {
                cleanupWebAppProfile(oldProfileName);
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
            string path = shortcutPathFor(appName, port);
            var file = GLib.File.new_for_path(path);
            if (!file.query_exists()) {
                return null;
            }

            string name = "";
            bool profileMode = false;
            string? existingContent = FileUtil.readText(path);
            if (existingContent != null) {
                profileMode = existingContent.contains("--application-mode");
                foreach (var line in existingContent.split("\n")) {
                    if (line.has_prefix("Name=")) {
                        name = line.substring(5).strip();
                    }
                }
            }

            try {
                file.delete(null);
            } catch (GLib.Error e) {
                errorMessage = "Could not remove the application shortcut.";
                return false;
            }

            cleanupLegacyPortalEntriesFor(legacySegment(appName, port));
            if (profileMode && name != "" && !webAppProfileShared(name, path)) {
                cleanupWebAppProfile(name);
            }
            return true;
        }
    }
}
