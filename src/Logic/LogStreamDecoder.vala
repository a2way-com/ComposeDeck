
namespace Logic {
    /*
     * LogStreamDecoder — incremental decoder for one engine log
     * response: skips the HTTP headers, then demultiplexes the Docker
     * frame stream (or passes TTY text through), yielding complete
     * lines. Frames and lines may be split across any number of reads.
     */
    public class LogStreamDecoder {
        public delegate void LineFunc (string line);

        private GLib.ByteArray pending = new GLib.ByteArray();
        private GLib.StringBuilder partial = new GLib.StringBuilder();
        private bool bodyStarted = false;
        private bool decided = false;
        private bool multiplexed = false;

        /*
         * Feeds the next chunk of raw response bytes and reports every
         * complete line it completes.
         */
        public void feed (uint8[] chunk, LineFunc onLine) {
            this.pending.append(chunk);
            if (!this.bodyStarted) {
                int start = EngineLogs.findBodyStart(this.pending.data);
                if (start < 0) {
                    return;
                }
                this.bodyStarted = true;
                this.pending.remove_range(0, (uint) start);
            }
            this.decode(onLine);
        }

        /*
         * Reports a trailing line that the stream ended without a
         * newline after.
         */
        public void finish (LineFunc onLine) {
            this.flush(onLine);
        }

        private void decode (LineFunc onLine) {
            if (!this.decideMultiplexed()) {
                return;
            }
            if (this.multiplexed) {
                this.takeFrames(onLine);
            } else {
                this.appendPayload(this.pending.data, onLine);
                this.pending.remove_range(0, this.pending.data.length);
            }
        }

        /*
         * Whether the body is a multiplexed frame stream. The first
         * frame header is a stream type 0-2 followed by three zero
         * bytes; TTY containers send raw text instead. The decision is
         * made once, after the first 8 bytes: re-deciding would strand a
         * short trailing chunk of raw text.
         */
        private bool decideMultiplexed () {
            if (this.decided) {
                return true;
            }
            uint8[] data = this.pending.data;
            if (data.length < 8) {
                return false;
            }
            this.multiplexed = data[0] <= 2 && data[1] == 0 && data[2] == 0 && data[3] == 0;
            this.decided = true;
            return true;
        }

        /*
         * Consumes every complete frame, leaving a partial one for the
         * next read.
         */
        private void takeFrames (LineFunc onLine) {
            while (true) {
                uint8[] data = this.pending.data;
                if (data.length < 8) {
                    return;
                }
                uint32 size = LogStreamDecoder.frameSize(data);
                if (data.length < 8 + (int) size) {
                    return;
                }
                uint8[] payload = new uint8[size];
                for (uint32 i = 0; i < size; i++) {
                    payload[i] = data[8 + (int) i];
                }
                this.appendPayload(payload, onLine);
                this.pending.remove_range(0, 8 + size);
            }
        }

        private static uint32 frameSize (uint8[] data) {
            return ((uint32) data[4] << 24)
                | ((uint32) data[5] << 16)
                | ((uint32) data[6] << 8)
                | ((uint32) data[7]);
        }

        private void appendPayload (uint8[] payload, LineFunc onLine) {
            foreach (var b in payload) {
                if (b == '\n') {
                    this.flush(onLine);
                } else {
                    this.partial.append_c((char) b);
                }
            }
        }

        private void flush (LineFunc onLine) {
            string line = this.partial.str.strip();
            this.partial = new GLib.StringBuilder();
            if (line != "") {
                onLine(line);
            }
        }
    }
}
