namespace Logic {
    /*
     * ComposePorts — best-effort compose port reading: short syntax
     * ("8080:80"), long syntax ({target, published, protocol}), and
     * the checks that keep declared ports from duplicating live ones.
     */
    public class ComposePorts {
        public static bool isLongPortKey (string key) {
            return key == "target" || key == "published" || key == "host_ip" ||
                key == "protocol" || key == "mode" || key == "app_protocol";
        }

        public static bool portExists (AppService service, AppPort port) {
            foreach (var existing in service.ports) {
                if (existing.publicPort == port.publicPort &&
                    existing.privatePort == port.privatePort &&
                    existing.protocol == port.protocol) {
                    return true;
                }
            }
            return false;
        }

        /*
         * Short-syntax port ("8080:80", "127.0.0.1:8080:80/tcp",
         * "${PORT_WEB}:80", "80"). Ranges keep their first port; a
         * non-numeric host (an IP in a two-part entry) means no
         * published port. Null when the container port is unusable.
         */
        public static AppPort? parseShortPort (string raw, GLib.HashTable<string, string> env) {
            string text = ComposePorts.normalizePortText(raw, env);
            if (text == "") {
                return null;
            }
            string proto;
            text = ComposePorts.splitPortProtocol(text, out proto);
            string hostPart;
            string contPart;
            if (!ComposePorts.splitPortParts(text, out hostPart, out contPart)) {
                return null;
            }
            return ComposePorts.buildValidatedPort(hostPart, contPart, proto);
        }

        /*
         * Strips comments, expands env and unquotes one short-syntax
         * port, or empty when nothing usable remains.
         */
        private static string normalizePortText (string raw, GLib.HashTable<string, string> env) {
            string noComment = ComposeScalar.stripComposeComment(raw).strip();
            if (noComment == "") {
                return "";
            }
            string substituted = ComposeScalar.substituteComposeEnv(noComment, env).strip();
            return ComposeScalar.unquoteComposeScalar(substituted.strip());
        }

        /*
         * Splits the "/protocol" suffix off a port, defaulting to
         * tcp, and returns the remaining host:container part.
         */
        private static string splitPortProtocol (string text, out string proto) {
            proto = "tcp";
            int slash = text.last_index_of("/");
            if (slash < 0) {
                return text;
            }
            proto = text.substring(slash + 1).strip().down();
            if (proto == "") {
                proto = "tcp";
            }
            return text.substring(0, slash).strip();
        }

        /*
         * Splits the host and container halves of a port, keeping the
         * last two segments of an IPv6-style value, and drops any
         * range suffix from each half.
         */
        private static bool splitPortParts (string text, out string hostPart, out string contPart) {
            string[] parts = text.split(":");
            hostPart = "";
            contPart = "";
            if (parts.length == 1) {
                contPart = parts[0].strip();
            } else if (parts.length == 2) {
                hostPart = parts[0].strip();
                contPart = parts[1].strip();
            } else if (parts.length >= 3) {
                hostPart = parts[parts.length - 2].strip();
                contPart = parts[parts.length - 1].strip();
            } else {
                return false;
            }
            hostPart = ComposePorts.stripPortRange(hostPart);
            contPart = ComposePorts.stripPortRange(contPart);
            return true;
        }

        /*
         * Drops a range suffix ("8000-8010" publishes from 8000).
         */
        private static string stripPortRange (string part) {
            int dash = part.index_of("-");
            if (dash < 0) {
                return part;
            }
            return part.substring(0, dash).strip();
        }

        /*
         * Builds the port from validated halves: the container port
         * must be a real port, the host port falls back to 0.
         */
        private static AppPort? buildValidatedPort (string hostPart, string contPart, string proto) {
            int priv = 0;
            if (!int.try_parse(contPart, out priv)) {
                return null;
            }
            int pub = 0;
            if (hostPart != "") {
                if (!int.try_parse(hostPart, out pub)) {
                    pub = 0;
                }
            }
            if (priv <= 0 || priv > 65535) {
                return null;
            }
            if (pub < 0 || pub > 65535) {
                pub = 0;
            }
            return new AppPort(pub, priv, proto);
        }

        /*
         * Long-syntax port ({target, published, protocol}) with env
         * expansion. Null when the target is unusable.
         */
        public static AppPort? buildLongPort (GLib.HashTable<string, string> fields,
            GLib.HashTable<string, string> env) {
            if (!fields.contains("target")) {
                return null;
            }
            string targetText = ComposePorts.expandPortField(fields, "target", env, "");
            string publishedText = ComposePorts.expandPortField(fields, "published", env, "");
            string proto = ComposePorts.expandPortField(fields, "protocol", env, "tcp").down();
            if (proto == "") {
                proto = "tcp";
            }
            return ComposePorts.buildValidatedPort(publishedText.strip(), targetText.strip(), proto);
        }

        /*
         * Expands one long-syntax port field: comment stripped,
         * variables substituted, quotes removed, or the fallback
         * when the field is missing.
         */
        private static string expandPortField (GLib.HashTable<string, string> fields, string key,
            GLib.HashTable<string, string> env, string fallback) {
            string raw = fields.contains(key) ? fields.lookup(key) : fallback;
            return ComposeScalar.unquoteComposeScalar(
                ComposeScalar.substituteComposeEnv(
                    ComposeScalar.stripComposeComment(raw).strip(), env).strip());
        }
    }
}
