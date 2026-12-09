namespace Logic {
    /*
     * FileUtil — single place for UTF-8 text file reads and writes.
     * Replaces the copied FileUtils.get_contents + byte-loop write_all
     * blocks previously spread across State, EnvDocument, ComposeDeck,
     * ShortcutEditor and LogsDialog.
     */
    public class FileUtil {
        public static string? readText (string path) {
            try {
                string text;
                GLib.FileUtils.get_contents(path, out text);
                return text;
            } catch (GLib.Error e) {
                return null;
            }
        }

        public static bool readTextWithError (string path, out string text, out string? error) {
            error = null;
            text = "";
            try {
                GLib.FileUtils.get_contents(path, out text);
                return true;
            } catch (GLib.Error e) {
                error = e.message;
                return false;
            }
        }

        public static bool writeText (string path, string text, out string? error) {
            error = null;
            try {
                var file = GLib.File.new_for_path(path);
                var stream = file.replace(null, false, GLib.FileCreateFlags.NONE, null);
                var data = new uint8[text.length];
                for (int i = 0; i < text.length; i++) {
                    data[i] = (uint8) text[i];
                }
                stream.write_all(data, null);
                stream.close(null);
                return true;
            } catch (GLib.Error e) {
                error = e.message;
                return false;
            }
        }
    }
}
