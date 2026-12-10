namespace Logic {
    /*
     * PortAllocator — free host-port assignment for PORT_ variables.
     * Extracted from ComposeDeck so orchestration stays in ComposeDeck
     * and port math stays here. Helpers are pure except for reading
     * other apps' state passed in by the caller.
     */
    public class PortAllocator {
        public const string PORT_PREFIX = "PORT_";
        public const int PORT_MAX = 65535;
        public const int PORT_SCAN_RANGE = 1000;

        /*
         * A stripped decimal port number, or 0 when the value is not
         * a usable TCP port.
         */
        public static int parsePort (string value) {
            string text = value.strip();
            if (text == "" || text.length > 5) {
                return 0;
            }
            for (int i = 0; i < text.length; i++) {
                if (text[i] < '0' || text[i] > '9') {
                    return 0;
                }
            }
            int port = int.parse(text);
            return (port > 0 && port <= PortAllocator.PORT_MAX) ? port : 0;
        }

        /*
         * The first free host port at or above the desired one. The
         * convention of defaulting host ports to their container port
         * makes this try the container port first on a fresh install.
         */
        public static string findFreePort (int desired, GLib.HashTable<string, bool> taken) {
            for (int port = desired; port <= PortAllocator.PORT_MAX && port < desired + PortAllocator.PORT_SCAN_RANGE; port++) {
                string text = port.to_string();
                if (taken.contains(text)) {
                    continue;
                }
                if (PortAllocator.tcpPortOpen((uint) port)) {
                    continue;
                }
                return text;
            }
            return "";
        }

        /*
         * Whether something on this host answers TCP on the loopback
         * interface for the given port. Compose apps publish there or
         * on all interfaces, both of which answer loopback connects.
         */
        private static bool tcpPortOpen (uint port) {
            if (port == 0 || port > PortAllocator.PORT_MAX) {
                return false;
            }
            try {
                var target = new GLib.InetSocketAddress(
                    new GLib.InetAddress.loopback(GLib.SocketFamily.IPV4), (uint16) port);
                var socket = new GLib.Socket(
                    GLib.SocketFamily.IPV4, GLib.SocketType.STREAM, GLib.SocketProtocol.TCP);
                socket.set_timeout(2);
                bool connected = socket.connect(target, null);
                try {
                    socket.close();
                } catch (GLib.Error e) {
                    // Already closed.
                }
                return connected;
            } catch (GLib.Error e) {
                // Refused or unreachable: treat as free.
                return false;
            }
        }

        /*
         * Whether this app declares any host-port variables in its
         * .env file. Drives the Allocate ports button.
         */
        public static bool appHasPortVars (ComposeApp app) {
            string? error;
            var document = EnvDocument.load(EnvDocument.envPath(app.path), out error);
            foreach (var line in document.entries()) {
                if (line.key.has_prefix(PortAllocator.PORT_PREFIX)) {
                    return true;
                }
            }
            return false;
        }

        /*
         * Ports claimed elsewhere: other apps' .env values and the
         * ports their containers still claim. Stopped containers
         * count too: they can be restarted later.
         */
        public static GLib.HashTable<string, bool> collectTakenPorts (GLib.List<ComposeApp> apps, string appPath) {
            var taken = new GLib.HashTable<string, bool>(GLib.str_hash, GLib.str_equal);
            foreach (var other in apps) {
                if (other.path == appPath) {
                    continue;
                }
                string? loadError;
                var otherEnv = EnvDocument.load(EnvDocument.envPath(other.path), out loadError);
                foreach (var line in otherEnv.entries()) {
                    if (line.key.has_prefix(PortAllocator.PORT_PREFIX) && PortAllocator.parsePort(line.value) > 0) {
                        taken.insert(line.value.strip(), true);
                    }
                }
                foreach (var svc in other.services) {
                    foreach (var published in svc.ports) {
                        if (published.publicPort > 0) {
                            taken.insert(published.publicPort.to_string(), true);
                        }
                    }
                }
            }
            return taken;
        }

        /*
         * This app's own live ports are exempt: recreating the app
         * replaces these containers, so they are not conflicts. Stopped
         * containers hold nothing and must not block a move.
         */
        public static GLib.HashTable<string, bool> ownLivePorts (ComposeApp app) {
            var ownLive = new GLib.HashTable<string, bool>(GLib.str_hash, GLib.str_equal);
            foreach (var svc in app.services) {
                if (!svc.running) {
                    continue;
                }
                foreach (var published in svc.ports) {
                    if (published.publicPort > 0) {
                        ownLive.insert(published.publicPort.to_string(), true);
                    }
                }
            }
            return ownLive;
        }

        /*
         * PORT_ keys in first-seen order. ComposeDeck does not read
         * any example file; desired values come from the app's own
         * .env file.
         */
        public static GLib.List<string> portKeys (EnvDocument document) {
            var keys = new GLib.List<string>();
            var seen = new GLib.HashTable<string, bool>(GLib.str_hash, GLib.str_equal);
            foreach (var line in document.entries()) {
                if (line.key.has_prefix(PortAllocator.PORT_PREFIX) && !seen.contains(line.key)) {
                    seen.insert(line.key, true);
                    keys.append(line.key);
                }
            }
            return keys;
        }

        /*
         * Assigns free host ports in place. Returns the assignments
         * as KEY=value strings and whether anything changed; error
         * names the first key with no free port.
         */
        public static bool assignPorts (EnvDocument document, GLib.List<string> keys,
            GLib.HashTable<string, bool> taken, GLib.HashTable<string, bool> ownLive, out GLib.List<string> assigned,
            out string? error) {
            assigned = new GLib.List<string>();
            error = null;
            bool changed = false;
            foreach (var key in keys) {
                var existing = document.entryFor(key);
                if (existing == null) {
                    continue;
                }
                if (PortAllocator.parsePort(existing.value) <= 0) {
                    continue;
                }
                string? assignError;
                string? final = PortAllocator.resolvePortAssignment(key, existing.value.strip(), taken, ownLive, out assignError);
                if (final == null) {
                    error = assignError;
                    return changed;
                }
                taken.insert(final, true);
                if (PortAllocator.applyPortAssignment(existing, key, final, assigned)) {
                    changed = true;
                }
            }
            return changed;
        }

        /*
         * Resolves the binding for one PORT_ var: the desired value
         * stands unless something else claims it or listens on it,
         * in which case the scan moves up. Null with an error when
         * no free port exists.
         */
        private static string? resolvePortAssignment (string key, string desired, GLib.HashTable<string, bool> taken,
            GLib.HashTable<string, bool> ownLive, out string? error) {
            error = null;
            string final = desired;
            if (!ownLive.contains(desired) &&
                (taken.contains(desired) || PortAllocator.tcpPortOpen((uint) int.parse(desired)))) {
                final = PortAllocator.findFreePort(int.parse(desired), taken);
                if (final == "") {
                    error = "No free port found for %s.".printf(key);
                    return null;
                }
            }
            return final;
        }

        /*
         * Writes one resolved binding back to the entry and records
         * it. Returns whether anything changed.
         */
        private static bool applyPortAssignment (EnvLine line, string key, string final, GLib.List<string> assigned) {
            if (line.value.strip() == final) {
                return false;
            }
            line.value = final;
            line.dirty = true;
            assigned.append("%s=%s".printf(key, final));
            return true;
        }
    }
}
