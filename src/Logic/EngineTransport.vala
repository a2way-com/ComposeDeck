namespace Logic {
    /*
     * EngineTransport — bounded Unix-socket HTTP/1.0 for the
     * container engine API: connect with a timeout, send one request,
     * read the whole response, and parse its status line.
     */
    public class EngineTransport {
        public const int READ_CHUNK = 65536;

        /*
         * Connects to an engine socket. The connect is non-blocking with a
         * bounded wait, so a wedged engine cannot block a worker thread
         * indefinitely. The returned socket is blocking with a send/receive
         * timeout, which keeps the request itself bounded as well.
         */
        internal static GLib.Socket? openSocket (string sock, uint timeoutSeconds) {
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
                if (!EngineTransport.waitForConnect(socket)) {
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
                EngineTransport.closeQuietly(socket);
                return false;
            }
            bool connected = false;
            try {
                connected = socket.check_connect_result();
            } catch (GLib.Error e) {
                connected = false;
            }
            if (!connected) {
                EngineTransport.closeQuietly(socket);
                return false;
            }
            return true;
        }

        /*
         * Reads until the server closes the connection. Returns false when
         * the read fails or times out, so callers do not mistake a partial
         * response for an empty container list.
         */
        internal static bool readAll (GLib.Socket socket, GLib.ByteArray response) {
            var buf = new uint8[EngineTransport.READ_CHUNK];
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

        internal static void closeQuietly (GLib.Socket socket) {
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
        internal static bool fetchHttp (string sock, string request, uint timeoutSeconds, out int status,
            out string? body) {
            status = -1;
            body = null;
            var socket = EngineTransport.openSocket(sock, timeoutSeconds);
            if (socket == null) {
                return false;
            }
            try {
                socket.send(request.data, null);
                var response = new GLib.ByteArray();
                if (!EngineTransport.readAll(socket, response)) {
                    return false;
                }
                response.append(new uint8[] { 0 });
                string resp = (string) response.data;
                status = EngineTransport.httpStatus(resp);
                int bodyStart = resp.index_of("\r\n\r\n");
                if (bodyStart >= 0) {
                    body = resp.substring(bodyStart + 4);
                }
                return true;
            } catch (GLib.Error e) {
                return false;
            } finally {
                EngineTransport.closeQuietly(socket);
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
    }
}
