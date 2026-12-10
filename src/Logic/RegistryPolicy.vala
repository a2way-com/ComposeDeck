
namespace Logic {
    /*
     * RegistryPolicy — the short image-name fallback registry used for
     * compose runs ComposeDeck spawns. Settings live here rather than in
     * the engine, which only talks to the container socket.
     */
    public class RegistryPolicy {
        private static string shortNameFallback = "docker.io";
        private static GLib.Mutex mutex;

        /*
         * The registry ComposeDeck falls back to when Podman refuses a
         * short image name without a TTY. Empty disables the fallback.
         * Only ever used for compose runs ComposeDeck itself spawns; the
         * host policy is never edited.
         */
        public static void setShortNameFallback (string registry) {
            string normalized = registry.strip().down();
            if (normalized != "" && !RegistryPolicy.isRegistryHost(normalized)) {
                return;
            }
            RegistryPolicy.mutex.lock();
            RegistryPolicy.shortNameFallback = normalized;
            RegistryPolicy.mutex.unlock();
        }

        public static string shortNameFallbackValue () {
            RegistryPolicy.mutex.lock();
            string registry = RegistryPolicy.shortNameFallback != null ? RegistryPolicy.shortNameFallback : "docker.io";
            RegistryPolicy.mutex.unlock();
            return registry;
        }

        /*
         * Whether a string is usable as a registry host: dot-separated
         * labels with an optional :port, no scheme, path, or whitespace.
         */
        public static bool isRegistryHost (string value) {
            string text = value.strip().down();
            if (text == "" || text.length > 253) {
                return false;
            }
            string host;
            if (!RegistryPolicy.stripRegistryPort(text, out host)) {
                return false;
            }
            return RegistryPolicy.hasValidRegistryChars(host);
        }

        /*
         * Strips an optional numeric ":port" suffix, leaving the bare
         * host. Returns false when the port part is malformed.
         */
        private static bool stripRegistryPort (string text, out string host) {
            host = text;
            int colon = text.last_index_of(":");
            if (colon < 0) {
                return true;
            }
            string port = text.substring(colon + 1);
            if (port == "" || port.length > 5) {
                return false;
            }
            for (int i = 0; i < port.length; i++) {
                if (port[i] < '0' || port[i] > '9') {
                    return false;
                }
            }
            host = text.substring(0, colon);
            if (host == "") {
                return false;
            }
            return true;
        }

        /*
         * Checks the dot/dash hostname characters, which must also
         * open and close the host.
         */
        private static bool hasValidRegistryChars (string host) {
            if (host[0] == '.' || host[0] == '-' ||
                host[host.length - 1] == '.' || host[host.length - 1] == '-') {
                return false;
            }
            for (int i = 0; i < host.length; i++) {
                char ch = host[i];
                if ((ch >= 'a' && ch <= 'z') ||
                    (ch >= '0' && ch <= '9') ||
                    ch == '.' || ch == '-') {
                    continue;
                }
                return false;
            }
            return true;
        }
    }
}
