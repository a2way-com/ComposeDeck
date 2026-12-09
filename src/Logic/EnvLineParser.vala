namespace Logic {
    /*
     * EnvLineParser — turns one raw dotenv line into an EnvLine:
     * structural lines (blank, comment, raw), entry keys with an
     * optional export prefix, and decoded values with their quote
     * and inline comment.
     */
    internal class EnvLineParser {
        internal static EnvLine parseLine (string rawLine) {
            var line = new EnvLine();
            line.raw = rawLine;
            string trimmed = rawLine.strip();
            var structural = EnvLineParser.classifyStructuralLine(rawLine, trimmed);
            if (structural != null) {
                line.kind = structural;
                return line;
            }
            bool exported;
            int equals = rawLine.index_of("=");
            string? keyName = EnvLineParser.parseEntryKey(rawLine, equals, out exported);
            if (keyName == null) {
                line.kind = EnvLineKind.RAW;
                return line;
            }
            line.kind = EnvLineKind.ENTRY;
            line.key = keyName;
            line.exported = exported;
            EnvLineParser.decodeEntryValue(line, rawLine, equals);
            return line;
        }

        /*
         * Classifies lines without entries: blank lines, comments
         * and lines without "=". Returns null for entry candidates.
         */
        private static EnvLineKind? classifyStructuralLine (string rawLine, string trimmed) {
            if (trimmed == "") {
                return EnvLineKind.BLANK;
            }
            if (trimmed.has_prefix("#")) {
                return EnvLineKind.COMMENT;
            }
            if (rawLine.index_of("=") <= 0) {
                return EnvLineKind.RAW;
            }
            return null;
        }

        /*
         * Parses and validates the entry key, stripping an "export "
         * prefix. Returns null when the key is not a valid name.
         */
        private static string? parseEntryKey (string rawLine, int equals, out bool exported) {
            string name = rawLine.substring(0, equals).strip();
            exported = false;
            if (name.has_prefix("export ")) {
                exported = true;
                name = name.substring(7).strip();
            }
            if (!EnvDocument.isValidKey(name)) {
                return null;
            }
            return name;
        }

        /*
         * Decodes the value part of an entry into its value, quote
         * and trailing comment.
         */
        private static void decodeEntryValue (EnvLine line, string rawLine, int equals) {
            string value;
            char quote;
            string inlineComment;
            EnvLineParser.decodeValue(rawLine.substring(equals + 1), out value, out quote, out inlineComment);
            line.value = value;
            line.quote = quote;
            line.inlineComment = inlineComment;
        }

        private static void decodeValue (string text, out string value,
                                         out char quote, out string inlineComment) {
            quote = (char) 0;
            inlineComment = "";

            int start = 0;
            while (start < text.length &&
                   (text[start] == ' ' || text[start] == '\t')) {
                start++;
            }
            value = text.substring(start);

            if (value.length >= 2) {
                char first = value[0];
                char last = value[value.length - 1];
                if ((first == '"' || first == '\'') && last == first) {
                    quote = first;
                    string inner = value.substring(1, value.length - 2);
                    if (first == '"') {
                        var decoded = new GLib.StringBuilder();
                        int i = 0;
                        while (i < inner.length) {
                            if (inner[i] == '\\' && i + 1 < inner.length) {
                                char next = inner[i + 1];
                                if (next == '"' || next == '\\') {
                                    decoded.append_c(next);
                                    i += 2;
                                    continue;
                                }
                            }
                            decoded.append_c(inner[i]);
                            i++;
                        }
                        inner = decoded.str;
                    }
                    value = inner;
                    return;
                }
            }

            // An unquoted value ends where whitespace is followed by '#'.
            for (int i = 0; i < value.length; i++) {
                if (value[i] == '#' && i > 0 &&
                    (value[i - 1] == ' ' || value[i - 1] == '\t')) {
                    inlineComment = value.substring(i - 1);
                    value = value.substring(0, i - 1);
                    break;
                }
            }
            value = value.strip();
        }
    }
}
