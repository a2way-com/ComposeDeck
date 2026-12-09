namespace Logic {
    /*
     * ComposeScalar — best-effort compose scalar reading: trailing
     * comments, quoting, and ${VAR} expansion from the app's .env
     * values with the process environment as fallback.
     */
    public class ComposeScalar {
        /*
         * Removes a trailing " # comment" that is not inside single or
         * double quotes, so compose scalars parse without their comment.
         */
        public static string stripComposeComment (string text) {
            bool inSingle = false;
            bool inDouble = false;
            for (int i = 0; i < text.length; i++) {
                char ch = text[i];
                if (ch == '\'' && !inDouble) {
                    if (i + 1 < text.length && text[i + 1] == '\'') {
                        i++;
                        continue;
                    }
                    inSingle = !inSingle;
                } else if (ch == '"' && !inSingle) {
                    if (i > 0 && text[i - 1] == '\\') {
                        continue;
                    }
                    inDouble = !inDouble;
                } else if (ch == '#' && !inSingle && !inDouble) {
                    if (i > 0 && (text[i - 1] == ' ' || text[i - 1] == '\t')) {
                        return text.substring(0, i).strip();
                    }
                }
            }
            return text.strip();
        }

        public static string unquoteComposeScalar (string text) {
            string trimmed = text.strip();
            if (trimmed.length >= 2) {
                if ((trimmed[0] == '"' && trimmed[trimmed.length - 1] == '"') ||
                    (trimmed[0] == '\'' && trimmed[trimmed.length - 1] == '\'')) {
                    return trimmed.substring(1, trimmed.length - 2);
                }
            }
            return trimmed;
        }

        /*
         * Expands $VAR, ${VAR}, ${VAR:-default}, ${VAR-default},
         * ${VAR:?err}, ${VAR?err}, ${VAR:+alt} and $$ from the app's
         * .env values with the process environment as fallback.
         */
        public static string substituteComposeEnv (string text, GLib.HashTable<string, string> env) {
            if (text == "" || text.index_of("$") < 0) {
                return text;
            }
            var output = new GLib.StringBuilder();
            int i = 0;
            while (i < text.length) {
                char ch = text[i];
                if (ch != '$') {
                    output.append_c(ch);
                    i++;
                    continue;
                }
                if (i + 1 < text.length && text[i + 1] == '$') {
                    output.append_c('$');
                    i += 2;
                    continue;
                }
                if (i + 1 < text.length && text[i + 1] == '{') {
                    i = ComposeScalar.appendBracedVar(output, env, text, i);
                    continue;
                }
                i = ComposeScalar.appendBareVar(output, env, text, i, ch);
            }
            return output.str;
        }

        /*
         * Looks a variable up in the app's .env values first, then in
         * the process environment. Returns null when set nowhere.
         */
        private static string? lookupComposeVar (GLib.HashTable<string, string> env, string varName) {
            if (env.contains(varName)) {
                return env.lookup(varName);
            }
            return GLib.Environment.get_variable(varName);
        }

        /*
         * Scans a variable name ($VAR or ${VAR...}) from the offset
         * and returns the offset just past its last name character.
         */
        private static int scanVarNameEnd (string s, int start) {
            int k = start;
            while (k < s.length) {
                char c = s[k];
                if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
                    (c >= '0' && c <= '9') || c == '_') {
                    k++;
                } else {
                    break;
                }
            }
            return k;
        }

        /*
         * Appends one braced ${...} reference and returns the offset
         * just past it. A missing "}" keeps the "$" literally.
         */
        private static int appendBracedVar (GLib.StringBuilder output, GLib.HashTable<string, string> env, string text,
            int i) {
            int end = text.index_of("}", i + 2);
            if (end < 0) {
                output.append_c(text[i]);
                return i + 1;
            }
            output.append(ComposeScalar.expandBraced(env, text.substring(i + 2, end - (i + 2))));
            return end + 1;
        }

        /*
         * Expands one braced ${...} body: plain names read the value,
         * operator suffixes (:-, -, :+, :?, and their short forms)
         * pick defaults, alternates, or the value itself.
         */
        private static string expandBraced (GLib.HashTable<string, string> env, string inner) {
            int vn = ComposeScalar.scanVarNameEnd(inner, 0);
            string varName = inner.substring(0, vn);
            string rest = vn < inner.length ? inner.substring(vn) : "";
            string? stored = ComposeScalar.lookupComposeVar(env, varName);
            string currentValue = stored ?? "";
            if (rest == "") {
                return currentValue;
            }
            return ComposeScalar.applyVarOperator(env, rest, stored, currentValue);
        }

        /*
         * Applies one braced operator suffix (:-, -, :+, +, :?, ?).
         * Unknown suffixes keep the plain value, matching the
         * original reader, as does the ignored :? error text.
         */
        private static string applyVarOperator (GLib.HashTable<string, string> env, string rest, string? stored,
            string currentValue) {
            if (rest.has_prefix(":-")) {
                if (currentValue != "") {
                    return currentValue;
                }
                return ComposeScalar.substituteComposeEnv(rest.substring(2), env);
            }
            if (rest.has_prefix("-")) {
                if (stored != null) {
                    return currentValue;
                }
                return ComposeScalar.substituteComposeEnv(rest.substring(1), env);
            }
            if (rest.has_prefix(":+") || rest.has_prefix("+")) {
                int plus = rest.index_of("+");
                string alt = plus >= 0 ? rest.substring(plus + 1) : "";
                bool useColon = rest.has_prefix(":");
                bool nonEmpty = currentValue != "";
                if ((useColon && nonEmpty) || (!useColon && stored != null)) {
                    return ComposeScalar.substituteComposeEnv(alt, env);
                }
                return "";
            }
            return currentValue;
        }

        /*
         * Appends one bare $VAR reference and returns the offset just
         * past it. A "$" with no name character after it is kept.
         */
        private static int appendBareVar (GLib.StringBuilder output, GLib.HashTable<string, string> env, string text,
            int i, char ch) {
            int j = ComposeScalar.scanVarNameEnd(text, i + 1);
            if (j == i + 1) {
                output.append_c(ch);
                return i + 1;
            }
            output.append(ComposeScalar.lookupComposeVar(env, text.substring(i + 1, j - (i + 1))) ?? "");
            return j;
        }

        /*
         * One compose scalar with comment stripping, env expansion
         * and quote removal.
         */
        public static string parseComposeScalar (string raw, GLib.HashTable<string, string> env) {
            string noComment = ComposeScalar.stripComposeComment(raw);
            string substituted = ComposeScalar.substituteComposeEnv(noComment, env);
            return ComposeScalar.unquoteComposeScalar(substituted.strip());
        }
    }
}
