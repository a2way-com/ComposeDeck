namespace Logic {
    /*
     * ShortcutContent — reads and builds the text of managed
     * .desktop entries: display name, icon, launch URL, and the
     * exec line of app-mode shortcuts.
     */
    public class ShortcutContent {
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
         * Reads the display name, icon and launch URL out of one
         * managed .desktop entry.
         */
        internal static void parseShortcutFields (string content, out string name, out string icon, out string url) {
            name = "";
            icon = "";
            url = "";
            foreach (var line in content.split("\n")) {
                if (line.has_prefix("Name=")) {
                    name = line.substring(5).strip();
                } else if (line.has_prefix("Icon=")) {
                    icon = line.substring(5).strip();
                } else if (line.has_prefix("Exec=")) {
                    url = ShortcutContent.extractExecUrl(line);
                }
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
        internal static string readAppModeShortcutName (string path) {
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
    }
}
