namespace Logic {
    /*
     * EngineLogs — reads and decodes the engine's container log
     * endpoint: a multiplexed frame stream for containers without a
     * TTY, raw text for ones with it.
     */
    public class EngineLogs {
        /*
         * GET /containers/{name}/logs and return the log text. Without a
         * TTY the Docker-compatible API returns a multiplexed stream with
         * 8-byte headers per frame; containers with a TTY return a raw
         * stream. Both shapes are handled here.
         */
        public static string? containerLogs (string name, int tail = 200) {
            string? sock;
            GLib.Socket? socket;
            if (!EngineLogs.acquireLogSocket(out sock, out socket) || socket == null) {
                return null;
            }
            try {
                GLib.ByteArray response;
                if (!EngineLogs.readLogResponse(socket, sock, name, tail, out response)) {
                    return null;
                }
                return EngineLogs.decodeLogBody(response.data);
            } finally {
                EngineTransport.closeQuietly(socket);
            }
        }

        /*
         * Opens a streaming log socket: the cached path, the ensured
         * service, then the connection. The caller owns the socket and
         * closes it when the stream ends.
         */
        public static GLib.Socket? openLogSocket (out string? sock) {
            GLib.Socket? socket;
            if (!EngineLogs.acquireLogSocket(out sock, out socket)) {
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
            sock = Engine.activeSocketPath();
            if (sock == null) {
                if (!Engine.ensureService()) {
                    socket = null;
                    return false;
                }
                sock = Engine.activeSocketPath();
            }
            if (sock == null) {
                socket = null;
                return false;
            }
            socket = EngineTransport.openSocket(sock, Engine.ACTION_TIMEOUT);
            if (socket == null) {
                Engine.forgetSocket(sock);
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
                Engine.forgetSocket(sock);
                return false;
            }
            if (!EngineTransport.readAll(socket, response)) {
                Engine.forgetSocket(sock);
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
            int bodyStart = EngineLogs.findBodyStart(raw);
            if (bodyStart < 0) {
                return null;
            }
            string? demuxed = EngineLogs.decodeMultiplexedLogs(raw, bodyStart);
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
            if (!EngineLogs.hasMultiplexedHeader(raw, bodyStart)) {
                return null;
            }
            var result = new GLib.StringBuilder();
            EngineLogs.appendMultiplexedFrames(raw, bodyStart, result);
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
    }
}
