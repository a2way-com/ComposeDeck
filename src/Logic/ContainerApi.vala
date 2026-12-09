namespace Logic {
    /*
     * ContainerApi — the Docker-compatible container endpoints
     * ComposeDeck uses: lifecycle requests, actions, inspect, and
     * the engine's own failure reason for toasts.
     */
    public class ContainerApi {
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
            string? sock = Engine.activeSocketPath();
            if (sock == null) {
                if (!Engine.ensureService()) {
                    return false;
                }
                sock = Engine.activeSocketPath();
            }
            if (sock == null) {
                return false;
            }

            int status;
            string? body;
            string request = ContainerApi.buildContainerRequest(method, resource);
            if (!EngineTransport.fetchHttp(sock, request, Engine.ACTION_TIMEOUT, out status, out body)) {
                Engine.forgetSocket(sock);
                return false;
            }
            if (status < 0) {
                Engine.forgetSocket(sock);
                return false;
            }
            if (status < 200 || status >= 300) {
                detail = ContainerApi.apiErrorDetail(body);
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
            string text = ContainerApi.extractJsonMessage(body.strip());
            if (text == "") {
                return null;
            }
            return ContainerApi.singleLineSnippet(text);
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
            if (flat.length > Engine.ERROR_SNIPPET_MAX) {
                flat = flat.substring(0, Engine.ERROR_SNIPPET_MAX) + "…";
            }
            return flat;
        }

        public static bool containerAction (string name, string action, out string? detail) {
            detail = null;
            return ContainerApi.containerRequest("POST", name + "/" + action, out detail);
        }

        /*
         * GET /containers/{name}/json and return the response body, or null
         * on any failure.
         */
        public static string? containerInspect (string name) {
            if (!Engine.ensureService()) {
                return null;
            }
            string? sock = Engine.activeSocketPath();
            if (sock == null) {
                return null;
            }

            int status;
            string? body;
            string request = "GET /containers/" + name +
                "/json HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n";
            if (!EngineTransport.fetchHttp(sock, request, Engine.LIST_TIMEOUT, out status, out body)) {
                Engine.forgetSocket(sock);
                return null;
            }
            if (status != 200 || body == null) {
                return null;
            }
            return body;
        }

        public static bool startContainer (string name, out string? detail) {
            detail = null;
            return ContainerApi.containerAction(name, "start", out detail);
        }

        public static bool stopContainer (string name, out string? detail) {
            detail = null;
            return ContainerApi.containerAction(name, "stop?t=10", out detail);
        }

        public static bool restartContainer (string name, out string? detail) {
            detail = null;
            return ContainerApi.containerAction(name, "restart?t=10", out detail);
        }

        /*
         * DELETE /containers/{name}?force=true removes the container even
         * when it is still running.
         */
        public static bool removeContainer (string name, out string? detail) {
            detail = null;
            return ContainerApi.containerRequest("DELETE", name + "?force=true", out detail);
        }
    }
}
