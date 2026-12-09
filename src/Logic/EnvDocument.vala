
namespace Logic {
    /*
     * EnvDocument — reads and writes a dotenv file. Unchanged lines are
     * kept verbatim so comments, ordering, and quoting survive a save.
     */
    public class EnvDocument : GLib.Object {
        public GLib.List<EnvLine> lines = new GLib.List<EnvLine>();

        public static string envPath (string appPath) {
            return appPath + "/.env";
        }

        /*
         * The example file authors ship next to the compose file with
         * the keys a project expects and their default values.
         */
        public static string examplePath (string appPath) {
            return appPath + "/.env.example";
        }

        public static EnvDocument load (string path, out string? error) {
            error = null;
            var document = new EnvDocument();
            var file = GLib.File.new_for_path(path);
            if (!file.query_exists()) {
                return document;
            }

            string text;
            if (!FileUtil.readTextWithError(path, out text, out error)) {
                return document;
            }
            document.parse(text);
            return document;
        }

        public bool save (string path, out string? error) {
            error = null;
            unowned GLib.List<EnvLine> current = this.lines;
            GLib.List<EnvLine>? sortedLines = new EnvSorter(current).sorted();
            if (sortedLines != null) {
                this.lines = (owned) sortedLines;
            }

            string text = this.toText();
            if (!FileUtil.writeText(path, text, out error)) {
                return false;
            }

            // Dotenv files commonly hold credentials; keep them private.
            try {
                GLib.File.new_for_path(path).set_attribute_uint32("unix::mode", 0600,
                    GLib.FileQueryInfoFlags.NONE, null);
            } catch (GLib.Error e) {
                GLib.warning("Could not chmod .env: %s".printf(e.message));
            }
            return true;
        }

        public GLib.List<EnvLine> entries () {
            var result = new GLib.List<EnvLine>();
            foreach (var line in this.lines) {
                if (line.kind == EnvLineKind.ENTRY) {
                    result.append(line);
                }
            }
            return result;
        }

        public int entryCount () {
            int count = 0;
            foreach (var line in this.lines) {
                if (line.kind == EnvLineKind.ENTRY) {
                    count++;
                }
            }
            return count;
        }

        public EnvLine? entryFor (string key) {
            foreach (var line in this.lines) {
                if (line.kind == EnvLineKind.ENTRY && line.key == key) {
                    return line;
                }
            }
            return null;
        }

        /*
         * Returns the comment block directly above an entry, with the "#"
         * markers removed. A blank line ends the block.
         */
        public string commentFor (EnvLine line) {
            int start, end;
            this.blockRangeFor(line, out start, out end);
            if (end < 0) {
                return "";
            }

            var text = new GLib.StringBuilder();
            for (int i = start; i < end; i++) {
                string comment = this.lines.nth_data(i).raw.strip();
                if (comment.has_prefix("#")) {
                    comment = comment.substring(1).strip();
                }
                if (comment == "") {
                    continue;
                }
                if (text.len > 0) {
                    text.append_c(' ');
                }
                text.append(comment);
            }
            return text.str;
        }

        public EnvLine appendEntry (string key, string value) {
            this.ensureTrailingBlankLine();
            var line = new EnvLine();
            line.kind = EnvLineKind.ENTRY;
            line.key = key;
            line.value = value;
            line.dirty = true;
            this.lines.append(line);
            return line;
        }

        /*
         * Appends an entry preceded by comment lines, so a key taken
         * from .env.example carries the example's comment block with
         * it. The comments sit directly above the entry with no blank
         * line between, matching how commentFor and EnvSorter
         * associate a block with its entry.
         */
        public EnvLine appendEntryWithComments (string key, string value, string[] commentRaws) {
            this.ensureTrailingBlankLine();
            foreach (var raw in commentRaws) {
                var comment = new EnvLine();
                comment.kind = EnvLineKind.COMMENT;
                comment.raw = raw;
                this.lines.append(comment);
            }
            var line = new EnvLine();
            line.kind = EnvLineKind.ENTRY;
            line.key = key;
            line.value = value;
            line.dirty = true;
            this.lines.append(line);
            return line;
        }

        public void removeLine (EnvLine line) {
            this.lines.remove(line);
        }

        /*
         * Removes an entry and the comment block shown with it (the
         * contiguous COMMENT lines directly above it, the same block
         * commentFor reports), plus the blank separator above that
         * block. Blank lines and everything else stay, so repeated
         * add/remove cycles cannot accumulate orphan comments or
         * stacked blank lines.
         */
        public void removeEntry (EnvLine line) {
            int start, end;
            this.blockRangeFor(line, out start, out end);
            if (end < 0) {
                return;
            }

            while (start > 0 &&
                    this.lines.nth_data(start - 1).kind == EnvLineKind.BLANK) {
                start--;
            }
            for (int i = end; i >= start; i--) {
                this.lines.remove(this.lines.nth_data(i));
            }
            while (this.lines.length() > 0 &&
                    this.lines.nth_data(0).kind == EnvLineKind.BLANK) {
                this.lines.remove(this.lines.nth_data(0));
            }
        }

        /*
         * Entries of another document (e.g. .env.example) whose keys are
         * missing here: skips blank keys and keys already present, and
         * keeps only the first occurrence of each missing key.
         */
        public GLib.List<EnvLine> missingComparedTo (EnvDocument other) {
            var missing = new GLib.List<EnvLine>();
            var present = new GLib.HashTable<string, bool>(GLib.str_hash, GLib.str_equal);
            foreach (var line in this.entries()) {
                present.insert(line.key, true);
            }
            var seen = new GLib.HashTable<string, bool>(GLib.str_hash, GLib.str_equal);
            foreach (var line in other.entries()) {
                if (line.key == "" || present.contains(line.key)) {
                    continue;
                }
                if (seen.contains(line.key)) {
                    continue;
                }
                seen.insert(line.key, true);
                missing.append(line);
            }
            return missing;
        }

