using GLib;
using Json;

namespace Logic {
    /*
     * ComposeService — talks with the container engine (Podman or Docker)
     * over its Docker-compatible socket. No business orchestration here.
     */

    public class ComposeService {
        public const string OP_UP = "up";
        public const string OP_DOWN = "down";
        /*
         * Synthetic op: not a real compose subcommand. runComposeCommand
         * maps it to down --remove-orphans --volumes --rmi all.
         */
        public const string OP_WIPE = "wipe";
        /*
         * One live output line from a compose run. Invoked on the
         * worker thread that runs the compose binary; callers forward
         * to the GTK main thread before touching State.
         */
        public delegate void LogLineFunc (string line);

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
            if (engine != "podman" && engine != "docker") engine = "auto";
            ComposeService.engineMutex.lock ();
            if (ComposeService.preferredEngine != engine) {
                ComposeService.preferredEngine = engine;
                ComposeService.activeEngine = ContainerEngine.NONE;
                ComposeService.activeSocket = null;
            }
            ComposeService.engineMutex.unlock ();
        }

        /*
         * The registry ComposeDeck falls back to when Podman refuses a
         * short image name without a TTY. Empty disables the fallback.
         * Only ever used for compose runs ComposeDeck itself spawns; the
         * host policy is never edited.
         */
        public static void setShortNameFallback (string registry) {
            string normalized = registry.strip ().down ();
            if (normalized != "" && !ComposeService.isRegistryHost (normalized)) return;
            ComposeService.engineMutex.lock ();
            ComposeService.shortNameFallback = normalized;
            ComposeService.engineMutex.unlock ();
        }

        private static string shortNameFallbackValue () {
            ComposeService.engineMutex.lock ();
            string registry = ComposeService.shortNameFallback;
            ComposeService.engineMutex.unlock ();
            return registry;
        }

