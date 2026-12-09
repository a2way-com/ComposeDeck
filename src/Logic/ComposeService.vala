
namespace Logic {
    /*
     * ComposeService — talks with the container engine (Podman or Docker)
     * over its Docker-compatible socket. No business orchestration here.
     */

    public class ComposeService {

        private static int64 lastActivation = 0;
        private static string preferredEngine = "auto";
        private static string shortNameFallback = "docker.io";
        private static ContainerEngine activeEngine = ContainerEngine.NONE;
        private static string? activeSocket = null;
        private static GLib.Mutex engineMutex;
        private static GLib.Mutex detectionMutex;

        /*
         * Picks the engine to use: "auto" (the default), "podman", or
         * "docker". The next request re-detects the socket.
         */
        public static void setPreferredEngine (string engine) {
            if (engine != "podman" && engine != "docker") {
                engine = "auto";
            }
            engineMutex.lock();
            if (preferredEngine != engine) {
                preferredEngine = engine;
                activeEngine = ContainerEngine.NONE;
                activeSocket = null;
            }
            engineMutex.unlock();
        }

        /*
         * The registry ComposeDeck falls back to when Podman refuses a
         * short image name without a TTY. Empty disables the fallback.
         * Only ever used for compose runs ComposeDeck itself spawns; the
         * host policy is never edited.
         */
        public static void setShortNameFallback (string registry) {
            string normalized = registry.strip().down();
            if (normalized != "" && !isRegistryHost(normalized)) {
                return;
            }
            engineMutex.lock();
            shortNameFallback = normalized;
            engineMutex.unlock();
        }

