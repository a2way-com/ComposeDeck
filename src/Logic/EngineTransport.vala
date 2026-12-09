
namespace Logic {
    /*
     * EngineTransport — bounded Unix-socket HTTP for the container
     * engine: non-blocking connect with a bounded wait, full-response
     * reads, and one-shot GET/response parsing. No engine state and
     * no container knowledge; callers decide what a failure means.
     */
    public class EngineTransport {
        public const uint CONNECT_TIMEOUT = 2;
        public const uint LIST_TIMEOUT = 5;
        public const uint ACTION_TIMEOUT = 10;
        public const int READ_CHUNK = 65536;

        /*
         * Connects to an engine socket. The connect is non-blocking with a
         * bounded wait, so a wedged engine cannot block a worker thread
         * indefinitely. The returned socket is blocking with a send/receive
         * timeout, which keeps the request itself bounded as well.
         */
        public static GLib.Socket? openSocket (string sock, uint timeoutSeconds) {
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
        public static bool readAll (GLib.Socket socket, GLib.ByteArray response) {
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

        public static void closeQuietly (GLib.Socket socket) {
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
        public static bool fetchHttp (string sock, string request, uint timeoutSeconds, out int status,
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

        public static int httpStatus (string response) {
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
