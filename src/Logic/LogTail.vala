
namespace Logic {
    /*
     * LogTail — follows one container's engine log stream until
     * stopped. The stream is decoded incrementally, so frames and
     * lines split across reads still arrive whole.
     */
    public class LogTail {
        public delegate void LineFunc (string line);

        private string containerName;
        private int tail;
        private LineFunc onLine;
        private GLib.Socket? socket = null;
        private GLib.Mutex mutex;
        private bool stopped = false;

        public LogTail (string containerName, int tail, owned LineFunc onLine) {
            this.containerName = containerName;
            this.tail = tail;
            this.onLine = (owned) onLine;
        }

        public void start () {
            new GLib.Thread<bool>(null, this.run);
        }

        /*
         * Ends the stream. Only this follower is stopped; the container
         * keeps running.
         */
        public void stop () {
            this.mutex.lock();
            this.stopped = true;
            var open = this.socket;
            this.mutex.unlock();
            if (open != null) {
                LogTail.closeQuietly(open);
            }
        }

        private bool isStopped () {
            this.mutex.lock();
            bool value = this.stopped;
            this.mutex.unlock();
            return value;
        }

        private bool run () {
            string? sock;
            var opened = EngineLogs.openLogSocket(out sock);
            if (opened == null) {
                return false;
            }
            this.mutex.lock();
            this.socket = opened;
            bool stopNow = this.stopped;
            this.mutex.unlock();
            if (stopNow) {
                LogTail.closeQuietly(opened);
                return false;
            }
            try {
                opened.set_timeout(1);
                opened.send(this.request().data, null);
                this.readLoop(opened);
            } catch (GLib.Error e) {
                // Stopped or the stream ended.
            } finally {
                LogTail.closeQuietly(opened);
            }
            return false;
        }

        private string request () {
            string tailParam = this.tail > 0 ? this.tail.to_string() : "all";
            return "GET /containers/" + this.containerName + "/logs?stdout=1&stderr=1&follow=1&tail=" +
                tailParam + " HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n";
        }

        /*
         * Reads until the engine closes the stream or the tail is
         * stopped. A read timeout is normal: it re-checks the stop flag
         * and reads again.
         */
        private void readLoop (GLib.Socket opened) {
            var buffer = new uint8[65536];
            var decoder = new LogStreamDecoder();
            while (!this.isStopped()) {
                ssize_t received;
                try {
                    received = opened.receive(buffer, null);
                } catch (GLib.Error e) {
                    if (this.isStopped()) {
                        break;
                    }
                    continue;
                }
                if (received <= 0) {
                    break;
                }
                decoder.feed(buffer[0:(int) received], (line) => {
                    this.onLine(line);
                });
            }
            decoder.finish((line) => {
                this.onLine(line);
            });
        }

        private static void closeQuietly (GLib.Socket socket) {
            try {
                socket.close();
            } catch (GLib.Error e) {
                // Already closed.
            }
        }
    }
}
