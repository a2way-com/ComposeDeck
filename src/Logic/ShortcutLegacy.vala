namespace Logic {
    /*
     * ShortcutLegacy — removal of desktop entries and browser
     * profiles left by the old GNOME Web portal layout, and the
     * legacy app/port segment those entries are named after.
     */
    internal class ShortcutLegacy {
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

        internal static void deleteRecursively (GLib.File file) {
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
                        ShortcutLegacy.deleteRecursively(child);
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
                    ShortcutLegacy.cleanLegacyDesktopFile(dirPath, prefix, segment);
                }
            }
            foreach (var baseDir in ShortcutProfiles.profileBases()) {
                foreach (var prefix in prefixes) {
                    ShortcutLegacy.cleanLegacyProfileDir(baseDir, prefix, segment);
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
                ShortcutLegacy.deleteRecursively(profile);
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
            ShortcutLegacy.cleanLegacyDesktopEntries(dirs, prefixes);
            ShortcutLegacy.cleanLegacyProfileDirs(prefixes);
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
                        if (!ShortcutLegacy.matchesLegacyPrefix(entry, prefixes)) {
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
            foreach (var baseDir in ShortcutProfiles.profileBases()) {
                try {
                    var handle = GLib.Dir.open(baseDir);
                    string? entry;
                    while ((entry = handle.read_name()) != null) {
                        if (ShortcutLegacy.matchesLegacyPrefix(entry, prefixes)) {
                            ShortcutLegacy.deleteRecursively(GLib.File.new_for_path(baseDir + "/" + entry));
                        }
                    }
                } catch (GLib.Error e) {
                    // Directory may not exist.
                }
            }
        }
    }
}