        /*
         * Whether a string is usable as a registry host: dot-separated
         * labels with an optional :port, no scheme, path, or whitespace.
         */
        public static bool isRegistryHost (string value) {
            string text = value.strip ().down ();
            if (text == "" || text.length > 253) return false;
            string host = text;
            int colon = text.last_index_of (":");
            if (colon >= 0) {
                string port = text.substring (colon + 1);
                if (port == "" || port.length > 5) return false;
                for (int i = 0; i < port.length; i++) {
                    if (port[i] < '0' || port[i] > '9') return false;
                }
                host = text.substring (0, colon);
                if (host == "") return false;
            }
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

        /*
         * Whether compose output shows Podman refusing a short image
         * name without a terminal to prompt on.
         */
        private static bool isShortNameFailure (string output) {
            string text = output.down ();
            return text.contains ("short-name") || text.contains ("short name");
        }

        public static string engineName () {
            return ComposeService.engineLabel (ComposeService.activeEngineType ());
        }

        public static ContainerEngine activeEngineType () {
            ComposeService.engineMutex.lock ();
            ContainerEngine engine = ComposeService.activeEngine;
            ComposeService.engineMutex.unlock ();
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
            ComposeService.engineMutex.lock ();
            string? sock = ComposeService.activeSocket;
            ComposeService.engineMutex.unlock ();
            return sock;
        }

        /*
         * Drops the cached socket after a failed request so the next call
         * re-detects the engine instead of retrying a dead endpoint.
         */
        private static void forgetSocket (string sock) {
            ComposeService.engineMutex.lock ();
            if (ComposeService.activeSocket == sock) {
                ComposeService.activeEngine = ContainerEngine.NONE;
                ComposeService.activeSocket = null;
            }
            ComposeService.engineMutex.unlock ();
        }

        /*
         * The Docker-compatible endpoints ComposeDeck knows about.
         * Podman's rootless socket lives under the runtime directory,
         * Docker's under the runtime directory for rootless and /run for
         * rootful. Docker Desktop keeps its socket in the home directory.
         */
        private static GLib.List<string> engineSockets (ContainerEngine engine) {
            var sockets = new GLib.List<string> ();
            string? runtime = Environment.get_variable("XDG_RUNTIME_DIR");

            if (engine == ContainerEngine.PODMAN) {
                if (runtime != null) sockets.append (runtime + "/podman/podman.sock");
                sockets.append ("/run/podman/podman.sock");
            } else if (engine == ContainerEngine.DOCKER) {
                if (runtime != null) sockets.append (runtime + "/docker.sock");
                sockets.append (Environment.get_home_dir () + "/.docker/desktop/docker.sock");
                sockets.append ("/run/docker.sock");
            }
            return sockets;
        }

        /*
         * A unix:// endpoint from the environment wins over the known
         * sockets. CONTAINER_HOST is the Podman spelling, DOCKER_HOST the
         * Docker one.
         */
        private static string? overrideSocket () {
            string? host = Environment.get_variable ("CONTAINER_HOST");
            if (host == null) host = Environment.get_variable ("DOCKER_HOST");
            if (host == null || !host.has_prefix ("unix://")) return null;
            string path = host.substring (7);
            if (path == "") return null;
            return path;
        }

        private static ContainerEngine engineForSocket (string sock) {
            if (sock.contains ("podman")) return ContainerEngine.PODMAN;
            return ContainerEngine.DOCKER;
        }

        /*
         * Connects to an engine socket. The connect is non-blocking with a
         * bounded wait, so a wedged engine cannot block a worker thread
         * indefinitely. The returned socket is blocking with a send/receive
         * timeout, which keeps the request itself bounded as well.
         */
        private static GLib.Socket? openSocket (string sock, uint timeoutSeconds) {
            if (!GLib.File.new_for_path(sock).query_exists()) return null;

            try {
                var socket = new GLib.Socket(GLib.SocketFamily.UNIX, GLib.SocketType.STREAM, GLib.SocketProtocol.DEFAULT);
                socket.set_blocking(false);
                try {
                    socket.connect(new GLib.UnixSocketAddress(sock), null);
                } catch (Error e) {
                    // A non-blocking connect reports that it is still in
                    // progress; wait for the result below.
                }
                if (!socket.condition_timed_wait(GLib.IOCondition.OUT, 2 * 1000 * 1000, null)) {
                    ComposeService.closeQuietly(socket);
                    return null;
                }
                bool connected = false;
                try {
                    connected = socket.check_connect_result();
                } catch (Error e) {
                    connected = false;
                }
                if (!connected) {
                    ComposeService.closeQuietly(socket);
                    return null;
                }
                socket.set_blocking(true);
                socket.set_timeout(timeoutSeconds);
                return socket;
            } catch (Error e) {
                // The socket could not be created; treat it as down.
                return null;
            }
        }

        /*
         * Reads until the server closes the connection. Returns false when
         * the read fails or times out, so callers do not mistake a partial
         * response for an empty container list.
         */
        private static bool readAll (GLib.Socket socket, GLib.ByteArray response) {
            var buf = new uint8[65536];
            try {
                ssize_t received;
                while ((received = socket.receive(buf, null)) > 0) {
                    response.append(buf[:received]);
                }
                return true;
            } catch (Error e) {
                return false;
            }
        }

        private static void closeQuietly (GLib.Socket socket) {
            try {
                socket.close();
            } catch (Error e) {
                // Ignore failures while closing a finished request.
            }
        }

        private static int httpStatus (string response) {
            if (!response.has_prefix("HTTP/")) return -1;
            int space = response.index_of(" ");
            if (space < 0) return -1;
            string rest = response.substring(space + 1);
            int end = rest.index_of(" ");
            if (end < 0) end = rest.length;
            return int.parse(rest.substring(0, end));
        }

        /*
         * A listening socket is not necessarily a working engine. Podman
         * Desktop can leave systemd's listener on an unlinked socket, and a
         * socket-activated service can accept a connection before it is
         * ready, so probe with a real GET /_ping and require a 200.
         */
        private static bool ping (string sock) {
            var socket = ComposeService.openSocket(sock, 2);
            if (socket == null) return false;

            bool ok = false;
            try {
                string request = "GET /_ping HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n";
                socket.send(request.data, null);
                var response = new GLib.ByteArray();
                if (ComposeService.readAll(socket, response)) {
                    response.append(new uint8[] { 0 });
                    ok = ComposeService.httpStatus((string) response.data) == 200;
                }
            } catch (Error e) {
                ok = false;
            }
            ComposeService.closeQuietly(socket);
            return ok;
        }

        private static GLib.DBusProxy? systemdManager () {
            try {
                return new GLib.DBusProxy.for_bus_sync(GLib.BusType.SESSION,
                    GLib.DBusProxyFlags.NONE, null,
                    "org.freedesktop.systemd1",
                    "/org/freedesktop/systemd1",
                    "org.freedesktop.systemd1.Manager", null);
            } catch (Error e) {
                return null;
            }
        }

        /*
         * Calls a unit method on the user systemd manager. Returns false
         * when the unit is absent or the bus call fails.
         */
        private static bool callUnit (string method, string unit) {
            var manager = ComposeService.systemdManager();
            if (manager == null) return false;
            try {
                manager.call_sync(method,
                    new GLib.Variant("(ss)", unit, "replace"),
                    GLib.DBusCallFlags.NONE, 2000, null);
                return true;
            } catch (Error e) {
                // The unit may not exist on this system; ignore and retry
                // on the next poll.
                return false;
            }
        }

        /*
         * Stops a unit and waits briefly for its job to finish. Recreating
         * the socket while the old API service is still shutting down would
         * race with the service removing the socket path when it exits.
         */
        private static void stopUnitAndWait (string unit) {
            var manager = ComposeService.systemdManager();
            if (manager == null) return;
            try {
                manager.call_sync("StopUnit",
                    new GLib.Variant("(ss)", unit, "replace"),
                    GLib.DBusCallFlags.NONE, 2000, null);
            } catch (Error e) {
                return;
            }

            for (int i = 0; i < 30; i++) {
                string? state = ComposeService.unitActiveState(manager, unit);
                if (state == null || state == "inactive" || state == "failed") return;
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
                if (props == null) return null;
                GLib.Variant value = props.call_sync("Get",
                    new GLib.Variant("(ss)", "org.freedesktop.systemd1.Unit", "ActiveState"),
                    GLib.DBusCallFlags.NONE, 1000, null);
                return value.get_child_value(0).get_variant().get_string();
            } catch (Error e) {
                return null;
            }
        }

        /*
         * Starts the user sockets backing the engine. Rootless Podman and
         * rootless Docker are both session units. Rootful Docker must
         * already be running; starting it needs administrative privileges.
         */
        private static void startService (string engine) {
            if (ComposeService.overrideSocket () != null) return;

            if (engine == "podman") {
                ComposeService.startEngineSocket("podman");
            } else if (engine == "docker") {
                ComposeService.startEngineSocket("docker");
            } else {
                ComposeService.startEngineSocket("podman");
                ComposeService.startEngineSocket("docker");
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
            ComposeService.stopUnitAndWait(engine + ".service");
            if (ComposeService.callUnit("RestartUnit", engine + ".socket")) return;
            ComposeService.callUnit("StartUnit", engine + ".service");
        }

        private static bool probeEngine (ContainerEngine engine) {
            foreach (var sock in ComposeService.engineSockets (engine)) {
                if (ComposeService.ping(sock)) {
                    ComposeService.engineMutex.lock ();
                    ComposeService.activeEngine = engine;
                    ComposeService.activeSocket = sock;
                    ComposeService.engineMutex.unlock ();
                    GLib.debug("container engine: %s at %s", ComposeService.engineLabel(engine), sock);
                    return true;
                }
            }
            return false;
        }

        private static bool detectEngine (string engine) {
            string? override = ComposeService.overrideSocket ();
            if (override != null) {
                if (!ComposeService.ping(override)) return false;
                ContainerEngine detected = ComposeService.engineForSocket (override);
                ComposeService.engineMutex.lock ();
                ComposeService.activeEngine = detected;
                ComposeService.activeSocket = override;
                ComposeService.engineMutex.unlock ();
                GLib.debug("container engine: %s at %s (override)", ComposeService.engineLabel(detected), override);
                return true;
            }

            if (engine == "podman") {
                return ComposeService.probeEngine (ContainerEngine.PODMAN);
            }
            if (engine == "docker") {
                return ComposeService.probeEngine (ContainerEngine.DOCKER);
            }

            // Auto-detect prefers Podman so existing Podman setups keep
            // working when Docker is installed alongside it.
            if (ComposeService.probeEngine (ContainerEngine.PODMAN)) return true;
            return ComposeService.probeEngine (ContainerEngine.DOCKER);
        }

        /*
         * Makes sure a container engine is reachable. On a cold boot
         * nothing may be listening, so this starts the matching systemd
         * user socket when needed. Failed activation attempts are throttled
         * to once per 30s so a broken engine can't turn every poll into a
         * unit-start storm.
         */
        public static bool ensureService () {
            ComposeService.detectionMutex.lock ();

            ComposeService.engineMutex.lock ();
            string engine = ComposeService.preferredEngine;
            ComposeService.engineMutex.unlock ();

            if (ComposeService.detectEngine (engine)) {
                ComposeService.detectionMutex.unlock ();
                return true;
            }

            // A socket that answered before may have been removed or
            // replaced since, so never keep using the cached one.
            ComposeService.engineMutex.lock ();
            ComposeService.activeEngine = ContainerEngine.NONE;
            ComposeService.activeSocket = null;
            ComposeService.engineMutex.unlock ();

            int64 now = GLib.get_monotonic_time();
            if (now - ComposeService.lastActivation > 30 * 1000 * 1000) {
                ComposeService.lastActivation = now;
                GLib.debug("container engine not reachable, restarting its socket");
                ComposeService.startService(engine);
                // Do not wait here. The next refresh, or the Retry button,
                // will pick the engine up without blocking the UI.
            }
            ComposeService.detectionMutex.unlock ();
            return false;
        }

        /*
         * Lists every container on the engine, with the compose origin
         * labels each one carries. Callers group the records by app
         * themselves, so one query serves the whole refresh. ok is
         * false when the engine could not be queried, so callers can
         * keep their last known state instead of reporting every
         * container as stopped.
         */
        public static GLib.List<AppService> listContainers (string? sock, out bool ok) {
            ok = false;
            var result = new GLib.List<AppService>();
            if (sock == null) return result;

            var socket = ComposeService.openSocket(sock, 5);
            if (socket == null) {
                ComposeService.forgetSocket(sock);
                return result;
            }

            bool received = false;
            var response = new GLib.ByteArray();
            try {
                string request = "GET /containers/json?all=true HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n";
                socket.send(request.data, null);
                received = ComposeService.readAll(socket, response);
            } catch (Error e) {
                received = false;
            }
            ComposeService.closeQuietly(socket);

            if (!received) {
                ComposeService.forgetSocket(sock);
                return result;
            }

            response.append(new uint8[] { 0 });
            string resp = (string) response.data;
            if (ComposeService.httpStatus(resp) != 200) return result;
            int bodyStart = resp.index_of("\r\n\r\n");
            if (bodyStart < 0) return result;
            string body = resp.substring(bodyStart + 4);

            try {
                var parser = new Json.Parser();
                parser.load_from_data(body, -1);
                var root = parser.get_root();
                if (root == null) return result;
                var array = root.get_array();
                if (array == null) return result;

                for (int i = 0; i < array.get_length(); i++) {
                    var obj = array.get_object_element(i);
                    if (obj == null) continue;
                    string state = obj.get_string_member("State");
                    bool running = (state == "running");

                    string svcName = "";
                    string containerName = "";
                    string projectLabel = "";
                    string configFiles = "";
                    string workingDir = "";
                    if (obj.has_member("Labels")) {
                        var labels = obj.get_object_member("Labels");
                        if (labels != null) {
                            if (labels.has_member("com.docker.compose.service")) {
                                svcName = labels.get_string_member("com.docker.compose.service");
                            }
                            if (labels.has_member("com.docker.compose.project")) {
                                projectLabel = labels.get_string_member("com.docker.compose.project");
                            }
                            if (labels.has_member("com.docker.compose.project.config_files")) {
                                configFiles = labels.get_string_member("com.docker.compose.project.config_files");
                            }
                            if (labels.has_member("com.docker.compose.project.working_dir")) {
                                workingDir = labels.get_string_member("com.docker.compose.project.working_dir");
                            }
                        }
                    }
                    if (obj.has_member("Names")) {
                        var names = obj.get_array_member("Names");
                        if (names != null && names.get_length() > 0) {
                            string? nm = names.get_string_element(0);
                            if (nm != null) {
                                string bare = nm;
                                while (bare.has_prefix("/")) bare = bare.substring(1);
                                containerName = bare;
                                if (svcName == "" && bare.index_of("/") < 0 && bare != "") {
                                    svcName = bare;
                                }
                            }
                        }
                    }

                    string image = obj.has_member("Image") ? obj.get_string_member("Image") : "";
                    string status = obj.has_member("Status") ? obj.get_string_member("Status") : "";

                    var ports = new GLib.List<AppPort>();
                    if (obj.has_member("Ports")) {
                        var portArray = obj.get_array_member("Ports");
                        if (portArray != null) {
                            for (int p = 0; p < portArray.get_length(); p++) {
                                var portObj = portArray.get_object_element(p);
                                if (portObj == null) continue;
                                int privatePort = 0;
                                int publicPort = 0;
                                string type = "tcp";
                                if (portObj.has_member("PrivatePort")) privatePort = (int) portObj.get_int_member("PrivatePort");
                                if (portObj.has_member("PublicPort")) publicPort = (int) portObj.get_int_member("PublicPort");
                                if (portObj.has_member("Type")) type = portObj.get_string_member("Type");
                                ports.append(new AppPort(publicPort, privatePort, type));
                            }
                        }
                    }

                    var service = new AppService(svcName, running);
                    service.containerName = containerName;
                    service.projectLabel = projectLabel;
                    service.configFiles = configFiles;
                    service.workingDir = workingDir;
                    service.image = image;
                    service.statusText = status;

                    if (containerName != "") {
                        string? inspect = ComposeService.containerInspect(containerName);
                        if (inspect != null) {
                            try {
                                var hParser = new Json.Parser();
                                hParser.load_from_data(inspect, -1);
                                var hRoot = hParser.get_root();
                                var hObj = hRoot != null ? hRoot.get_object() : null;
                                if (hObj != null) {
                                    var hState = hObj.get_object_member("State");
                                    if (hState != null && hState.has_member("Health")) {
                                        var hHealth = hState.get_object_member("Health");
                                        if (hHealth != null && hHealth.has_member("Status")) {
                                            service.healthStatus = hHealth.get_string_member("Status");
                                        }
                                    }
                                }
                            } catch (Error e) {
                                // Ignore malformed inspect response.
                            }
                        }
                    }

                    foreach (var port in ports) {
                        service.ports.append(port);
                    }
                    result.append(service);
                }
                ok = true;
                return result;
            } catch (Error e) {
                return result;
            }
        }

        /*
         * Sends a container lifecycle request to the engine socket and
         * reports success based on the HTTP status code. On failure,
         * detail carries the engine's own reason (its {"message": ...}
         * body, single-lined and capped) so toasts can name the cause
         * instead of leaving a bare "Failed to ...".
         */
        private static bool containerRequest (string method, string resource, out string? detail) {
            detail = null;
            string? sock = ComposeService.activeSocketPath();
            if (sock == null) {
                if (!ComposeService.ensureService()) return false;
                sock = ComposeService.activeSocketPath();
            }
            if (sock == null) return false;

            var socket = ComposeService.openSocket(sock, 10);
            if (socket == null) {
                ComposeService.forgetSocket(sock);
                return false;
            }

            int status = -1;
            string? body = null;
            try {
                string request = method + " /containers/" + resource + " HTTP/1.0\r\nHost: localhost\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
                socket.send(request.data, null);
                var response = new GLib.ByteArray();
                if (ComposeService.readAll(socket, response)) {
                    response.append(new uint8[] { 0 });
                    string resp = (string) response.data;
                    status = ComposeService.httpStatus(resp);
                    int bodyStart = resp.index_of("\r\n\r\n");
                    if (bodyStart >= 0) body = resp.substring(bodyStart + 4).strip ();
                }
            } catch (Error e) {
                status = -1;
            }
            ComposeService.closeQuietly(socket);

            if (status < 0) {
                ComposeService.forgetSocket(sock);
                return false;
            }
            if (status < 200 || status >= 300) {
                detail = ComposeService.apiErrorDetail (body);
                return false;
            }
            return true;
        }

        /*
         * The engine's failure reason from a Docker-compatible error
         * body ({"message": "..."}), single-lined and capped for toasts.
         * Falls back to the raw body when it is not JSON.
         */
        private static string? apiErrorDetail (string? body) {
            if (body == null) return null;
            string text = body.strip ();
            if (text == "") return null;
            try {
                var parser = new Json.Parser ();
                parser.load_from_data (text, -1);
                var root = parser.get_root ();
                var obj = root != null ? root.get_object () : null;
                if (obj != null && obj.has_member ("message")) {
                    text = obj.get_string_member ("message").strip ();
                }
            } catch (Error e) {
                // Not JSON; report the raw body.
            }
            if (text == "") return null;
            text = text.replace ("\n", " ").replace ("\r", " ").strip ();
            while (text.contains ("  ")) text = text.replace ("  ", " ");
            if (text.length > 300) text = text.substring (0, 300) + "…";
            return text;
        }

        private static bool containerAction (string name, string action, out string? detail) {
            detail = null;
            return ComposeService.containerRequest ("POST", name + "/" + action, out detail);
        }

        /*
         * GET /containers/{name}/json and return the response body, or null
         * on any failure.
         */
        private static string? containerInspect (string name) {
            string? sock = ComposeService.activeSocketPath();
            if (sock == null) return null;

            var socket = ComposeService.openSocket(sock, 5);
            if (socket == null) {
                ComposeService.forgetSocket(sock);
                return null;
            }

            string? body = null;
            try {
                string request = "GET /containers/" + name + "/json HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n";
                socket.send(request.data, null);
                var response = new GLib.ByteArray();
                if (ComposeService.readAll(socket, response)) {
                    response.append(new uint8[] { 0 });
                    string resp = (string) response.data;
                    int bodyStart = resp.index_of("\r\n\r\n");
                    if (bodyStart >= 0 && ComposeService.httpStatus(resp) == 200) {
                        body = resp.substring(bodyStart + 4);
                    }
                }
            } catch (Error e) {
                body = null;
            }
            ComposeService.closeQuietly(socket);
            return body;
        }

        /*
         * GET /containers/{name}/logs and return the log text. Without a
         * TTY the Docker-compatible API returns a multiplexed stream with
         * 8-byte headers per frame; containers with a TTY return a raw
         * stream. Both shapes are handled here.
         */
        public static string? containerLogs (string name, int tail = 200) {
            string? sock = ComposeService.activeSocketPath();
            if (sock == null) {
                if (!ComposeService.ensureService()) return null;
                sock = ComposeService.activeSocketPath();
            }
            if (sock == null) return null;

            var socket = ComposeService.openSocket(sock, 10);
            if (socket == null) {
                ComposeService.forgetSocket(sock);
                return null;
            }

            try {
                string tailParam = tail > 0 ? tail.to_string () : "all";
                string request = "GET /containers/" + name + "/logs?stdout=1&stderr=1&tail=" + tailParam + " HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n";
                socket.send(request.data, null);

                var response = new GLib.ByteArray();
                if (!ComposeService.readAll(socket, response)) {
                    ComposeService.forgetSocket(sock);
                    return null;
                }

                // Find body start in raw bytes (HTTP headers end at \r\n\r\n).
                // We must work with raw bytes because the multiplexed log stream
                // contains null bytes that would truncate a string.
                uint8[] raw = response.data;
                int bodyStart = -1;
                for (int i = 0; i + 3 < raw.length; i++) {
                    if (raw[i] == 0x0D && raw[i+1] == 0x0A && raw[i+2] == 0x0D && raw[i+3] == 0x0A) {
                        bodyStart = i + 4;
                        break;
                    }
                }
                if (bodyStart < 0) return null;

                // A frame header is a stream type (0-2) followed by three
                // zero bytes. Containers with a TTY send raw text instead.
                bool multiplexed = bodyStart + 8 <= raw.length
                    && raw[bodyStart] <= 2
                    && raw[bodyStart + 1] == 0
                    && raw[bodyStart + 2] == 0
                    && raw[bodyStart + 3] == 0;

                if (multiplexed) {
                    // Parse the multiplexed Docker log stream: each frame
                    // has an 8-byte header (stream type, 3 reserved,
                    // 4-byte big-endian size) followed by the payload.
                    var result = new StringBuilder();
                    int pos = bodyStart;
                    while (pos + 8 <= raw.length) {
                        uint32 size = ((uint32) raw[pos + 4] << 24)
                                    | ((uint32) raw[pos + 5] << 16)
                                    | ((uint32) raw[pos + 6] << 8)
                                    | ((uint32) raw[pos + 7]);
                        pos += 8;
                        if (pos + (int) size > raw.length) size = (uint32) (raw.length - pos);
                        for (uint32 i = 0; i < size; i++) {
                            result.append_c((char) raw[pos + (int) i]);
                        }
                        pos += (int) size;
                        if (size == 0) break;
                    }
                    if (result.len > 0) return result.str;
                }

                // Raw stream: return the body as-is.
                var fallback = new StringBuilder();
                for (int i = bodyStart; i < raw.length; i++) {
                    fallback.append_c((char) raw[i]);
                }
                if (fallback.len > 0) return fallback.str;
                return null;
            } catch (Error e) {
                ComposeService.forgetSocket(sock);
                return null;
            } finally {
                ComposeService.closeQuietly(socket);
            }
        }

        /*
         * Runs the compose binary matching the detected engine on the
         * host via flatpak-spawn. Used when the compose file declares
         * services that have no containers yet. Runs from the app
         * directory so relative volumes (./data) and the .env file
         * resolve against the project, not ComposeDeck's cwd; --directory
         * sets the host-side cwd while set_cwd sets the sandbox side.
         * Output (stdout and stderr merged) is captured so callers can
         * report the engine's own reason on failure instead of a bare
         * exit status; without it a failed pull looks identical to a
         * missing binary and the user must dig through the Flatpak log.
         * Each output line is also forwarded to onLine as it arrives,
         * so the UI can stream live progress instead of showing only
         * a spinner until the run finishes.
         */
        private static int runCompose (string path, string[] argv, out string output, string? stdinText, LogLineFunc? onLine) {
            output = "";
            var full = new StringBuilder ();
            try {
                GLib.SubprocessFlags flags =
                    GLib.SubprocessFlags.STDOUT_PIPE | GLib.SubprocessFlags.STDERR_MERGE;
                if (stdinText != null) flags |= GLib.SubprocessFlags.STDIN_PIPE;
                var launcher = new GLib.SubprocessLauncher (flags);
                launcher.set_cwd (path);
                var process = launcher.spawnv (argv);
                if (stdinText != null) {
                    try {
                        var stdinPipe = process.get_stdin_pipe ();
                        if (stdinPipe != null) {
                            uint8[] bytes = stdinText.data[0:stdinText.length];
                            stdinPipe.write_all (bytes, null);
                            stdinPipe.close (null);
                        }
                    } catch (Error e) {
                        // The override is best-effort; the run below
                        // reports the real failure.
                    }
                }
                try {
                    var stdoutPipe = process.get_stdout_pipe ();
                    if (stdoutPipe != null) {
                        var dis = new GLib.DataInputStream (stdoutPipe);
                        string? rawLine = null;
                        while ((rawLine = dis.read_line_utf8 (null)) != null) {
                            full.append (rawLine + "\n");
                            string stripped = rawLine.strip ();
                            if (stripped != "" && onLine != null) {
                                onLine (stripped);
                            }
                        }
                    }
                } catch (Error e) {
                    // A read failure surfaces as a failed run below.
                }
                process.wait (null);
                output = full.str.strip ();
                return process.get_exit_status ();
            } catch (Error e) {
                string message = e.message.strip ();
                output = message;
                if (onLine != null && message != "") {
                    onLine (message);
                }
                return -1;
            }
        }

        /*
         * The actionable tail of compose output for an error toast: the
         * last few distinct lines, capped so the toast stays readable.
         * Podman repeats one line per image it fails to pull, so
         * consecutive duplicates are collapsed.
         */
        private static string composeDetail (string output) {
            var kept = new List<string> ();
            string previous = "";
            foreach (var raw in output.split ("\n")) {
                string line = raw.strip ();
                if (line == "" || line == previous) continue;
                previous = line;
                kept.append (line);
            }
            int total = (int) kept.length ();
            int start = int.max (0, total - 4);
            var text = new StringBuilder ();
            for (int i = start; i < total; i++) {
                if (text.len > 0) text.append (" ");
                text.append (kept.nth_data (i));
            }
            string detail = text.str.strip ();
            if (detail.length > 400) detail = detail.substring (0, 400) + "…";
            return detail;
        }

        /*
         * Writes the registry-fallback policy ComposeDeck passes to the
         * compose runs it spawns: permissive mode over the single
         * configured fallback registry, so an unqualified name resolves
         * without a terminal prompt instead of failing. Lives in
         * ComposeDeck's own settings directory, which the Flatpak shares
         * with the host, and is never installed as host policy.
         */
        private static string? ensureFallbackConf (string registry) {
            string path = Environment.get_home_dir () + "/.ComposeDeck/registries-fallback.conf";
            string content = "# Generated by ComposeDeck. Registry fallback for short image\n" +
                "# names, used only for compose runs ComposeDeck spawns when the\n" +
                "# host policy refuses an unqualified name without a TTY.\n" +
                "unqualified-search-registries = [\"%s\"]\n".printf (registry) +
                "short-name-mode = \"permissive\"\n";
            try {
                var dir = File.new_for_path (Environment.get_home_dir () + "/.ComposeDeck");
                if (!dir.query_exists ()) dir.make_directory (null);
                FileUtils.set_contents (path, content);
                return path;
            } catch (Error e) {
                return null;
            }
        }

        /*
         * Copies a flatpak-spawn argv and inserts one --env override right
         * after --host, so only that run sees it.
         */
        private static string[] withEnv (string[] argv, string envArg) {
            var scoped = new string[argv.length + 1];
            scoped[0] = argv[0];
            scoped[1] = argv[1];
            scoped[2] = envArg;
            for (int i = 2; i < argv.length; i++) {
                scoped[i + 1] = argv[i];
            }
            return scoped;
        }

        /*
         * Writes the user-namespace policy ComposeDeck passes to the
         * Podman compose runs it spawns: container UIDs map to the
         * invoking user, so files created in bind-mounted project
         * directories stay owned by that user instead of a subuid.
         * Lives in ComposeDeck's own settings directory, which the
         * Flatpak shares with the host, and is never installed as host
         * policy. Docker runs never see it.
         */
        private static string? ensureContainersConf () {
            string path = Environment.get_home_dir () + "/.ComposeDeck/containers.conf";
            string content = "# Generated by ComposeDeck. Scoped user namespace for compose\n" +
                "# runs ComposeDeck spawns: container UIDs map to the invoking\n" +
                "# user, so bind-mounted project files stay owned by that user.\n" +
                "[containers]\n" +
                "userns = \"keep-id\"\n";
            try {
                var dir = File.new_for_path (Environment.get_home_dir () + "/.ComposeDeck");
                if (!dir.query_exists ()) dir.make_directory (null);
                FileUtils.set_contents (path, content);
                return path;
            } catch (Error e) {
                return null;
            }
        }

        /*
         * Copies a compose argv and appends an extra "-f <file>" right
         * after the main "-f <compose file>" pair, so the override merges
         * over the base file. "<file>" may be "-" to read the override
         * document from stdin instead of the filesystem.
         */
        private static string[] withExtraFile (string[] argv, string extra) {
            int at = -1;
            for (int i = 0; i + 1 < argv.length; i++) {
                if (argv[i] == "-f") {
                    at = i + 2;
                    break;
                }
            }
            if (at < 0) return argv;
            var extended = new string[argv.length + 2];
            for (int i = 0; i < at; i++) {
                extended[i] = argv[i];
            }
            extended[at] = "-f";
            extended[at + 1] = extra;
            for (int i = at; i < argv.length; i++) {
                extended[i + 2] = argv[i];
            }
            return extended;
        }

        /*
         * Returns the compose file for a project directory, in the same
         * order compose itself looks for one.
         */
        private static string? composeFileFor (string path) {
            string[] composeNames = {
                "compose.yaml", "compose.yml",
                "docker-compose.yaml", "docker-compose.yml"
            };
            foreach (var composeName in composeNames) {
                string candidate = path + "/" + composeName;
                if (GLib.File.new_for_path(candidate).query_exists ()) {
                    return candidate;
                }
            }
            return null;
        }

        /*
         * A readable form of the compose invocation for the progress
         * log, without the flatpak-spawn wrapper noise.
         */
        private static string displayComposeCommand (string cli, string subcommand, bool forceRecreate, bool build) {
            if (subcommand == ComposeService.OP_WIPE) {
                return "%s compose down --remove-orphans --volumes --rmi all".printf (cli);
            }
            if (subcommand == ComposeService.OP_DOWN) {
                return "%s compose down --remove-orphans".printf (cli);
            }
            if (build) {
                return "%s compose up -d --force-recreate --build".printf (cli);
            }
            if (forceRecreate) {
                return "%s compose up -d --force-recreate".printf (cli);
            }
            return "%s compose up -d".printf (cli);
        }

        private static bool runComposeCommand (string path, string subcommand, bool forceRecreate, bool build, out string? detail, LogLineFunc? onLine = null) {
            detail = null;
            string? filePath = ComposeService.composeFileFor (path);
            if (filePath == null) {
                if (onLine != null) onLine ("No compose file found.");
                return false;
            }
            if (!ComposeService.ensureService ()) {
                if (onLine != null) onLine ("No container engine reachable.");
                return false;
            }

            ContainerEngine engine = ComposeService.activeEngineType ();
            string cli;
            string fallbackCli;
            if (engine == ContainerEngine.PODMAN) {
                cli = "podman";
                fallbackCli = "podman-compose";
            } else if (engine == ContainerEngine.DOCKER) {
                cli = "docker";
                fallbackCli = "docker-compose";
            } else {
                return false;
            }

            string[] primary;
            string[] fallback;
            string directoryArg = "--directory=" + path;
            if (subcommand == ComposeService.OP_WIPE) {
                primary = {
                    "flatpak-spawn", "--host", directoryArg, cli, "compose",
                    "-f", filePath, "down", "--remove-orphans", "--volumes", "--rmi", "all"
                };
                fallback = {
                    "flatpak-spawn", "--host", directoryArg, fallbackCli,
                    "-f", filePath, "down", "--remove-orphans", "--volumes", "--rmi", "all"
                };
            } else if (subcommand == ComposeService.OP_DOWN) {
                primary = {
                    "flatpak-spawn", "--host", directoryArg, cli, "compose",
                    "-f", filePath, "down", "--remove-orphans"
                };
                fallback = {
                    "flatpak-spawn", "--host", directoryArg, fallbackCli,
                    "-f", filePath, "down", "--remove-orphans"
                };
            } else if (build) {
                primary = {
                    "flatpak-spawn", "--host", directoryArg, cli, "compose",
                    "-f", filePath, "up", "-d", "--force-recreate", "--build"
                };
                fallback = {
                    "flatpak-spawn", "--host", directoryArg, fallbackCli,
                    "-f", filePath, "up", "-d", "--force-recreate", "--build"
                };
            } else if (forceRecreate) {
                primary = {
                    "flatpak-spawn", "--host", directoryArg, cli, "compose",
                    "-f", filePath, "up", "-d", "--force-recreate"
                };
                fallback = {
                    "flatpak-spawn", "--host", directoryArg, fallbackCli,
                    "-f", filePath, "up", "-d", "--force-recreate"
                };
            } else {
                primary = {
                    "flatpak-spawn", "--host", directoryArg, cli, "compose",
                    "-f", filePath, "up", "-d"
                };
                fallback = {
                    "flatpak-spawn", "--host", directoryArg, fallbackCli,
                    "-f", filePath, "up", "-d"
                };
            }

            string primaryOutput;
            int primaryStatus;
            string fallbackOutput;
            int fallbackStatus;
            // Podman-only override document on stdin (-f -) so the shared
            // compose file stays free of engine-specific keys. Docker never
            // sees it: no override is generated or passed for Docker runs.
            // The containers.conf default still applies underneath as a
            // safety net for runners that ignore the key.
            string? overrideStdin = null;
            string[] scopedPrimary = primary;
            string[] scopedFallback = fallback;
            if (ComposeService.activeEngineType () == ContainerEngine.PODMAN) {
                overrideStdin = ComposeDeck.composeOverrideStdin (path);
                if (overrideStdin != null) {
                    scopedPrimary = ComposeService.withExtraFile (scopedPrimary, "-");
                    scopedFallback = ComposeService.withExtraFile (scopedFallback, "-");
                    // The wrapper's provider notice would otherwise land in
                    // captured output on every run; silence it at the source.
                    scopedPrimary = ComposeService.withEnv (scopedPrimary, "--env=PODMAN_COMPOSE_WARNING_LOGS=false");
                    scopedFallback = ComposeService.withEnv (scopedFallback, "--env=PODMAN_COMPOSE_WARNING_LOGS=false");
                }
                string? usernsConf = ComposeService.ensureContainersConf ();
                if (usernsConf != null) {
                    string userNsEnv = "--env=CONTAINERS_CONF=" + usernsConf;
                    scopedPrimary = ComposeService.withEnv (scopedPrimary, userNsEnv);
                    scopedFallback = ComposeService.withEnv (scopedFallback, userNsEnv);
                }
            }
            if (onLine != null) {
                onLine ("$ %s".printf (ComposeService.displayComposeCommand (cli, subcommand, forceRecreate, build)));
            }
            primaryStatus = ComposeService.runCompose (path, scopedPrimary, out primaryOutput, overrideStdin, onLine);
            if (primaryStatus == 0) return true;

            if (onLine != null) {
                onLine ("Primary (%s) failed, trying %s…".printf (cli, fallbackCli));
            }
            fallbackStatus = ComposeService.runCompose (path, scopedFallback, out fallbackOutput, overrideStdin, onLine);
            if (fallbackStatus == 0) return true;

            var details = new List<string> ();
            if (primaryOutput != "") details.append (ComposeService.composeDetail (primaryOutput));
            if (fallbackOutput != "" && fallbackOutput != primaryOutput) {
                details.append (ComposeService.composeDetail (fallbackOutput));
            }

            // Both implementations failed on a short image name under
            // Podman: retry with the configured fallback registry before
            // giving up. Hosts whose policy already resolves the name
            // never reach this; Docker never does.
            string retryPrimaryOutput = "";
            string retryFallbackOutput = "";
            if (ComposeService.activeEngineType () == ContainerEngine.PODMAN &&
                (ComposeService.isShortNameFailure (primaryOutput) ||
                 ComposeService.isShortNameFailure (fallbackOutput))) {
                string registry = ComposeService.shortNameFallbackValue ();
                string? conf = registry != "" ? ComposeService.ensureFallbackConf (registry) : null;
                if (conf != null) {
                    if (onLine != null) {
                        onLine ("Retrying with registry fallback (%s)…".printf (registry));
                    }
                    string retryEnv = "--env=CONTAINERS_REGISTRIES_CONF=" + conf;
                    if (ComposeService.runCompose (path, ComposeService.withEnv (scopedPrimary, retryEnv), out retryPrimaryOutput, overrideStdin, onLine) == 0) {
                        return true;
                    }
                    if (ComposeService.runCompose (path, ComposeService.withEnv (scopedFallback, retryEnv), out retryFallbackOutput, overrideStdin, onLine) == 0) {
                        return true;
                    }
                    if (retryPrimaryOutput != "" && retryPrimaryOutput != primaryOutput &&
                        retryPrimaryOutput != fallbackOutput) {
                        details.append (ComposeService.composeDetail (retryPrimaryOutput));
                    }
                    if (retryFallbackOutput != "" && retryFallbackOutput != primaryOutput &&
                        retryFallbackOutput != fallbackOutput && retryFallbackOutput != retryPrimaryOutput) {
                        details.append (ComposeService.composeDetail (retryFallbackOutput));
                    }
                }
            }

            // The implementations fail differently: the primary names the
            // cause (e.g. short-name resolution) while the fallback's tail
            // reflects the final state. Keep every distinct tail so the
            // toast does not hide the cause. The full outputs also go to
            // the log, since captured output no longer reaches it.
            var seen = new HashTable<string, bool> (str_hash, str_equal);
            foreach (var full in new string[] { primaryOutput, fallbackOutput, retryPrimaryOutput, retryFallbackOutput }) {
                string text = full.strip ();
                if (text == "" || seen.contains (text)) continue;
                seen.insert (text, true);
                if (text.length > 2000) text = text.substring (0, 2000) + "…";
                warning ("compose %s failed for %s: %s", subcommand, path, text);
            }
            string report = "";
            foreach (var part in details) {
                if (part == "") continue;
                report = report != "" ? report + " / " + part : part;
                if (report.length > 450) break;
            }
            if (report.length > 450) report = report.substring (0, 450) + "…";
            if (report != "") detail = report;
            return false;
        }

        /*
         * Whether something on this host answers TCP on the loopback
         * interface for the given port. Compose apps publish there or
         * on all interfaces, both of which answer loopback connects.
         */
        public static bool tcpPortOpen (uint port) {
            if (port == 0 || port > 65535) return false;
            try {
                var target = new GLib.InetSocketAddress (
                    new GLib.InetAddress.loopback (GLib.SocketFamily.IPV4), (uint16) port);
                var socket = new GLib.Socket (
                    GLib.SocketFamily.IPV4, GLib.SocketType.STREAM, GLib.SocketProtocol.TCP);
                socket.set_timeout (2);
                bool connected = socket.connect (target, null);
                try {
                    socket.close ();
                } catch (Error e) {
                    // Already closed.
                }
                return connected;
            } catch (Error e) {
                // Refused or unreachable: treat as free.
                return false;
            }
        }

        public static bool composeUp (string path, out string? detail, LogLineFunc? onLine = null) {
            detail = null;
            return ComposeService.runComposeCommand (path, ComposeService.OP_UP, false, false, out detail, onLine);
        }

        /*
         * Recreates every container from the compose file. A plain
         * compose up only replaces services whose configuration changed;
         * the force flag rebuilds them all so edits reliably take effect.
         */
        public static bool composeRecreate (string path, out string? detail, LogLineFunc? onLine = null) {
            detail = null;
            return ComposeService.runComposeCommand (path, ComposeService.OP_UP, true, false, out detail, onLine);
        }

        /*
         * Also rebuilds images declared with build: sections, so
         * Dockerfile and build context changes reach the containers.
         */
        public static bool composeRebuild (string path, out string? detail, LogLineFunc? onLine = null) {
            detail = null;
            return ComposeService.runComposeCommand (path, ComposeService.OP_UP, true, true, out detail, onLine);
        }

        /*
         * Removes the project's containers and networks, along with
         * services dropped from the file. Volumes are kept.
         */
        public static bool composeDown (string path, out string? detail, LogLineFunc? onLine = null) {
            detail = null;
            return ComposeService.runComposeCommand (path, ComposeService.OP_DOWN, false, false, out detail, onLine);
        }

        /*
         * Full wipe: removes containers, networks, orphans, named
         * volumes and images, leaving nothing of the app in the
         * engine. Bind-mounted files, .env and compose files are
         * never touched. Start recreates everything from scratch.
         */
        public static bool composeWipe (string path, out string? detail, LogLineFunc? onLine = null) {
            detail = null;
            return ComposeService.runComposeCommand (path, ComposeService.OP_WIPE, false, false, out detail, onLine);
        }

        /*
         * Removes the project's containers and networks, along with
         * services dropped from the file, then starts it again.
         */
        public static bool composeTeardown (string path, out string? detail, LogLineFunc? onLine = null) {
            detail = null;
            if (!ComposeService.runComposeCommand (path, ComposeService.OP_DOWN, false, false, out detail, onLine)) {
                return false;
            }
            if (onLine != null) {
                onLine ("Teardown complete, starting again…");
            }
            return ComposeService.composeUp (path, out detail, onLine);
        }

        public static bool startContainer (string name, out string? detail) {
            detail = null;
            return ComposeService.containerAction (name, "start", out detail);
        }

        public static bool stopContainer (string name, out string? detail) {
            detail = null;
            return ComposeService.containerAction (name, "stop?t=10", out detail);
        }

        public static bool restartContainer (string name, out string? detail) {
            detail = null;
            return ComposeService.containerAction (name, "restart?t=10", out detail);
        }

        /*
         * DELETE /containers/{name}?force=true removes the container even
         * when it is still running.
         */
        public static bool removeContainer (string name, out string? detail) {
            detail = null;
            return ComposeService.containerRequest ("DELETE", name + "?force=true", out detail);
        }
    }
}
