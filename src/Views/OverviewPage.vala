using Logic;

namespace Views {
    /*
     * OverviewPage — dashboard: aggregate stats + app cards grid.
     */
    [GtkTemplate (ui = "/com/a2way/ComposeDeck/OverviewPage.ui")]
    [CCode (cname = "OverviewPage")]
    public class OverviewPage : Gtk.Box {
        [GtkChild] private unowned Adw.Banner engineBanner;
        [GtkChild] private unowned Gtk.Label updatedLabel;
        [GtkChild] private unowned Gtk.Button refreshButton;
        [GtkChild] private unowned Gtk.Label totalValue;
        [GtkChild] private unowned Gtk.Label runningValue;
        [GtkChild] private unowned Gtk.Label stoppedValue;
        [GtkChild] private unowned Gtk.Label partialValue;
        [GtkChild] private unowned Gtk.Button startAllButton;
        [GtkChild] private unowned Adw.SplitButton stopAllButton;
        [GtkChild] private unowned Gtk.Button restartAllButton;
        [GtkChild] private unowned Adw.Spinner bulkSpinner;
        [GtkChild] private unowned Gtk.ToggleButton allFilter;
        [GtkChild] private unowned Gtk.ToggleButton runningFilter;
        [GtkChild] private unowned Gtk.ToggleButton partialFilter;
        [GtkChild] private unowned Gtk.ToggleButton stoppedFilter;
        [GtkChild] private unowned Gtk.ToggleButton pinnedFilter;
        [GtkChild] private unowned Gtk.Stack contentStack;
        [GtkChild] private unowned Gtk.FlowBox flowBox;
        [GtkChild] private unowned Gtk.Box emptyState;
        [GtkChild] private unowned Gtk.Label emptyTitle;
        [GtkChild] private unowned Gtk.Label emptyHint;
        [GtkChild] private unowned Gtk.Box progressBox;
        [GtkChild] private unowned Gtk.Label progressTitle;
        [GtkChild] private unowned Gtk.ScrolledWindow progressScroll;
        [GtkChild] private unowned Gtk.TextView progressView;
        [GtkChild] private unowned Gtk.Button progressCopyButton;
        [GtkChild] private unowned Gtk.Button progressDismissButton;

        private Logic.State state;
        private GLib.List<Views.OverviewCard> cards = new GLib.List<Views.OverviewCard>();
        private string activeFilter = "all";
        private Views.ProgressLogHelper progressLog = new Views.ProgressLogHelper();

        public OverviewPage () {
            this.state = Logic.Application.getState();
            this.state.changed.connect(this.render);
            this.state.actionLogChanged.connect(this.renderProgressLog);
            this.progressLog.bindScroll(this.progressScroll);
            this.startAllButton.clicked.connect(this.onStartAllClicked);
            this.stopAllButton.clicked.connect(this.onStopAllClicked);
            this.restartAllButton.clicked.connect(this.onRestartAllClicked);
            this.setupStopAllActions();
            this.progressCopyButton.clicked.connect(this.onProgressCopyClicked);
            this.progressDismissButton.clicked.connect(this.onProgressDismissClicked);
            this.engineBanner.button_clicked.connect(() => Logic.ComposeDeck.discoverApps());
            this.refreshButton.clicked.connect(() => Logic.ComposeDeck.discoverApps());
            this.allFilter.toggled.connect(() => this.setFilter("all", this.allFilter.get_active()));
            this.runningFilter.toggled.connect(() => this.setFilter("running", this.runningFilter.get_active()));
            this.partialFilter.toggled.connect(() => this.setFilter("partial", this.partialFilter.get_active()));
            this.stoppedFilter.toggled.connect(() => this.setFilter("stopped", this.stoppedFilter.get_active()));
            this.pinnedFilter.toggled.connect(() => this.setFilter("pinned", this.pinnedFilter.get_active()));

            var nav = new Gtk.EventControllerKey();
            nav.key_pressed.connect(this.onKeyPressed);
            this.add_controller(nav);

            this.render();
        }

