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
        private static GLib.List<string>? managedShortcutEntries (string dirPath, string prefix,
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
                return GLib.strcmp(a.name, b.name);
            });
            return result;
        }

        /*
         * Builds a managed shortcut entry that opens the URL in app mode.
         */
        public static string buildOwnBrowserShortcut (WebAppBrowser browser, string name, string icon, string url,
            string fileBase) {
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
                    cleanLegacyDesktopFile(dirPath, prefix, segment);
                }
            }
            foreach (var baseDir in profileBases()) {
                foreach (var prefix in prefixes) {
                    cleanLegacyProfileDir(baseDir, prefix, segment);
                }
            }
        }

        /*
         * Deletes one legacy portal .desktop file, ignoring failures.
         */
        private static void cleanLegacyDesktopFile (string dirPath, string prefix, string segment) {
            var file = GLib.File.new_for_path(dirPath + "/" + prefix + "composedeck_" + segment + ".desktop");
            if (!file.query_exists()) {
                return;
            }
            try {
                file.delete(null);
            } catch (GLib.Error e) {
                // Ignore.
            }
        }

        /*
         * Recursively deletes one legacy portal profile folder.
         */
        private static void cleanLegacyProfileDir (string baseDir, string prefix, string segment) {
            var profile = GLib.File.new_for_path(baseDir + "/" + prefix + "composedeck_" + segment);
            if (profile.query_exists()) {
                deleteRecursively(profile);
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
            cleanLegacyDesktopEntries(dirs, prefixes);
            cleanLegacyProfileDirs(prefixes);
        }

        /*
         * Matches managed legacy portal names by their known prefixes.
         */
        private static bool matchesLegacyPrefix (string entry, string[] prefixes) {
            foreach (var prefix in prefixes) {
                if (entry.has_prefix(prefix)) {
                    return true;
                }
            }
            return false;
        }

        /*
         * Deletes matching legacy portal .desktop files, ignoring
         * missing directories and individual failures.
         */
        private static void cleanLegacyDesktopEntries (string[] dirs, string[] prefixes) {
            foreach (var dirPath in dirs) {
                try {
                    var handle = GLib.Dir.open(dirPath);
                    string? entry;
                    while ((entry = handle.read_name()) != null) {
                        if (!matchesLegacyPrefix(entry, prefixes)) {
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
        }

        /*
         * Recursively deletes matching legacy portal profile folders,
         * ignoring missing base directories.
         */
        private static void cleanLegacyProfileDirs (string[] prefixes) {
            foreach (var baseDir in profileBases()) {
                try {
                    var handle = GLib.Dir.open(baseDir);
                    string? entry;
                    while ((entry = handle.read_name()) != null) {
                        if (matchesLegacyPrefix(entry, prefixes)) {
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
                if (rewriteShortcutEntry(dirPath, entry, browser)) {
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
            parseShortcutFields(content, out name, out icon, out url);
            if (url == "") {
                return false;
            }
            string fileBase = entry.substring(0, entry.length - 8);
            if (name == "") {
                name = fileBase;
            }
            string newContent = buildOwnBrowserShortcut(browser, name, icon, url, fileBase);
            if (newContent == content) {
                return false;
            }
            return writeRewrittenEntry(path, newContent, browser, content, name);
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
            cleanupStaleProfile(browser, content, name, path);
            return true;
        }

        /*
         * Reads the display name, icon and launch URL out of one
         * managed .desktop entry.
         */
        private static void parseShortcutFields (string content, out string name, out string icon, out string url) {
            name = "";
            icon = "";
            url = "";
            foreach (var line in content.split("\n")) {
                if (line.has_prefix("Name=")) {
                    name = line.substring(5).strip();
                } else if (line.has_prefix("Icon=")) {
                    icon = line.substring(5).strip();
                } else if (line.has_prefix("Exec=")) {
                    url = extractExecUrl(line);
                }
            }
        }

        /*
         * Drops the leftover app-mode profile when the rewritten
         * shortcut no longer needs one of its own.
         */
        private static void cleanupStaleProfile (WebAppBrowser browser, string content, string name, string path) {
            if (!browser.profileMode && content.contains("--application-mode") && name != ""
                && !webAppProfileShared(name, path)) {
                cleanupWebAppProfile(name);
            }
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
        public static bool savePortShortcut (string appName, uint port, string name, string url, string icon,
            bool ownBrowser, out string? errorMessage) {
            errorMessage = null;
            string shortcutName;
            string shortcutUrl;
            string shortcutIcon;
            resolveShortcutFields(appName, port, name, url, icon, out shortcutName, out shortcutUrl, out shortcutIcon);
            if (!ensureApplicationsDir(out errorMessage)) {
                return false;
            }
            string path;
            string shortcutFileBase;
            prepareShortcutPath(appName, port, out path, out shortcutFileBase);
            string content;
            string oldProfileName = "";
            if (ownBrowser) {
                var browser = resolveOwnedBrowser(out errorMessage);
                if (browser == null) {
                    return false;
                }
                oldProfileName = migrateOwnedProfile(browser, path, shortcutName);
                content = buildOwnBrowserShortcut(browser, shortcutName, shortcutIcon, shortcutUrl, shortcutFileBase);
            } else {
                content = buildPlainShortcut(shortcutName, shortcutUrl, shortcutIcon);
            }
            return writeShortcutFile(path, content, oldProfileName, out errorMessage);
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
            path = shortcutPathFor(appName, port);
            shortcutFileBase = GLib.Path.get_basename(path);
            if (shortcutFileBase.has_suffix(".desktop")) {
                shortcutFileBase = shortcutFileBase.substring(0, shortcutFileBase.length - 8);
            }
            cleanupLegacyPortalEntriesFor(legacySegment(appName, port));
        }

        /*
         * Resolves the configured app-mode browser. Returns null with
         * an error message when none is installed.
         */
        private static WebAppBrowser? resolveOwnedBrowser (out string? errorMessage) {
            errorMessage = null;
            var browser = WebAppBrowser.resolve(Application.getState().webAppBrowser);
            if (browser == null) {
                errorMessage =
                    "No app-mode browser found. Install Chromium, Chrome, Brave, Edge, Vivaldi, or GNOME Web.";
            }
            return browser;
        }

        /*
         * Migrates the app-mode profile when the shortcut name moved.
         * Returns the old profile name when it must be cleaned after
         * the save, or empty when there is nothing to clean.
         */
        private static string migrateOwnedProfile (WebAppBrowser browser, string path, string shortcutName) {
            var existing = GLib.File.new_for_path(path);
            if (!existing.query_exists()) {
                return "";
            }
            string oldName = readAppModeShortcutName(path);
            if (oldName == "") {
                return "";
            }
            if (browser.profileMode) {
                string newName = shortcutName.replace("\n", " ").replace("\r", " ");
                moveWebAppProfile(oldName, newName);
                return "";
            }
            return oldName;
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
            string name;
            bool profileMode = readShortcutProfileMode(path, out name);
            if (!removeShortcutFile(file, out errorMessage)) {
                return false;
            }
            cleanupRemovedShortcut(appName, port, path, profileMode, name);
            return true;
        }

        /*
         * Reads the saved name and whether it launched in app mode.
         */
        private static bool readShortcutProfileMode (string path, out string name) {
            name = "";
            string? existingContent = FileUtil.readText(path);
            if (existingContent == null) {
                return false;
            }
            bool profileMode = existingContent.contains("--application-mode");
            foreach (var line in existingContent.split("\n")) {
                if (line.has_prefix("Name=")) {
                    name = line.substring(5).strip();
                }
            }
            return profileMode;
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
            cleanupLegacyPortalEntriesFor(legacySegment(appName, port));
            if (profileMode && name != "" && !webAppProfileShared(name, path)) {
                cleanupWebAppProfile(name);
            }
        }
    }
}
