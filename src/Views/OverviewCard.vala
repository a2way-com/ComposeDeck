using Logic;

namespace Views {
    /*
     * OverviewCard — dashboard card for a single Compose app.
     */
    [GtkTemplate (ui = "/com/a2way/ComposeDeck/OverviewCard.ui")]
    [CCode (cname = "OverviewCard")]
    public class OverviewCard : Gtk.Frame {
        [GtkChild] private unowned Gtk.Label indicator;
        [GtkChild] private unowned Gtk.Label nameLabel;
        [GtkChild] private unowned Gtk.Label statusLabel;
        [GtkChild] private unowned Gtk.Label serviceLabel;
        [GtkChild] private unowned Gtk.Button startButton;
        [GtkChild] private unowned Adw.SplitButton stopButton;
        [GtkChild] private unowned Gtk.Button restartButton;
        [GtkChild] private unowned Gtk.ToggleButton pinButton;

        public ComposeApp app { get; set; }

        public OverviewCard (ComposeApp app) {
            this.app = app;
            this.setupActions();
            this.render();
        }

        /*
         * One-time wiring: action groups and button signals. render()
         * only refreshes labels and visibility, so repeated renders
         * never double-connect signals.
         */
        private void setupActions () {
            this.setupStopMenu();
            this.wireCardButtons();
        }

        /*
         * Builds the stop split-button menu: down removes
         * containers, wipe asks first since volumes are at stake.
         */
        private void setupStopMenu () {
            var stopActions = new GLib.SimpleActionGroup();
            var down = new GLib.SimpleAction("down", null);
            down.activate.connect(() => {
                Logic.ComposeDeck.downApp(this.app);
            });
            stopActions.add_action(down);
            var wipe = new GLib.SimpleAction("wipe", null);
            wipe.activate.connect(() => {
                var dialog = new Views.WipeDialog(this.app.name);
                dialog.response.connect((d, response) => {
                    if (response == "wipe") {
                        Logic.ComposeDeck.wipeApp(this.app);
                    }
                    d.close();
                });
                dialog.present(this);
            });
            stopActions.add_action(wipe);
            this.insert_action_group("stop", stopActions);
        }

        /*
         * Wires the card's action buttons and the pin toggle.
         */
        private void wireCardButtons () {
            this.startButton.clicked.connect(() => {
                Logic.ComposeDeck.startApp(this.app);
            });
            this.stopButton.clicked.connect(() => {
                Logic.ComposeDeck.stopApp(this.app);
            });
            this.restartButton.clicked.connect(() => {
                Logic.ComposeDeck.restartApp(this.app);
            });
            this.pinButton.toggled.connect(() => {
                Logic.Application.getState().togglePin(this.app.name);
                Logic.Application.getState().changed();
            });
        }

        private void render () {
            string actionLabel = Logic.Application.getState().statusFor(this.app.name);
            string readiness = Logic.Application.getState().readinessFor(this.app.name);
            string dotColor = Logic.AppStatus.dotColorForApp(this.app, actionLabel, readiness);
            this.indicator.set_markup("<span foreground='%s' size='large'>●</span>".printf(dotColor));

            this.nameLabel.set_text(this.app.name);

            string statusText = Logic.AppStatus.labelForApp(this.app, actionLabel, readiness);
            this.statusLabel.set_text(statusText);

            int totalServices = this.app.serviceCount;
            this.serviceLabel.set_text("%d service%s".printf(totalServices, totalServices == 1 ? "" : "s"));

            bool busy = Logic.Application.getState().actionInProgress;
            this.startButton.set_visible(!busy && !this.app.running);
            this.stopButton.set_visible(!busy && this.app.serviceCount > 0);
            this.restartButton.set_visible(!busy && this.app.running);

            this.pinButton.set_active(Logic.Application.getState().isPinned(this.app.name));
        }
    }
}