        /*
         * The raw "# ..." lines directly above an entry, in file order,
         * joined by newlines. A blank line ends the block.
         */
        public string commentRawsFor (EnvLine line) {
            int start, end;
            this.blockRangeFor(line, out start, out end);
            if (end < 0) {
                return "";
            }

            var raws = new GLib.StringBuilder();
            for (int i = start; i < end; i++) {
                if (raws.len > 0) {
                    raws.append_c('\n');
                }
                raws.append(this.lines.nth_data(i).raw);
            }
            return raws.str;
        }

        /*
         * Locates the comment block directly above an entry: end is the
         * entry index, start is the first contiguous COMMENT line above
         * it. Both are -1 when the line is not in the document.
         */
        private void blockRangeFor (EnvLine line, out int start, out int end) {
            end = -1;
            start = -1;
            int index = 0;
            foreach (var candidate in this.lines) {
                if (candidate == line) {
                    end = index;
                    break;
                }
                index++;
            }
            if (end < 0) {
                return;
            }
            start = end;
            while (start > 0 &&
                    this.lines.nth_data(start - 1).kind == EnvLineKind.COMMENT) {
                start--;
            }
        }

        /*
         * Dotenv files end with a blank line so an entry appended later
         * cannot inherit a trailing comment block. Any stack of trailing
         * blank lines collapses to exactly one, so earlier edits or hand
         * edits cannot accumulate empties at the end of the file.
         */
        private void ensureTrailingBlankLine () {
            while (this.lines.length() > 1 &&
                    this.lines.nth_data(this.lines.length() - 1).kind == EnvLineKind.BLANK &&
                    this.lines.nth_data(this.lines.length() - 2).kind == EnvLineKind.BLANK) {
                this.lines.remove(this.lines.nth_data(this.lines.length() - 1));
            }
            if (this.lines.length() == 0) {
                return;
            }
            if (this.lines.nth_data(this.lines.length() - 1).kind ==
                EnvLineKind.BLANK) {
                return;
            }

            var blank = new EnvLine();
            blank.kind = EnvLineKind.BLANK;
            this.lines.append(blank);
        }

        public string toText () {
            this.ensureTrailingBlankLine();
            var text = new GLib.StringBuilder();
            bool first = true;
            foreach (var line in this.lines) {
                if (!first) {
                    text.append_c('\n');
                }
                text.append(line.render());
                first = false;
            }
            if (!first) {
                text.append_c('\n');
            }
            /*
             * Last line of defense: the file must end with exactly one
             * blank line, no matter how the lines above came to be.
             */
            string rendered = text.str;
            while (rendered.has_suffix("\n\n\n")) {
                rendered = rendered.substring(0, rendered.length - 1);
            }
            return rendered;
        }

        public static bool isValidKey (string key) {
            if (key == "") {
                return false;
            }
            char first = key[0];
            if (!((first >= 'A' && first <= 'Z') ||
                  (first >= 'a' && first <= 'z') ||
                  first == '_')) {
                return false;
            }
            for (int i = 1; i < key.length; i++) {
                char ch = key[i];
                if ((ch >= 'A' && ch <= 'Z') ||
                    (ch >= 'a' && ch <= 'z') ||
                    (ch >= '0' && ch <= '9') ||
                    ch == '_') {
                    continue;
                }
                return false;
            }
            return true;
        }

        public static bool isSecretKey (string key) {
            string upper = key.up();
            string[] markers = {
                "KEY", "TOKEN", "SECRET", "PASSWORD", "PASSWD", "CREDENTIAL"
            };
            foreach (var marker in markers) {
                if (upper.contains(marker)) {
                    return true;
                }
            }
            return false;
        }

        /*
         * Writes a value back into the file. The original quote style is
         * kept; unquoted values only gain quotes when they would otherwise
         * parse differently.
         */
        public static string encodeValue (string value, char quote) {
            if (quote == '\'' && !value.contains("'")) {
                return "'" + value + "'";
            }
            if (quote == '"' || quote == '\'' || EnvDocument.needsQuotes(value)) {
                return "\"" + EnvDocument.escapeDouble(value) + "\"";
            }
            return value;
        }

        private static bool needsQuotes (string value) {
            if (value == "" || value != value.strip()) {
                return true;
            }
            for (int i = 0; i < value.length; i++) {
                char ch = value[i];
                if (ch == '#' || ch == '"' || ch == '\'' || ch == '\\') {
                    return true;
                }
            }
            return false;
        }

        private static string escapeDouble (string value) {
            var escaped = new GLib.StringBuilder();
            for (int i = 0; i < value.length; i++) {
                if (value[i] == '\\' || value[i] == '"') {
                    escaped.append_c('\\');
                }
                escaped.append_c(value[i]);
            }
            return escaped.str;
        }

        private void parse (string text) {
            this.lines = new GLib.List<EnvLine>();
            string body = text.has_suffix("\n")
                ? text.substring(0, text.length - 1) : text;
            if (body == "") {
                if (text != "") {
                    var blank = new EnvLine();
                    blank.kind = EnvLineKind.BLANK;
                    this.lines.append(blank);
                }
                this.ensureTrailingBlankLine();
                return;
            }
            foreach (var rawLine in body.split("\n")) {
                this.lines.append(EnvLineParser.parseLine(rawLine));
            }
            this.ensureTrailingBlankLine();
        }
    }
}