        private bool onKeyPressed (uint keyval, uint keycode, Gdk.ModifierType mods) {
            int idx = this.focusedCardIndex();
            if (idx < 0) {
                return false;
            }
            int columns = this.estimateColumns();
            int next;
            if (!this.arrowTarget(keyval, idx, columns, out next)) {
                return false;
            }
            if (next < 0 || next >= (int) this.cards.length()) {
                return false;
            }
            this.cards.nth_data(next).grab_focus();
            return true;
        }

        /*
         * Finds the focused card, or -1 when no card has focus.
         */
        private int focusedCardIndex () {
            if (this.cards.length() == 0) {
                return -1;
            }
            int idx = -1;
            int i = 0;
            foreach (var card in this.cards) {
                if (card.has_focus) {
                    idx = i;
                    break;
                }
                i++;
            }
            return idx;
        }

        /*
         * Maps an arrow key to its target card, or false for any
         * other key.
         */
        private bool arrowTarget (uint keyval, int idx, int columns, out int next) {
            next = idx;
            switch (keyval) {
                case Gdk.Key.Left:
                    next = idx - 1;
                    break;
                case Gdk.Key.Right:
                    next = idx + 1;
                    break;
                case Gdk.Key.Up:
                    next = idx - columns;
                    break;
                case Gdk.Key.Down:
                    next = idx + columns;
                    break;
                default:
                    return false;
            }
            return true;
        }

        private const int CARD_WIDTH = 280;
        private const int CARD_GAP = 16;

        private int estimateColumns () {
            int count = (int) this.cards.length();
            if (count == 0) {
                return 1;
            }
            int width = this.flowBox.get_width();
            int columns = width / (OverviewPage.CARD_WIDTH + OverviewPage.CARD_GAP);
            if (columns < 1) {
                columns = 1;
            }
            if (columns > count) {
                columns = count;
            }
            return columns;
        }

        private void setFilter (string filter, bool active) {
            if (!active) {
                return;
            }
            this.activeFilter = filter;
            this.rebuildCards();
        }

        private void render () {
            this.engineBanner.set_revealed(!this.state.engineReachable);
            bool hasPinned = this.state.pinnedApps.length() > 0;
            this.pinnedFilter.set_visible(hasPinned);
            if (!hasPinned && this.activeFilter == "pinned") {
                this.allFilter.set_active(true);
            }
            this.updateFreshness();
            this.updateStats();
            this.updateBulkButtons();
            this.renderProgress();
            this.rebuildCards();
            this.set_visible(this.state.selectedApp == null);
        }

        private void updateFreshness () {
            this.updatedLabel.set_text(Logic.AppStatus.freshnessLabel(this.state.lastUpdated));
        }

        private void updateStats () {
            int total = 0;
            int runningCount = 0;
            int stoppedCount = 0;
            int partialCount = 0;
            foreach (var app in this.state.apps) {
                total++;
                int rank = Logic.AppStatus.rankForCounts(app.serviceCount, app.runningCount);
                if (rank == 0) {
                    runningCount++;
                } else if (rank == 1) {
                    partialCount++;
                } else {
                    stoppedCount++;
                }
            }
            this.totalValue.set_text(total.to_string());
            this.runningValue.set_markup("<span foreground='%s'><b>%d</b></span>".printf(Logic.AppStatus.RUNNING,
                runningCount));
            this.stoppedValue.set_markup("<span foreground='%s'><b>%d</b></span>".printf(Logic.AppStatus.STOPPED,
                stoppedCount));
            this.partialValue.set_markup("<span foreground='%s'><b>%d</b></span>".printf(Logic.AppStatus.PARTIAL,
                partialCount));
        }

