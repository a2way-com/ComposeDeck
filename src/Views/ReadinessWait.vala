namespace Views {
    /*
     * ReadinessWait — the post-compose wait shown in the log panel:
     * ticks a waiting line while an app's published ports are being
     * probed and closes with the outcome.
     */
    internal class ReadinessWait : GLib.Object {
        public delegate void AppendFunc (string line);
        public delegate void RenderFunc ();

        public const uint INTERVAL_MS = 5000;

        private Logic.State state;
        private uint source = 0;
        private uint generation = 0;
        private int64 startedAt = 0;
        private string appName = "";

        public ReadinessWait (Logic.State state) {
            this.state = state;
        }

        /*
         * Keeps the wait in step with the selection and the action:
         * ticks while the app runs untouched and its ports are being
         * probed, closes with the outcome when it stops waiting.
         */
        public void sync (Logic.ComposeApp app, bool actionTouches, AppendFunc append, RenderFunc render) {
            bool waiting = app.running && !actionTouches
                && this.state.readinessFor(app.name) == Logic.State.READINESS_CHECKING;
            if (!waiting) {
                bool wasWaiting = this.source != 0
                    && this.appName == app.name
                    && app.running
                    && !actionTouches;
                if (wasWaiting) {
                    this.finish(app, append, render);
                }
                this.stop();
                return;
            }
            if (this.appName == app.name && this.source != 0) {
                return;
            }
            this.stop();
            this.appName = app.name;
            this.startedAt = GLib.get_monotonic_time();
            uint gen = ++this.generation;
            this.source = GLib.Timeout.add(ReadinessWait.INTERVAL_MS, () => {
                return this.tick(gen, append, render);
            });
        }

        /*
         * Closes a finished wait with its outcome, so the log does not
         * end on the last "waiting" tick.
         */
        private void finish (Logic.ComposeApp app, AppendFunc append, RenderFunc render) {
            int elapsed = (int) ((GLib.get_monotonic_time() - this.startedAt) / 1000000);
            string readiness = this.state.readinessFor(app.name);
            string line;
            if (readiness == Logic.State.READINESS_READY) {
                line = "… %s became reachable (%d s)".printf(app.name, elapsed);
            } else if (readiness == Logic.State.READINESS_PARTIAL) {
                string detail = Logic.EngineReadiness.readinessDetailFor(app.name);
                line = "… %s partly reachable (%d s)%s".printf(app.name, elapsed,
                    detail != "" ? " — " + detail : "");
            } else if (readiness == Logic.State.READINESS_UNREACHABLE) {
                line = "… %s did not become reachable (%d s)".printf(app.name, elapsed);
            } else {
                return;
            }
            append(line);
            render();
        }

        public void stop () {
            this.generation++;
            if (this.source != 0) {
                GLib.Source.remove(this.source);
                this.source = 0;
            }
            this.appName = "";
        }

        private bool tick (uint generation, AppendFunc append, RenderFunc render) {
            if (generation != this.generation) {
                return false;
            }
            var selected = this.state.selectedApp;
            if (selected == null || selected.name != this.appName || !selected.running) {
                this.source = 0;
                return false;
            }
            int elapsed = (int) ((GLib.get_monotonic_time() - this.startedAt) / 1000000);
            string detail = Logic.EngineReadiness.readinessDetailFor(selected.name);
            string suffix = detail != "" ? " — " + detail : "";
            append("… waiting for %s to become reachable (%d s)%s".printf(
                selected.name, elapsed, suffix));
            render();
            return true;
        }
    }
}
