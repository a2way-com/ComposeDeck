
namespace Logic {
    /*
     * Engine — self-contained container engine integration: bounded
     * Unix-socket HTTP, Podman/Docker detection and activation, and the
     * Docker-compatible container endpoints ComposeDeck uses. No business
     * orchestration and no views.
     */
    public class Engine {
        public const uint CONNECT_TIMEOUT = 2;
        public const uint LIST_TIMEOUT = 5;
        public const uint ACTION_TIMEOUT = 10;
        public const int ERROR_SNIPPET_MAX = 300;

        private static int64 lastActivation = 0;
        private static string preferredEngine = "auto";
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
            Engine.engineMutex.lock();
            string current = Engine.preferredEngine != null ? Engine.preferredEngine : "auto";
            if (current != engine) {
                Engine.preferredEngine = engine;
                Engine.activeEngine = ContainerEngine.NONE;
                Engine.activeSocket = null;
            }
            Engine.engineMutex.unlock();
        }

        public static ContainerEngine activeEngineType () {
            Engine.engineMutex.lock();
            ContainerEngine engine = Engine.activeEngine;
            Engine.engineMutex.unlock();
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
        internal static string? activeSocketPath () {
            Engine.engineMutex.lock();
            string? sock = Engine.activeSocket;
            Engine.engineMutex.unlock();
            return sock;
        }

        /*
         * Drops the cached socket after a failed request so the next call
         * re-detects the engine instead of retrying a dead endpoint.
         */
        internal static void forgetSocket (string sock) {
            Engine.engineMutex.lock();
            if (Engine.activeSocket == sock) {
                Engine.activeEngine = ContainerEngine.NONE;
                Engine.activeSocket = null;
            }
            Engine.engineMutex.unlock();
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
                Engine.CONNECT_TIMEOUT, out status, out body)) {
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
            var manager = Engine.systemdManager();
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
            var manager = Engine.systemdManager();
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
                string? state = Engine.unitActiveState(manager, unit);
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
            if (Engine.overrideSocket() != null) {
                return;
            }

            if (engine == "podman") {
                Engine.startEngineSocket("podman");
            } else if (engine == "docker") {
                Engine.startEngineSocket("docker");
            } else {
                Engine.startEngineSocket("podman");
                Engine.startEngineSocket("docker");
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
            Engine.stopUnitAndWait(engine + ".service");
            if (Engine.callUnit("RestartUnit", engine + ".socket")) {
                return;
            }
            Engine.callUnit("StartUnit", engine + ".service");
        }

        private static bool probeEngine (ContainerEngine engine) {
            foreach (var sock in Engine.engineSockets(engine)) {
                if (Engine.ping(sock)) {
                    Engine.engineMutex.lock();
                    Engine.activeEngine = engine;
                    Engine.activeSocket = sock;
                    Engine.engineMutex.unlock();
                    GLib.debug("container engine: %s at %s", Engine.engineLabel(engine), sock);
                    return true;
                }
            }
            return false;
        }

        private static bool detectEngine (string engine) {
            if (Engine.tryOverrideSocket()) {
                return true;
            }
            return Engine.probeNamedOrAuto(engine);
        }

        /*
         * Tries the configured socket override first: if it answers,
         * it becomes the active engine regardless of the setting.
         */
        private static bool tryOverrideSocket () {
            string? override = Engine.overrideSocket();
            if (override == null) {
                return false;
            }
            if (!Engine.ping(override)) {
                return false;
            }
            ContainerEngine detected = Engine.engineForSocket(override);
            Engine.engineMutex.lock();
            Engine.activeEngine = detected;
            Engine.activeSocket = override;
            Engine.engineMutex.unlock();
            GLib.debug("container engine: %s at %s (override)", Engine.engineLabel(detected), override);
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
                return Engine.probeEngine(ContainerEngine.PODMAN);
            }
            if (engine == "docker") {
                return Engine.probeEngine(ContainerEngine.DOCKER);
            }
            if (Engine.probeEngine(ContainerEngine.PODMAN)) {
                return true;
            }
            return Engine.probeEngine(ContainerEngine.DOCKER);
        }

        /*
         * Makes sure a container engine is reachable. On a cold boot
         * nothing may be listening, so this starts the matching systemd
         * user socket when needed. Failed activation attempts are throttled
         * to once per 30s so a broken engine can't turn every poll into a
         * unit-start storm.
         */
        public static bool ensureService () {
            Engine.detectionMutex.lock();

            Engine.engineMutex.lock();
            string engine = Engine.preferredEngine != null ? Engine.preferredEngine : "auto";
            Engine.engineMutex.unlock();

            if (Engine.detectEngine(engine)) {
                Engine.detectionMutex.unlock();
                return true;
            }

            Engine.resetEngineState();
            Engine.restartEngineSocket(engine);
            Engine.detectionMutex.unlock();
            return false;
        }

        /*
         * Forgets the cached engine and socket. A socket that answered
         * before may have been removed or replaced since, so never
         * keep using the cached one.
         */
        private static void resetEngineState () {
            Engine.engineMutex.lock();
            Engine.activeEngine = ContainerEngine.NONE;
            Engine.activeSocket = null;
            Engine.engineMutex.unlock();
        }

        /*
         * Kicks the engine's socket unit at most once every 30 seconds
         * when the engine is unreachable. Does not wait here: the next
         * refresh, or the Retry button, picks the engine up without
         * blocking the UI.
         */
        private static void restartEngineSocket (string engine) {
            int64 now = GLib.get_monotonic_time();
            if (now - Engine.lastActivation > 30 * 1000 * 1000) {
                Engine.lastActivation = now;
                GLib.debug("container engine not reachable, restarting its socket");
                Engine.startService(engine);
            }
        }

        /*
         * Lists every container on the engine, with the compose origin
         * labels each one carries. Callers group the records by app
         * themselves, so one query serves the whole refresh. ok is false
         * when the engine could not be queried, so callers can keep their
         * last known state instead of reporting every container as stopped.
         */
        public static GLib.List<AppService> listContainers (out bool ok) {
            ok = false;
            var result = new GLib.List<AppService>();
            if (!Engine.ensureService()) {
                return result;
            }
            string? sock = Engine.activeSocketPath();
            if (sock == null) {
                return result;
            }
            int httpStatus;
            string? body;
            if (!Engine.fetchContainerList(sock, out httpStatus, out body) || body == null) {
                return result;
            }
            try {
                ContainerListParser.parseContainerArray(body, ref result);
            } catch (GLib.Error e) {
                return result;
            }
            ok = true;
            return result;
        }

        /*
         * Fetches the engine's container list over the socket. Returns
         * false when the engine cannot be reached or answered badly;
         * a dead socket is forgotten so the next poll redetects.
         */
        private static bool fetchContainerList (string sock, out int httpStatus, out string? body) {
            if (!EngineTransport.fetchHttp(sock,
                "GET /containers/json?all=true HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n",
                Engine.LIST_TIMEOUT, out httpStatus, out body)) {
                Engine.forgetSocket(sock);
                return false;
            }
            if (httpStatus != 200 || body == null) {
                return false;
            }
            return true;
        }

    }
}