        public static string shortNameFallbackValue () {
            engineMutex.lock();
            string registry = shortNameFallback;
            engineMutex.unlock();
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
            if (!stripRegistryPort(text, out host)) {
                return false;
            }
            return hasValidRegistryChars(host);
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

        public static ContainerEngine activeEngineType () {
            engineMutex.lock();
            ContainerEngine engine = activeEngine;
            engineMutex.unlock();
            return engine;
        }

        private static string engineLabel (ContainerEngine engine) {
            switch (engine) {
                case ContainerEngine.PODMAN: return "Podman";
                case ContainerEngine.DOCKER: return "Docker";
                default: return "container engine";
            }
        }

        /*
         * The socket the next request should use. The copy is taken while
         * the lock is held so another thread cannot clear it mid-request.
         */
        public static string? activeSocketPath () {
            engineMutex.lock();
            string? sock = activeSocket;
            engineMutex.unlock();
            return sock;
        }

        /*
         * Drops the cached socket after a failed request so the next call
         * re-detects the engine instead of retrying a dead endpoint.
         */
        public static void forgetSocket (string sock) {
            engineMutex.lock();
            if (activeSocket == sock) {
                activeEngine = ContainerEngine.NONE;
                activeSocket = null;
            }
            engineMutex.unlock();
        }

        /*
         * The Docker-compatible endpoints ComposeDeck knows about.
         * Podman's rootless socket lives under the runtime directory,
         * Docker's under the runtime directory for rootless and /run for
         * rootful. Docker Desktop keeps its socket in the home directory.
         */
        private static GLib.List<string> engineSockets (ContainerEngine engine) {
            var sockets = new GLib.List<string>();
            string? runtime = GLib.Environment.get_variable("XDG_RUNTIME_DIR");

            if (engine == ContainerEngine.PODMAN) {
                if (runtime != null) {
                    sockets.append(runtime + "/podman/podman.sock");
                }
                sockets.append("/run/podman/podman.sock");
            } else if (engine == ContainerEngine.DOCKER) {
                if (runtime != null) {
                    sockets.append(runtime + "/docker.sock");
                }
                sockets.append(GLib.Environment.get_home_dir() + "/.docker/desktop/docker.sock");
                sockets.append("/run/docker.sock");
            }
            return sockets;
        }

        /*
         * A unix:// endpoint from the environment wins over the known
         * sockets. CONTAINER_HOST is the Podman spelling, DOCKER_HOST the
         * Docker one.
         */
        private static string? overrideSocket () {
            string? host = GLib.Environment.get_variable("CONTAINER_HOST");
            if (host == null) {
                host = GLib.Environment.get_variable("DOCKER_HOST");
            }
            if (host == null || !host.has_prefix("unix://")) {
                return null;
            }
            string path = host.substring(7);
            if (path == "") {
                return null;
            }
            return path;
        }

        private static ContainerEngine engineForSocket (string sock) {
            if (sock.contains("podman")) {
                return ContainerEngine.PODMAN;
            }
            return ContainerEngine.DOCKER;
        }

        /*
         * A listening socket is not necessarily a working engine. Podman
         * Desktop can leave systemd's listener on an unlinked socket, and a
         * socket-activated service can accept a connection before it is
         * ready, so probe with a real GET /_ping and require a 200.
         */
        private static bool ping (string sock) {
            int status;
            string? body;
            if (!EngineTransport.fetchHttp(sock, "GET /_ping HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n",
                EngineTransport.CONNECT_TIMEOUT, out status, out body)) {
                return false;
            }
            return status == 200;
        }

        private static GLib.DBusProxy? systemdManager () {
            try {
                return new GLib.DBusProxy.for_bus_sync(GLib.BusType.SESSION,
                    GLib.DBusProxyFlags.NONE, null,
                    "org.freedesktop.systemd1",
                    "/org/freedesktop/systemd1",
                    "org.freedesktop.systemd1.Manager", null);
            } catch (GLib.Error e) {
                return null;
            }
        }

        /*
         * Calls a unit method on the user systemd manager. Returns false
         * when the unit is absent or the bus call fails.
         */
        private static bool callUnit (string method, string unit) {
            var manager = systemdManager();
            if (manager == null) {
                return false;
            }
            try {
                manager.call_sync(method,
                    new GLib.Variant("(ss)", unit, "replace"),
                    GLib.DBusCallFlags.NONE, 2000, null);
                return true;
            } catch (GLib.Error e) {
                /*
                 * The unit may not exist on this system; ignore and retry
                 * on the next poll.
                 */
                return false;
            }
        }

        /*
         * Stops a unit and waits briefly for its job to finish. Recreating
         * the socket while the old API service is still shutting down would
         * race with the service removing the socket path when it exits.
         */
        private static void stopUnitAndWait (string unit) {
            var manager = systemdManager();
            if (manager == null) {
                return;
            }
            try {
                manager.call_sync("StopUnit",
                    new GLib.Variant("(ss)", unit, "replace"),
                    GLib.DBusCallFlags.NONE, 2000, null);
            } catch (GLib.Error e) {
                return;
            }

            for (int i = 0; i < 30; i++) {
                string? state = unitActiveState(manager, unit);
                if (state == null || state == "inactive" || state == "failed") {
                    return;
                }
                GLib.Thread.usleep(100 * 1000);
            }
        }

        private static string? unitActiveState (GLib.DBusProxy manager, string unit) {
            try {
                GLib.Variant reply = manager.call_sync("GetUnit",
                    new GLib.Variant("(s)", unit),
                    GLib.DBusCallFlags.NONE, 1000, null);
                string path = reply.get_child_value(0).get_string();
                var props = new GLib.DBusProxy.for_bus_sync(GLib.BusType.SESSION,
                    GLib.DBusProxyFlags.NONE, null,
                    "org.freedesktop.systemd1",
                    path,
                    "org.freedesktop.DBus.Properties", null);
                if (props == null) {
                    return null;
                }
                GLib.Variant value = props.call_sync("Get",
                    new GLib.Variant("(ss)", "org.freedesktop.systemd1.Unit", "ActiveState"),
                    GLib.DBusCallFlags.NONE, 1000, null);
                return value.get_child_value(0).get_variant().get_string();
            } catch (GLib.Error e) {
                return null;
            }
        }

        /*
         * Starts the user sockets backing the engine. Rootless Podman and
         * rootless Docker are both session units. Rootful Docker must
         * already be running; starting it needs administrative privileges.
         */
        private static void startService (string engine) {
            if (overrideSocket() != null) {
                return;
            }

            if (engine == "podman") {
                startEngineSocket("podman");
            } else if (engine == "docker") {
                startEngineSocket("docker");
            } else {
                startEngineSocket("podman");
                startEngineSocket("docker");
            }
        }

        /*
         * Restarts the socket unit so a listener left on an unlinked socket
         * is recreated. Restart also starts the unit when it is inactive,
         * which covers a cold boot. The old service is stopped first: one
         * left running on a replaced socket still removes the socket path
         * by name when it exits, and it would otherwise keep serving a
         * listener nobody can reach. The service unit is only a fallback
         * for installs without a socket unit.
         */
        private static void startEngineSocket (string engine) {
            stopUnitAndWait(engine + ".service");
            if (callUnit("RestartUnit", engine + ".socket")) {
                return;
            }
            callUnit("StartUnit", engine + ".service");
        }

        private static bool probeEngine (ContainerEngine engine) {
            foreach (var sock in engineSockets(engine)) {
                if (ping(sock)) {
                    engineMutex.lock();
                    activeEngine = engine;
                    activeSocket = sock;
                    engineMutex.unlock();
                    GLib.debug("container engine: %s at %s", engineLabel(engine), sock);
                    return true;
                }
            }
            return false;
        }

        private static bool detectEngine (string engine) {
            if (tryOverrideSocket()) {
                return true;
            }
            return probeNamedOrAuto(engine);
        }

        /*
         * Tries the configured socket override first: if it answers,
         * it becomes the active engine regardless of the setting.
         */
        private static bool tryOverrideSocket () {
            string? override = overrideSocket();
            if (override == null) {
                return false;
            }
            if (!ping(override)) {
                return false;
            }
            ContainerEngine detected = engineForSocket(override);
            engineMutex.lock();
            activeEngine = detected;
            activeSocket = override;
            engineMutex.unlock();
            GLib.debug("container engine: %s at %s (override)", engineLabel(detected), override);
            return true;
        }

        /*
         * Probes the configured engine, or both with Podman first
         * when set to auto. Auto-detect prefers Podman so existing
         * Podman setups keep working when Docker is installed
         * alongside it.
         */
        private static bool probeNamedOrAuto (string engine) {
            if (engine == "podman") {
                return probeEngine(ContainerEngine.PODMAN);
            }
            if (engine == "docker") {
                return probeEngine(ContainerEngine.DOCKER);
            }
            if (probeEngine(ContainerEngine.PODMAN)) {
                return true;
            }
            return probeEngine(ContainerEngine.DOCKER);
        }

        /*
         * Makes sure a container engine is reachable. On a cold boot
         * nothing may be listening, so this starts the matching systemd
         * user socket when needed. Failed activation attempts are throttled
         * to once per 30s so a broken engine can't turn every poll into a
         * unit-start storm.
         */
        public static bool ensureService () {
            detectionMutex.lock();

            engineMutex.lock();
            string engine = preferredEngine;
            engineMutex.unlock();

            if (detectEngine(engine)) {
                detectionMutex.unlock();
                return true;
            }

            resetEngineState();
            restartEngineSocket(engine);
            detectionMutex.unlock();
            return false;
        }

        /*
         * Forgets the cached engine and socket. A socket that answered
         * before may have been removed or replaced since, so never
         * keep using the cached one.
         */
        private static void resetEngineState () {
            engineMutex.lock();
            activeEngine = ContainerEngine.NONE;
            activeSocket = null;
            engineMutex.unlock();
        }

        /*
         * Kicks the engine's socket unit at most once every 30 seconds
         * when the engine is unreachable. Does not wait here: the next
         * refresh, or the Retry button, picks the engine up without
         * blocking the UI.
         */
        private static void restartEngineSocket (string engine) {
            int64 now = GLib.get_monotonic_time();
            if (now - lastActivation > 30 * 1000 * 1000) {
                lastActivation = now;
                GLib.debug("container engine not reachable, restarting its socket");
                startService(engine);
            }
        }

    }
}
