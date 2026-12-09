
namespace Logic {
    /*
     * ContainerApi — Docker-compatible container endpoints: listing
     * with enrichment parsing, inspect, logs, lifecycle actions, and
     * local TCP probing. Engine detection and sockets stay in
     * ComposeService; this class owns no connection state.
     */
    public class ContainerApi {
        public const int ERROR_SNIPPET_MAX = 300;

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
            if (!EngineTransport.fetchHttp(sock,
                "GET /containers/json?all=true HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n",
                EngineTransport.LIST_TIMEOUT, out httpStatus, out body)) {
                ComposeService.forgetSocket(sock);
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
        public static void parseContainerLabels (Json.Object obj, out string svcName, out string projectLabel,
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
        public static string parseContainerName (Json.Object obj, ref string svcName) {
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
        public static GLib.List<AppPort> parseContainerPorts (Json.Object obj) {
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
        public static string fetchHealthStatus (string containerName) {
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
            string? sock = ComposeService.activeSocketPath();
            if (sock == null) {
                if (!ComposeService.ensureService()) {
                    return false;
                }
                sock = ComposeService.activeSocketPath();
            }
            if (sock == null) {
                return false;
            }

            int status;
            string? body;
            string request = buildContainerRequest(method, resource);
            if (!EngineTransport.fetchHttp(sock, request, EngineTransport.ACTION_TIMEOUT, out status, out body)) {
                ComposeService.forgetSocket(sock);
                return false;
            }
            if (status < 0) {
                ComposeService.forgetSocket(sock);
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
            string? sock = ComposeService.activeSocketPath();
            if (sock == null) {
                return null;
            }

            int status;
            string? body;
            string request = "GET /containers/" + name +
                "/json HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n";
            if (!EngineTransport.fetchHttp(sock, request, EngineTransport.LIST_TIMEOUT, out status, out body)) {
                ComposeService.forgetSocket(sock);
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
                EngineTransport.closeQuietly(socket);
            }
        }

        /*
         * Opens a log-stream socket: the cached path, the ensured
         * service, then the connection. A dead socket is forgotten so
         * the next poll redetects, and every failure here returns
         * false with nothing left open.
         */
        private static bool acquireLogSocket (out string? sock, out GLib.Socket? socket) {
            sock = ComposeService.activeSocketPath();
            if (sock == null) {
                if (!ComposeService.ensureService()) {
                    socket = null;
                    return false;
                }
                sock = ComposeService.activeSocketPath();
            }
            if (sock == null) {
                socket = null;
                return false;
            }
            socket = EngineTransport.openSocket(sock, EngineTransport.ACTION_TIMEOUT);
            if (socket == null) {
                ComposeService.forgetSocket(sock);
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
                ComposeService.forgetSocket(sock);
                return false;
            }
            if (!EngineTransport.readAll(socket, response)) {
                ComposeService.forgetSocket(sock);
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
        public static string? decodeMultiplexedLogs (uint8[] raw, int bodyStart) {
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
    }
}
