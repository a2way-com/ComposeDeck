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
                this.stick =
                    adj.get_value() >= adj.get_upper() - adj.get_page_size() - ProgressLogHelper.BOTTOM_THRESHOLD;
            });
            /*
             * New lines and resizes change the adjustment's upper after
             * the value was set. Re-pin while following, otherwise the
             * last line can stay half-clipped until the next update.
             */
            scroll.get_vadjustment().changed.connect(() => {
                if (!this.stick || this.adjusting) {
                    return;
                }
                var adj = scroll.get_vadjustment();
                double bottom = double.max(adj.get_upper() - adj.get_page_size(), 0);
                if (adj.get_value() == bottom) {
                    return;
                }
                this.adjusting = true;
                adj.set_value(bottom);
                this.adjusting = false;
            });
        }

        /*
         * Syncs the TextView with the latest log text: appends when the
         * new text extends the old one, otherwise replaces. Keeps the
         * view pinned to the bottom while the user is parked there.
         */
        public void update (Gtk.ScrolledWindow scroll, Gtk.TextView view, string newText) {
            var buffer = view.get_buffer();
            string current = this.currentLogText(buffer);
            if (current == newText) {
                return;
            }
            bool fresh = current == "" || current == ProgressLogHelper.PLACEHOLDER ||
                (newText.length < current.length && !newText.has_prefix(current));
            if (fresh) {
                this.stick = true;
            }
            this.adjusting = true;
            if (current != "" && newText.has_prefix(current)) {
                this.appendLogTail(buffer, current, newText);
            } else {
                buffer.set_text(newText, -1);
            }
            if (this.stick) {
                this.scrollLogToEnd(buffer, view);
            }
            this.adjusting = false;
            this.restoreScrollPosition(scroll, buffer, view);
        }

        /*
         * Reads the log view's current text.
         */
        private string currentLogText (Gtk.TextBuffer buffer) {
            Gtk.TextIter startIter;
            Gtk.TextIter endIter;
            buffer.get_start_iter(out startIter);
            buffer.get_end_iter(out endIter);
            return buffer.get_text(startIter, endIter, false);
        }

        /*
         * Appends only the new tail when the text grew in place.
         */
        private void appendLogTail (Gtk.TextBuffer buffer, string current, string newText) {
            Gtk.TextIter end;
            buffer.get_end_iter(out end);
            buffer.insert(ref end, newText.substring(current.length), -1);
        }

        /*
         * Scrolls the log view to its end.
         */
        private void scrollLogToEnd (Gtk.TextBuffer buffer, Gtk.TextView view) {
            Gtk.TextIter e;
            buffer.get_end_iter(out e);
            view.scroll_to_iter(e, 0.0, true, 0.0, 1.0);
        }

        /*
         * Restores the scroll position after the text change: pinned
         * to the bottom when the view sticks, or back where the user
         * parked it. Runs idle so the new extents exist already.
         */
        private void restoreScrollPosition (Gtk.ScrolledWindow scroll, Gtk.TextBuffer buffer, Gtk.TextView view) {
            bool stick = this.stick;
            double restore = scroll.get_vadjustment().get_value();
            GLib.Idle.add(() => {
                this.adjusting = true;
                var a = scroll.get_vadjustment();
                if (stick) {
                    this.scrollLogToEnd(buffer, view);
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
