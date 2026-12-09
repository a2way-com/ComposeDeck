namespace Views {
    /*
     * ProgressLogHelper — sticky tail-follow for the live action log.
     * Previously copied verbatim between AppDetailsPage and OverviewPage:
     * same fields, same renderProgressLog body, same 8px threshold and
     * same "Starting…" sentinel.
     */
    public class ProgressLogHelper : GLib.Object {
        public const double BOTTOM_THRESHOLD = 8.0;
        public const string PLACEHOLDER = "Starting…";

        private bool stick = true;
        private bool adjusting = false;

        public void reset () {
            this.stick = true;
            this.adjusting = false;
        }

        public void bindScroll (Gtk.ScrolledWindow scroll) {
            scroll.get_vadjustment().value_changed.connect(() => {
                if (this.adjusting) {
                    return;
                }
                var adj = scroll.get_vadjustment();
                this.stick = adj.get_value() >= adj.get_upper() - adj.get_page_size() - ProgressLogHelper.BOTTOM_THRESHOLD;
            });
        }

        /*
         * Syncs the TextView with the latest log text: appends when the
         * new text extends the old one, otherwise replaces. Keeps the
         * view pinned to the bottom while the user is parked there.
         */
        public void update (Gtk.ScrolledWindow scroll, Gtk.TextView view, string newText) {
            var buffer = view.get_buffer();
            Gtk.TextIter startIter, endIter;
            buffer.get_start_iter(out startIter);
            buffer.get_end_iter(out endIter);
            string current = buffer.get_text(startIter, endIter, false);
            if (current == newText) {
                return;
            }

            bool fresh = current == "" || current == ProgressLogHelper.PLACEHOLDER ||
                (newText.length < current.length && !newText.has_prefix(current));
            if (fresh) {
                this.stick = true;
            }
            bool canAppend = current != "" && newText.has_prefix(current);
            this.adjusting = true;
            if (canAppend) {
                Gtk.TextIter end;
                buffer.get_end_iter(out end);
                buffer.insert(ref end, newText.substring(current.length), -1);
            } else {
                buffer.set_text(newText, -1);
            }
            if (this.stick) {
                Gtk.TextIter e;
                buffer.get_end_iter(out e);
                view.scroll_to_iter(e, 0.0, true, 0.0, 1.0);
            }
            this.adjusting = false;
            bool stick = this.stick;
            double restore = scroll.get_vadjustment().get_value();
            GLib.Idle.add(() => {
                this.adjusting = true;
                var a = scroll.get_vadjustment();
                if (stick) {
                    Gtk.TextIter e2;
                    buffer.get_end_iter(out e2);
                    view.scroll_to_iter(e2, 0.0, true, 0.0, 1.0);
                    a.set_value(double.max(a.get_upper() - a.get_page_size(), 0));
                } else {
                    double maxPos = double.max(a.get_upper() - a.get_page_size(), 0);
                    a.set_value(double.min(restore, maxPos));
                }
                this.adjusting = false;
                return GLib.Source.REMOVE;
            });
        }
    }
}
