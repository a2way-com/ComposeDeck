namespace Logic {
    /*
     * EngineReadiness — waits for an app's published ports to become
     * reachable after an action. It owns the per-app probe generation
     * so a newer action supersedes an older probe instead of racing
     * it, and publishes the result into State on the main thread.
     */
    public class EngineReadiness {
        /*
         * Poll cadence and the overall wait for one app's probe.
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
            if (EngineReadiness.generationStore == null) {
                EngineReadiness.generationStore = new GLib.HashTable<string, string>(GLib.str_hash, GLib.str_equal);
            }
            return EngineReadiness.generationStore;
        }

        private static GLib.HashTable<string, string> details () {
            if (EngineReadiness.detailStore == null) {
                EngineReadiness.detailStore = new GLib.HashTable<string, string>(GLib.str_hash, GLib.str_equal);
            }
            return EngineReadiness.detailStore;
        }

        /*
         * Starts the port probe for one app. Apps without published TCP
         * ports are reachable immediately: there is nothing observable to
         * wait for. Results are published into State on the main thread.
         */
        public static void beginReadiness (string appName, GLib.List<AppService> services) {
            EngineReadiness.publishReadiness(appName, State.READINESS_CHECKING);
            string ports = EngineReadiness.collectReadinessPorts(services);
            EngineReadiness.setReadinessDetail(appName, ports != "" ? "probing " + ports : "no published ports");
            if (ports == "") {
                EngineReadiness.publishReadiness(appName, State.READINESS_READY);
                return;
            }
            uint generation = EngineReadiness.nextReadinessGeneration(appName);
            new GLib.Thread<bool>(null, () => {
                return EngineReadiness.runReadiness(appName, ports, generation);
            });
        }

        /*
         * The last probe result for one app, for the wait line. Empty
         * until beginReadiness has run.
         */
        public static string readinessDetailFor (string appName) {
            EngineReadiness.readinessMutex.lock();
            string? detail = EngineReadiness.details().lookup(appName);
            EngineReadiness.readinessMutex.unlock();
            return detail != null ? detail : "";
        }

        private static void setReadinessDetail (string appName, string detail) {
            EngineReadiness.readinessMutex.lock();
            EngineReadiness.details().insert(appName, detail.replace("\n", " "));
            EngineReadiness.readinessMutex.unlock();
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
            EngineReadiness.readinessMutex.lock();
            string? text = EngineReadiness.generations().lookup(appName);
            uint current = text != null ? uint.parse(text) : 0;
            uint next = current + 1;
            EngineReadiness.generations().insert(appName, next.to_string());
            EngineReadiness.readinessMutex.unlock();
            return next;
        }

        private static bool isCurrentReadiness (string appName, uint generation) {
            EngineReadiness.readinessMutex.lock();
            string? text = EngineReadiness.generations().lookup(appName);
            uint current = text != null ? uint.parse(text) : 0;
            EngineReadiness.readinessMutex.unlock();
            return current == generation;
        }

        private static bool runReadiness (string appName, string ports, uint generation) {
            int64 startedAt = GLib.get_monotonic_time();
            bool anyOpen = false;
            while ((GLib.get_monotonic_time() - startedAt) / 1000000 < EngineReadiness.READINESS_TIMEOUT_SECONDS) {
                if (!EngineReadiness.isCurrentReadiness(appName, generation)) {
                    return false;
                }
                if (EngineReadiness.probeReadinessPorts(appName, ports, out anyOpen)) {
                    EngineReadiness.publishReadiness(appName, State.READINESS_READY);
                    return false;
                }
                GLib.Thread.usleep(EngineReadiness.READINESS_POLL_SECONDS * 1000 * 1000);
            }
            if (EngineReadiness.isCurrentReadiness(appName, generation)) {
                EngineReadiness.publishReadiness(appName, anyOpen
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
                bool open = EngineReadiness.probeReadinessPort(port, out detail);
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
            EngineReadiness.setReadinessDetail(appName, details.str);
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