        private void updateBulkButtons () {
            bool hasStopped = false;
            bool hasContainers = false;
            foreach (var app in this.state.apps) {
                if (app.serviceCount > 0 && app.runningCount < app.serviceCount) {
                    hasStopped = true;
                }
                if (!hasContainers && app.hasContainers) {
                    hasContainers = true;
                }
            }
            bool reachable = this.state.engineReachable;
            this.startAllButton.set_visible(!this.state.actionInProgress && reachable && hasStopped);
            this.stopAllButton.set_visible(!this.state.actionInProgress && reachable && hasContainers);
            this.restartAllButton.set_visible(!this.state.actionInProgress && reachable &&
                this.state.apps.length() > 0);
            this.bulkSpinner.set_visible(this.state.actionInProgress);
        }

        private void renderProgress () {
            bool hasLog = this.state.actionLog != "" || this.state.actionInProgress;
            this.progressBox.set_visible(hasLog);
            if (!hasLog) {
                return;
            }
            this.renderProgressLog();
        }

        private void renderProgressLog () {
            if (this.state.actionLog == "" && !this.state.actionInProgress) {
                return;
            }
            string title = this.state.actionTitle != ""
                ? this.state.actionTitle
                : "Working…";
            string stateWord = this.state.actionInProgress ? "live" : "finished";
            int lines = this.state.actionLog != ""
                ? this.state.actionLog.split("\n").length
                : 0;
            if (lines > 0) {
                this.progressTitle.set_text("%s — %d line%s (%s)".printf(
                    title, lines, lines == 1 ? "" : "s", stateWord));
            } else {
                this.progressTitle.set_text(title);
            }
            string newText = this.state.actionLog != "" ? this.state.actionLog : Views.ProgressLogHelper.PLACEHOLDER;
            this.progressLog.update(this.progressScroll, this.progressView, newText);
            this.progressDismissButton.set_visible(!this.state.actionInProgress);
        }

        private void onProgressCopyClicked () {
            var display = Gdk.Display.get_default();
            display.get_clipboard().set_text(this.state.actionLog);
        }

        private void onProgressDismissClicked () {
            if (this.state.actionInProgress) {
                return;
            }
            this.state.clearActionLog();
            this.state.changed();
        }

        private void rebuildCards () {
            this.clearCards();

            if (this.state.apps.length() == 0) {
                this.emptyTitle.set_text("No apps found");
                this.emptyHint.set_text("No compose projects found in:\n%s\nEach app must be a direct subfolder with a compose file.\nChange the folder in Settings (hamburger menu).".printf(
                    this.state.appsDir));
                this.contentStack.set_visible_child(this.emptyState);
                return;
            }

            var ordered = this.orderedMatchingApps();
            if (ordered.length() == 0) {
                this.emptyTitle.set_text("No matching apps");
                this.emptyHint.set_text("Try a different filter.");
                this.contentStack.set_visible_child(this.emptyState);
                return;
            }

            this.contentStack.set_visible_child(this.flowBox);

            foreach (var app in ordered) {
                this.appendCard(app);
            }
        }

        private void clearCards () {
            // Remove all existing children from flowBox
            var child = this.flowBox.get_first_child();
            while (child != null) {
                var next = child.get_next_sibling();
                this.flowBox.remove(child);
                child = next;
            }
            this.cards = new GLib.List<Views.OverviewCard>();
        }

        /*
         * Apps passing the active filter, status-ranked then named,
         * with pinned apps first when enabled.
         */
        private GLib.List<ComposeApp> orderedMatchingApps () {
            var matching = new GLib.List<ComposeApp>();
            foreach (var app in this.state.apps) {
                if (this.matchesFilter(app)) {
                    matching.append(app);
                }
            }
            matching.sort((a, b) => {
                return OverviewPage.compareApps(a, b);
            });
            // Pinned apps first when enabled, preserving the order above.
            return this.orderPinnedFirst(matching);
        }

        /*
         * Ranks apps for the overview: health rank first, then name.
         * Static so it can serve as a sort comparator.
         */
        private static int compareApps (ComposeApp a, ComposeApp b) {
            int ra = Logic.AppStatus.rankForCounts(a.serviceCount, a.runningCount);
            int rb = Logic.AppStatus.rankForCounts(b.serviceCount, b.runningCount);
            if (ra != rb) {
                return ra - rb;
            }
            if (a.name < b.name) {
                return -1;
            }
            if (a.name > b.name) {
                return 1;
            }
            return 0;
        }

