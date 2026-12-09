namespace Logic {
    /*
     * ShortcutProfiles — the GNOME Web app-mode profiles behind
     * managed shortcuts: where they live, sharing checks, cleanup,
     * moves on rename, and resolving the owning browser.
     */
    public class ShortcutProfiles {
        /*
         * Directories that may contain GNOME Web app profiles.
         */
        internal static string[] profileBases () {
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
         * Whether another managed shortcut still uses the same web app name.
         */
        public static bool webAppProfileShared (string name, string excludePath) {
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
            foreach (var baseDir in ShortcutProfiles.profileBases()) {
                foreach (var prefix in prefixes) {
                    var profile = GLib.File.new_for_path(baseDir + "/" + prefix + hash);
                    if (profile.query_exists()) {
                        ShortcutLegacy.deleteRecursively(profile);
                    }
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
            foreach (var baseDir in ShortcutProfiles.profileBases()) {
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
         * Drops the leftover app-mode profile when the rewritten
         * shortcut no longer needs one of its own.
         */
        internal static void cleanupStaleProfile (WebAppBrowser browser, string content, string name, string path) {
            if (!browser.profileMode && content.contains("--application-mode") && name != ""
                && !ShortcutProfiles.webAppProfileShared(name, path)) {
                ShortcutProfiles.cleanupWebAppProfile(name);
            }
        }

        /*
         * Resolves the configured app-mode browser. Returns null with
         * an error message when none is installed.
         */
        internal static WebAppBrowser? resolveOwnedBrowser (out string? errorMessage) {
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
        internal static string migrateOwnedProfile (WebAppBrowser browser, string path, string shortcutName) {
            var existing = GLib.File.new_for_path(path);
            if (!existing.query_exists()) {
                return "";
            }
            string oldName = ShortcutContent.readAppModeShortcutName(path);
            if (oldName == "") {
                return "";
            }
            if (browser.profileMode) {
                string newName = shortcutName.replace("\n", " ").replace("\r", " ");
                ShortcutProfiles.moveWebAppProfile(oldName, newName);
                return "";
            }
            return oldName;
        }

        /*
         * Reads the saved name and whether it launched in app mode.
         */
        internal static bool readShortcutProfileMode (string path, out string name) {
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
    }
}
