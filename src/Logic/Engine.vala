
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
        public const int READ_CHUNK = 65536;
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
            engineMutex.lock();
            string current = preferredEngine != null ? preferredEngine : "auto";
            if (current != engine) {
                preferredEngine = engine;
                activeEngine = ContainerEngine.NONE;
                activeSocket = null;
            }
            engineMutex.unlock();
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
        private static string? activeSocketPath () {
            engineMutex.lock();
            string? sock = activeSocket;
            engineMutex.unlock();
            return sock;
        }

        /*
         * Drops the cached socket after a failed request so the next call
         * re-detects the engine instead of retrying a dead endpoint.
         */
        private static void forgetSocket (string sock) {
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
            if (!fetchHttp(sock, "GET /_ping HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n",
                CONNECT_TIMEOUT, out status, out body)) {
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
            string engine = preferredEngine != null ? preferredEngine : "auto";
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

        /*
         * Connects to an engine socket. The connect is non-blocking with a
         * bounded wait, so a wedged engine cannot block a worker thread
         * indefinitely. The returned socket is blocking with a send/receive
         * timeout, which keeps the request itself bounded as well.
         */
        private static GLib.Socket? openSocket (string sock, uint timeoutSeconds) {
            if (!GLib.File.new_for_path(sock).query_exists()) {
                return null;
            }
            try {
                var socket = new GLib.Socket(GLib.SocketFamily.UNIX, GLib.SocketType.STREAM,
                    GLib.SocketProtocol.DEFAULT);
                socket.set_blocking(false);
                try {
                    socket.connect(new GLib.UnixSocketAddress(sock), null);
                } catch (GLib.Error e) {
                    /*
                     * A non-blocking connect reports that it is still in
                     * progress; wait for the result below.
                     */
                }
                if (!waitForConnect(socket)) {
                    return null;
                }
                socket.set_blocking(true);
                socket.set_timeout(timeoutSeconds);
                return socket;
            } catch (GLib.Error e) {
                // The socket could not be created; treat it as down.
                return null;
            }
        }

        /*
         * Waits for the non-blocking connect to finish and checks the
         * result, closing the socket when it never connects.
         */
        private static bool waitForConnect (GLib.Socket socket) throws GLib.Error {
            if (!socket.condition_timed_wait(GLib.IOCondition.OUT, 2 * 1000 * 1000, null)) {
                closeQuietly(socket);
                return false;
            }
            bool connected = false;
            try {
                connected = socket.check_connect_result();
            } catch (GLib.Error e) {
                connected = false;
            }
            if (!connected) {
                closeQuietly(socket);
                return false;
            }
            return true;
        }

        /*
         * Reads until the server closes the connection. Returns false when
         * the read fails or times out, so callers do not mistake a partial
         * response for an empty container list.
         */
        private static bool readAll (GLib.Socket socket, GLib.ByteArray response) {
            var buf = new uint8[READ_CHUNK];
            try {
                ssize_t received;
                while ((received = socket.receive(buf, null)) > 0) {
                    response.append(buf[:received]);
                }
                return true;
            } catch (GLib.Error e) {
                return false;
            }
        }

        private static void closeQuietly (GLib.Socket socket) {
            try {
                socket.close();
            } catch (GLib.Error e) {
                // Ignore failures while closing a finished request.
            }
        }

        /*
         * Sends one HTTP/1.0 request with Connection: close and returns
         * the status and body. Returns false only on transport failure
         * (no socket, send/read error); HTTP error statuses still
         * return true so callers decide whether to forget the socket.
         */
        private static bool fetchHttp (string sock, string request, uint timeoutSeconds, out int status,
            out string? body) {
            status = -1;
            body = null;
            var socket = openSocket(sock, timeoutSeconds);
            if (socket == null) {
                return false;
            }
            try {
                socket.send(request.data, null);
                var response = new GLib.ByteArray();
                if (!readAll(socket, response)) {
                    return false;
                }
                response.append(new uint8[] { 0 });
                string resp = (string) response.data;
                status = httpStatus(resp);
                int bodyStart = resp.index_of("\r\n\r\n");
                if (bodyStart >= 0) {
                    body = resp.substring(bodyStart + 4);
                }
                return true;
            } catch (GLib.Error e) {
                return false;
            } finally {
                closeQuietly(socket);
            }
        }

        private static int httpStatus (string response) {
            if (!response.has_prefix("HTTP/")) {
                return -1;
            }
            int space = response.index_of(" ");
            if (space < 0) {
                return -1;
            }
            string rest = response.substring(space + 1);
            int end = rest.index_of(" ");
            if (end < 0) {
                end = rest.length;
            }
            return int.parse(rest.substring(0, end));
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
            if (!ensureService()) {
                return result;
            }
            string? sock = activeSocketPath();
            if (sock == null) {
                return result;
            }
            int httpStatus;
            string? body;
            if (!fetchContainerList(sock, out httpStatus, out body) || body == null) {
                return result;
            }
            try {
                parseContainerArray(body, ref result);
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
            if (!fetchHttp(sock,
                "GET /containers/json?all=true HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n",
                LIST_TIMEOUT, out httpStatus, out body)) {
                forgetSocket(sock);
                return false;
            }
            if (httpStatus != 200 || body == null) {
                return false;
            }
            return true;
        }

        /*
         * Parses the container list JSON into services, skipping
         * entries the engine describes incompletely.
         */
        private static void parseContainerArray (string body, ref GLib.List<AppService> result) throws GLib.Error {
            var parser = new Json.Parser();
            parser.load_from_data(body, -1);
            var root = parser.get_root();
            if (root == null) {
                return;
            }
            var array = root.get_array();
            if (array == null) {
                return;
            }
            for (int i = 0; i < array.get_length(); i++) {
                var obj = array.get_object_element(i);
                if (obj == null) {
                    continue;
                }
                result.append(buildAppService(obj));
            }
        }

        /*
         * Builds one AppService from a container list entry: labels,
         * names, image, status, ports and health.
         */
        private static AppService buildAppService (Json.Object obj) {
            string state = obj.get_string_member("State");
            bool running = (state == "running");
            string svcName;
            string projectLabel;
            string configFiles;
            string workingDir;
            parseContainerLabels(obj, out svcName, out projectLabel, out configFiles, out workingDir);
            string containerName = parseContainerName(obj, ref svcName);
            string image = obj.has_member("Image") ? obj.get_string_member("Image") : "";
            string status = obj.has_member("Status") ? obj.get_string_member("Status") : "";
            var ports = parseContainerPorts(obj);
            var service = new AppService(svcName, running);
            service.containerName = containerName;
            service.projectLabel = projectLabel;
            service.configFiles = configFiles;
            service.workingDir = workingDir;
            service.image = image;
            service.statusText = status;
            service.healthStatus = fetchHealthStatus(containerName);
            foreach (var port in ports) {
                service.ports.append(port);
            }
            return service;
        }

        /*
         * Compose origin labels for one listed container: service,
         * project, config files, and working directory.
         */
        private static void parseContainerLabels (Json.Object obj, out string svcName, out string projectLabel,
            out string configFiles, out string workingDir) {
            svcName = "";
            projectLabel = "";
            configFiles = "";
            workingDir = "";
            if (!obj.has_member("Labels")) {
                return;
            }
            var labels = obj.get_object_member("Labels");
            if (labels == null) {
                return;
            }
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

        /*
         * The container's bare name, falling back to it as the service
         * name when no label names one. Engines without labels simply
         * show their services as not created otherwise.
         */
        private static string parseContainerName (Json.Object obj, ref string svcName) {
            if (!obj.has_member("Names")) {
                return "";
            }
            var names = obj.get_array_member("Names");
            if (names == null || names.get_length() == 0) {
                return "";
            }
            string? nm = names.get_string_element(0);
            if (nm == null) {
                return "";
            }
            string bare = nm;
            while (bare.has_prefix("/")) {
                bare = bare.substring(1);
            }
            if (svcName == "" && bare.index_of("/") < 0 && bare != "") {
                svcName = bare;
            }
            return bare;
        }

        /*
         * Published port mappings for one listed container.
         */
        private static GLib.List<AppPort> parseContainerPorts (Json.Object obj) {
            var ports = new GLib.List<AppPort>();
            if (!obj.has_member("Ports")) {
                return ports;
            }
            var portArray = obj.get_array_member("Ports");
            if (portArray == null) {
                return ports;
            }
            for (int p = 0; p < portArray.get_length(); p++) {
                var portObj = portArray.get_object_element(p);
                if (portObj == null) {
                    continue;
                }
                int privatePort = 0;
                int publicPort = 0;
                string type = "tcp";
                if (portObj.has_member("PrivatePort")) {
                    privatePort = (int) portObj.get_int_member("PrivatePort");
                }
                if (portObj.has_member("PublicPort")) {
                    publicPort = (int) portObj.get_int_member("PublicPort");
                }
                if (portObj.has_member("Type")) {
                    type = portObj.get_string_member("Type");
                }
                ports.append(new AppPort(publicPort, privatePort, type));
            }
            return ports;
        }

        /*
         * The health status from a container inspect, or "" when the
         * container reports none. Malformed responses stay empty.
         */
        private static string fetchHealthStatus (string containerName) {
            if (containerName == "") {
                return "";
            }
            string? inspect = containerInspect(containerName);
            if (inspect == null) {
                return "";
            }
            try {
                var hParser = new Json.Parser();
                hParser.load_from_data(inspect, -1);
                var hRoot = hParser.get_root();
                var hObj = hRoot != null ? hRoot.get_object() : null;
                if (hObj == null) {
                    return "";
                }
                var hState = hObj.get_object_member("State");
                if (hState == null || !hState.has_member("Health")) {
                    return "";
                }
                var hHealth = hState.get_object_member("Health");
                if (hHealth != null && hHealth.has_member("Status")) {
                    return hHealth.get_string_member("Status");
                }
            } catch (GLib.Error e) {
                // Ignore malformed inspect response.
            }
            return "";
        }

        /*
         * Sends a container lifecycle request to the engine socket and
         * reports success based on the HTTP status code. On failure,
         * detail carries the engine's own reason (its {"message": ...}
         * body, single-lined and capped) so toasts can name the cause
         * instead of leaving a bare "Failed to ...".
         */
        private static string buildContainerRequest (string method, string resource) {
            return method + " /containers/" + resource +
                " HTTP/1.0\r\nHost: localhost\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
        }

        public static bool containerRequest (string method, string resource, out string? detail) {
            detail = null;
            string? sock = activeSocketPath();
            if (sock == null) {
                if (!ensureService()) {
                    return false;
                }
                sock = activeSocketPath();
            }
            if (sock == null) {
                return false;
            }

            int status;
            string? body;
            string request = buildContainerRequest(method, resource);
            if (!fetchHttp(sock, request, ACTION_TIMEOUT, out status, out body)) {
                forgetSocket(sock);
                return false;
            }
            if (status < 0) {
                forgetSocket(sock);
                return false;
            }
            if (status < 200 || status >= 300) {
                detail = apiErrorDetail(body);
                return false;
            }
            return true;
        }

        /*
         * The engine's failure reason from a Docker-compatible error
         * body ({"message": "..."}), single-lined and capped for toasts.
         * Falls back to the raw body when it is not JSON.
         */
        public static string? apiErrorDetail (string? body) {
            if (body == null) {
                return null;
            }
            string text = extractJsonMessage(body.strip());
            if (text == "") {
                return null;
            }
            return singleLineSnippet(text);
        }

        /*
         * Pulls the "message" field out of a JSON error body, or
         * returns the text unchanged when it is not JSON.
         */
        private static string extractJsonMessage (string text) {
            try {
                var parser = new Json.Parser();
                parser.load_from_data(text, -1);
                var root = parser.get_root();
                var obj = root != null ? root.get_object() : null;
                if (obj != null && obj.has_member("message")) {
                    return obj.get_string_member("message").strip();
                }
            } catch (GLib.Error e) {
                // Not JSON; report the raw body.
            }
            return text;
        }

        /*
         * Flattens an error to one capped line: whitespace runs
         * collapse, overlong tails are cut with an ellipsis.
         */
        private static string singleLineSnippet (string text) {
            string flat = text.replace("\n", " ").replace("\r", " ").strip();
            while (flat.contains("  ")) {
                flat = flat.replace("  ", " ");
            }
            if (flat.length > ERROR_SNIPPET_MAX) {
                flat = flat.substring(0, ERROR_SNIPPET_MAX) + "…";
            }
            return flat;
        }

        public static bool containerAction (string name, string action, out string? detail) {
            detail = null;
            return containerRequest("POST", name + "/" + action, out detail);
        }

        /*
         * GET /containers/{name}/json and return the response body, or null
         * on any failure.
         */
        public static string? containerInspect (string name) {
            if (!ensureService()) {
                return null;
            }
            string? sock = activeSocketPath();
            if (sock == null) {
                return null;
            }

            int status;
            string? body;
            string request = "GET /containers/" + name +
                "/json HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n";
            if (!fetchHttp(sock, request, LIST_TIMEOUT, out status, out body)) {
                forgetSocket(sock);
                return null;
            }
            if (status != 200 || body == null) {
                return null;
            }
            return body;
        }

        /*
         * GET /containers/{name}/logs and return the log text. Without a
         * TTY the Docker-compatible API returns a multiplexed stream with
         * 8-byte headers per frame; containers with a TTY return a raw
         * stream. Both shapes are handled here.
         */
        public static string? containerLogs (string name, int tail = 200) {
            string? sock;
            GLib.Socket? socket;
            if (!acquireLogSocket(out sock, out socket) || socket == null) {
                return null;
            }
            try {
                GLib.ByteArray response;
                if (!readLogResponse(socket, sock, name, tail, out response)) {
                    return null;
                }
                return decodeLogBody(response.data);
            } finally {
                closeQuietly(socket);
            }
        }

        /*
         * Opens a streaming log socket: the cached path, the ensured
         * service, then the connection. The caller owns the socket and
         * closes it when the stream ends.
         */
        public static GLib.Socket? openLogSocket (out string? sock) {
            GLib.Socket? socket;
            if (!acquireLogSocket(out sock, out socket)) {
                return null;
            }
            return socket;
        }

        /*
         * Opens a log-stream socket: the cached path, the ensured
         * service, then the connection. A dead socket is forgotten so
         * the next poll redetects, and every failure here returns
         * false with nothing left open.
         */
        private static bool acquireLogSocket (out string? sock, out GLib.Socket? socket) {
            sock = activeSocketPath();
            if (sock == null) {
                if (!ensureService()) {
                    socket = null;
                    return false;
                }
                sock = activeSocketPath();
            }
            if (sock == null) {
                socket = null;
                return false;
            }
            socket = openSocket(sock, ACTION_TIMEOUT);
            if (socket == null) {
                forgetSocket(sock);
                return false;
            }
            return true;
        }

        /*
         * Sends the log request and reads the full response. A short
         * read forgets the socket so the next poll redetects.
         */
        private static bool readLogResponse (GLib.Socket socket, string? sock, string name, int tail,
            out GLib.ByteArray response) {
            response = new GLib.ByteArray();
            string tailParam = tail > 0 ? tail.to_string() : "all";
            string request = "GET /containers/" + name + "/logs?stdout=1&stderr=1&tail=" + tailParam +
                " HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n";
            try {
                socket.send(request.data, null);
            } catch (GLib.Error e) {
                forgetSocket(sock);
                return false;
            }
            if (!readAll(socket, response)) {
                forgetSocket(sock);
                return false;
            }
            return true;
        }

        /*
         * Decodes one log body: multiplexed frames first, then the raw
         * stream for TTY containers, or null when neither yields text.
         * Raw bytes throughout, since multiplexed frames embed nulls
         * that would truncate a string.
         */
        private static string? decodeLogBody (uint8[] raw) {
            int bodyStart = findBodyStart(raw);
            if (bodyStart < 0) {
                return null;
            }
            string? demuxed = decodeMultiplexedLogs(raw, bodyStart);
            if (demuxed != null) {
                return demuxed;
            }
            var fallback = new GLib.StringBuilder();
            for (int i = bodyStart; i < raw.length; i++) {
                fallback.append_c((char) raw[i]);
            }
            if (fallback.len > 0) {
                return fallback.str;
            }
            return null;
        }

        /*
         * Offset of the HTTP body in a raw response, or -1 when the
         * header terminator is missing.
         */
        public static int findBodyStart (uint8[] raw) {
            for (int i = 0; i + 3 < raw.length; i++) {
                if (raw[i] == 0x0D && raw[i+1] == 0x0A && raw[i+2] == 0x0D && raw[i+3] == 0x0A) {
                    return i + 4;
                }
            }
            return -1;
        }

        /*
         * Decodes a multiplexed Docker log stream: each frame has an
         * 8-byte header (stream type 0-2, 3 reserved bytes, 4-byte
         * big-endian size) followed by the payload. Returns null when
         * the body is not multiplexed (TTY containers send raw text)
         * or holds no payload, so the caller falls back to raw.
         */
        private static string? decodeMultiplexedLogs (uint8[] raw, int bodyStart) {
            if (!hasMultiplexedHeader(raw, bodyStart)) {
                return null;
            }
            var result = new GLib.StringBuilder();
            appendMultiplexedFrames(raw, bodyStart, result);
            if (result.len > 0) {
                return result.str;
            }
            return null;
        }

        /*
         * Sniffs the Docker multiplexed header: a stream type (0-2)
         * followed by three zero bytes. Containers with a TTY send
         * raw text instead, which this rejects.
         */
        private static bool hasMultiplexedHeader (uint8[] raw, int bodyStart) {
            return bodyStart + 8 <= raw.length
                && raw[bodyStart] <= 2
                && raw[bodyStart + 1] == 0
                && raw[bodyStart + 2] == 0
                && raw[bodyStart + 3] == 0;
        }

        /*
         * Walks the length-prefixed frames from the body start,
         * clamping a truncated final frame instead of dropping it.
         */
        private static void appendMultiplexedFrames (uint8[] raw, int bodyStart, GLib.StringBuilder result) {
            int pos = bodyStart;
            while (pos + 8 <= raw.length) {
                uint32 size = ((uint32) raw[pos + 4] << 24)
                    | ((uint32) raw[pos + 5] << 16)
                    | ((uint32) raw[pos + 6] << 8)
                    | ((uint32) raw[pos + 7]);
                pos += 8;
                if (pos + (int) size > raw.length) {
                    size = (uint32) (raw.length - pos);
                }
                for (uint32 i = 0; i < size; i++) {
                    result.append_c((char) raw[pos + (int) i]);
                }
                pos += (int) size;
                if (size == 0) {
                    break;
                }
            }
        }

        public static bool startContainer (string name, out string? detail) {
            detail = null;
            return containerAction(name, "start", out detail);
        }

        public static bool stopContainer (string name, out string? detail) {
            detail = null;
            return containerAction(name, "stop?t=10", out detail);
        }

        public static bool restartContainer (string name, out string? detail) {
            detail = null;
            return containerAction(name, "restart?t=10", out detail);
        }

        /*
         * DELETE /containers/{name}?force=true removes the container even
         * when it is still running.
         */
        public static bool removeContainer (string name, out string? detail) {
            detail = null;
            return containerRequest("DELETE", name + "?force=true", out detail);
        }

        /*
         * Readiness of an app's published ports: the engine class owns
         * the probe, its generation and publishing the result, so a new
         * action for the same app supersedes an older probe instead of
         * racing it.
         */
        public const int READINESS_POLL_SECONDS = 2;
        public const int READINESS_TIMEOUT_SECONDS = 180;

        private static GLib.Mutex readinessMutex;
        private static GLib.HashTable<string, string>? generationStore = null;
        private static GLib.HashTable<string, string>? detailStore = null;

        /*
         * Lazily created: a static field initializer runs in class_init,
         * which never happens for a class that is only used statically,
         * leaving the field at its C default (null).
         */
        private static GLib.HashTable<string, string> generations () {
            if (generationStore == null) {
                generationStore = new GLib.HashTable<string, string>(GLib.str_hash, GLib.str_equal);
            }
            return generationStore;
        }

        private static GLib.HashTable<string, string> details () {
            if (detailStore == null) {
                detailStore = new GLib.HashTable<string, string>(GLib.str_hash, GLib.str_equal);
            }
            return detailStore;
        }

        /*
         * Starts the port probe for one app. Apps without published TCP
         * ports are reachable immediately: there is nothing observable to
         * wait for. Results are published into State on the main thread.
         */
        public static void beginReadiness (string appName, GLib.List<AppService> services) {
            publishReadiness(appName, State.READINESS_CHECKING);
            string ports = collectReadinessPorts(services);
            setReadinessDetail(appName, ports != "" ? "probing " + ports : "no published ports");
            if (ports == "") {
                publishReadiness(appName, State.READINESS_READY);
                return;
            }
            uint generation = nextReadinessGeneration(appName);
            new GLib.Thread<bool>(null, () => {
                return runReadiness(appName, ports, generation);
            });
        }

        /*
         * The last probe result for one app, for the wait line. Empty
         * until beginReadiness has run.
         */
        public static string readinessDetailFor (string appName) {
            readinessMutex.lock();
            string? detail = details().lookup(appName);
            readinessMutex.unlock();
            return detail != null ? detail : "";
        }

        private static void setReadinessDetail (string appName, string detail) {
            readinessMutex.lock();
            details().insert(appName, detail.replace("\n", " "));
            readinessMutex.unlock();
        }

        private static string collectReadinessPorts (GLib.List<AppService> services) {
            var ports = new GLib.StringBuilder();
            var seen = new GLib.HashTable<string, bool>(GLib.str_hash, GLib.str_equal);
            foreach (var service in services) {
                foreach (var port in service.ports) {
                    if (port.publicPort <= 0 || port.protocol == "udp") {
                        continue;
                    }
                    string text = port.publicPort.to_string();
                    if (seen.contains(text)) {
                        continue;
                    }
                    seen.insert(text, true);
                    if (ports.len > 0) {
                        ports.append(",");
                    }
                    ports.append(text);
                }
            }
            return ports.str;
        }

        private static uint nextReadinessGeneration (string appName) {
            readinessMutex.lock();
            string? text = generations().lookup(appName);
            uint current = text != null ? uint.parse(text) : 0;
            uint next = current + 1;
            generations().insert(appName, next.to_string());
            readinessMutex.unlock();
            return next;
        }

        private static bool isCurrentReadiness (string appName, uint generation) {
            readinessMutex.lock();
            string? text = generations().lookup(appName);
            uint current = text != null ? uint.parse(text) : 0;
            readinessMutex.unlock();
            return current == generation;
        }

        private static bool runReadiness (string appName, string ports, uint generation) {
            int64 startedAt = GLib.get_monotonic_time();
            bool anyOpen = false;
            while ((GLib.get_monotonic_time() - startedAt) / 1000000 < READINESS_TIMEOUT_SECONDS) {
                if (!isCurrentReadiness(appName, generation)) {
                    return false;
                }
                if (probeReadinessPorts(appName, ports, out anyOpen)) {
                    publishReadiness(appName, State.READINESS_READY);
                    return false;
                }
                GLib.Thread.usleep(READINESS_POLL_SECONDS * 1000 * 1000);
            }
            if (isCurrentReadiness(appName, generation)) {
                publishReadiness(appName, anyOpen
                    ? State.READINESS_PARTIAL : State.READINESS_UNREACHABLE);
            }
            return false;
        }

        /*
         * Probes every port and records the per-port detail. Returns
         * true when all are open; anyOpen reports whether at least one
         * was, which separates a partly reachable app from a dead one.
         */
        private static bool probeReadinessPorts (string appName, string ports, out bool anyOpen) {
            var details = new GLib.StringBuilder();
            bool allOpen = true;
            anyOpen = false;
            foreach (var text in ports.split(",")) {
                int port = int.parse(text);
                if (port <= 0) {
                    continue;
                }
                string detail;
                bool open = probeReadinessPort(port, out detail);
                if (details.len > 0) {
                    details.append("; ");
                }
                details.append(detail);
                if (open) {
                    anyOpen = true;
                } else {
                    allOpen = false;
                }
            }
            setReadinessDetail(appName, details.str);
            return allOpen;
        }

        /*
         * One host port from the app's own network namespace. A
         * connection that stays open or answers is ready; one the port
         * proxy closes because the backend refused is not. The detail is
         * single-line and mirrors the decision.
         */
        private static bool probeReadinessPort (int port, out string detail) {
            detail = "%d: connect failed".printf(port);
            GLib.Socket? socket = null;
            try {
                socket = new GLib.Socket(GLib.SocketFamily.IPV4, GLib.SocketType.STREAM,
                    GLib.SocketProtocol.TCP);
                socket.set_timeout(2);
                var address = new GLib.InetSocketAddress(
                    new GLib.InetAddress.loopback(GLib.SocketFamily.IPV4), (uint16) port);
                if (!socket.connect(address, null)) {
                    return false;
                }
                /*
                 * A silent but open service is ready. condition_timed_wait
                 * reports its timeout as G_IO_ERROR_TIMED_OUT, not false,
                 * so that error is the "open, nothing to say yet" case.
                 */
                try {
                    if (!socket.condition_timed_wait(GLib.IOCondition.IN, 300 * 1000, null)) {
                        detail = "%d: open".printf(port);
                        return true;
                    }
                } catch (GLib.IOError e) {
                    if (e is GLib.IOError.TIMED_OUT) {
                        detail = "%d: open".printf(port);
                        return true;
                    }
                    detail = "%d: %s".printf(port, e.message);
                    return false;
                }
                var buffer = new uint8[1];
                ssize_t received = socket.receive(buffer, null);
                if (received > 0) {
                    detail = "%d: answered".printf(port);
                    return true;
                }
                detail = "%d: closed by proxy".printf(port);
                return false;
            } catch (GLib.Error e) {
                detail = "%d: %s".printf(port, e.message.replace("\n", " "));
                return false;
            } finally {
                if (socket != null) {
                    try {
                        socket.close();
                    } catch (GLib.Error e) {
                        // Already closed.
                    }
                }
            }
        }

        private static void publishReadiness (string appName, string state) {
            GLib.MainContext.default().invoke(() => {
                Application.getState().setReadiness(appName, state);
                return false;
            });
        }
    }
}