        /*
         * Moves pinned apps first when enabled, preserving the ranked
         * order inside each group.
         */
        private GLib.List<ComposeApp> orderPinnedFirst (GLib.List<ComposeApp> matching) {
            var ordered = new GLib.List<ComposeApp>();
            if (!this.state.pinnedFirst) {
                foreach (var app in matching) {
                    ordered.append(app);
                }
                return ordered;
            }
            foreach (var app in matching) {
                if (this.state.isPinned(app.name)) {
                    ordered.append(app);
                }
            }
            foreach (var app in matching) {
                if (!this.state.isPinned(app.name)) {
                    ordered.append(app);
                }
            }
            return ordered;
        }

        private void appendCard (ComposeApp app) {
            var card = new Views.OverviewCard(app);
            this.wireCardSelection(card, app);
            this.setCardAccessibilitySummary(card, app);
            this.wireCardActivation(card, app);
            this.flowBox.append(card);
            this.cards.append(card);
        }

        /*
         * Clicking a card selects its app.
         */
        private void wireCardSelection (Views.OverviewCard card, ComposeApp app) {
            // Add click gesture to select app
            var click = new Gtk.GestureClick();
            click.released.connect((n, x, y) => {
                this.state.selectedApp = app;
                this.state.changed();
            });
            card.add_controller(click);
            card.set_cursor_from_name("pointer");
        }

        /*
         * Exposes the card summary to assistive tech.
         */
        private void setCardAccessibilitySummary (Views.OverviewCard card, ComposeApp app) {
            string status = Logic.AppStatus.rankLabelForCounts(app.serviceCount, app.runningCount);
            string summary = "%s, %s, %d service%s".printf(
                app.name,
                status,
                app.serviceCount,
                app.serviceCount == 1 ? "" : "s");
            var props = new Gtk.AccessibleProperty[] { Gtk.AccessibleProperty.LABEL };
            var values = new GLib.Value[1];
            values[0] = GLib.Value(typeof (string));
            values[0].set_string(summary);
            card.update_property_value(props, values);
        }

        /*
         * Keyboard: focusable cards, Enter/Space opens details.
         */
        private void wireCardActivation (Views.OverviewCard card, ComposeApp app) {
            card.set_focusable(true);
            card.set_focus_on_click(true);
            var key = new Gtk.EventControllerKey();
            key.key_pressed.connect((keyval, keycode, mods) => {
                if (keyval == Gdk.Key.Return || keyval == Gdk.Key.KP_Enter || keyval == Gdk.Key.space) {
                    this.state.selectedApp = app;
                    this.state.changed();
                    return true;
                }
                return false;
            });
            card.add_controller(key);
        }

        private bool matchesFilter (ComposeApp app) {
            switch (this.activeFilter) {
                case "running":
                    return app.serviceCount > 0 && app.runningCount == app.serviceCount;
                case "partial":
                    return app.serviceCount > 0 && app.runningCount > 0 && app.runningCount < app.serviceCount;
                case "stopped":
                    return app.runningCount == 0;
                case "pinned":
                    return this.state.isPinned(app.name);
                default:
                    return true;
            }
        }

        private void onStartAllClicked () {
            Logic.ComposeDeck.startAllApps();
        }

        private void onStopAllClicked () {
            Logic.ComposeDeck.stopAllApps();
        }

        private void setupStopAllActions () {
            var actions = new GLib.SimpleActionGroup();
            var down = new GLib.SimpleAction("down", null);
            down.activate.connect(() => {
                Logic.ComposeDeck.downAllApps();
            });
            actions.add_action(down);
            this.insert_action_group("stopall", actions);
        }

        private void onRestartAllClicked () {
            Logic.ComposeDeck.restartAllApps();
        }
    }
}
