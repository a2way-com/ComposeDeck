
namespace Views {
    /*
     * AppDetailsPage — app details page partial.
     * Always stays in sync with the selected app coming from State.
     */

    [GtkTemplate (ui = "/com/a2way/ComposeDeck/AppDetailsPage.ui")]
    [CCode (cname = "AppDetailsPage")]
    public class AppDetailsPage : Gtk.Box {
        [GtkChild] private unowned Adw.ActionRow pathRow;
        [GtkChild] private unowned Adw.ActionRow envRow;
        [GtkChild] private unowned Gtk.Label envSummary;
        [GtkChild] private unowned Adw.ActionRow projectRow;
        [GtkChild] private unowned Adw.ActionRow statusRow;
        [GtkChild] private unowned Gtk.Label refreshedLabel;
        [GtkChild] private unowned Gtk.Button openButton;
        [GtkChild] private unowned Gtk.Button pathCopyButton;
        [GtkChild] private unowned Gtk.Button composeButton;
        [GtkChild] private unowned Gtk.Button startButton;
        [GtkChild] private unowned Adw.SplitButton stopButton;
        [GtkChild] private unowned Adw.SplitButton restartButton;
        [GtkChild] private unowned Gtk.Button orphanButton;
        [GtkChild] private unowned Gtk.Button allocateButton;
        [GtkChild] private unowned Adw.Spinner actionSpinner;
        [GtkChild] private unowned Gtk.Label shortcutsHeading;
        [GtkChild] private unowned Adw.PreferencesGroup shortcutsGroup;
        [GtkChild] private unowned Adw.PreferencesGroup engineBanner;
        [GtkChild] private unowned Gtk.Button retryButton;
        [GtkChild] private unowned Gtk.Box servicesBox;
        [GtkChild] private unowned Adw.PreferencesGroup progressGroup;
        [GtkChild] private unowned Adw.ActionRow progressTitleRow;
        [GtkChild] private unowned Gtk.ScrolledWindow progressScroll;
        [GtkChild] private unowned Gtk.TextView progressView;
        [GtkChild] private unowned Gtk.Box progressActions;
        [GtkChild] private unowned Gtk.Button progressCopyButton;
        [GtkChild] private unowned Gtk.Button progressDismissButton;

        private Logic.State state;
        private GLib.SimpleActionGroup restartActions;
        private GLib.SimpleActionGroup stopActions;
        private GLib.List<Adw.PreferencesGroup> serviceGroups = new GLib.List<Adw.PreferencesGroup>();
        private GLib.List<Adw.PreferencesRow> shortcutRows = new GLib.List<Adw.PreferencesRow>();
        private Views.ProgressLogHelper progressLog = new Views.ProgressLogHelper();

        public AppDetailsPage () {
            this.state = Logic.Application.getState();
            this.state.changed.connect(this.render);
            this.state.action_log_changed.connect(this.renderProgressLog);
            this.progressLog.bindScroll(this.progressScroll);
            this.openButton.clicked.connect(this.onOpenDirClicked);
            this.pathCopyButton.clicked.connect(this.onPathCopyClicked);
            this.composeButton.clicked.connect(this.onComposeClicked);
            this.envRow.activated.connect(this.onEnvironmentClicked);
            this.startButton.clicked.connect(this.onStartAppClicked);
            this.stopButton.clicked.connect(this.onStopAppClicked);
            this.restartButton.clicked.connect(this.onRestartAppClicked);
            this.orphanButton.clicked.connect(this.onRemoveOrphansClicked);
            this.allocateButton.clicked.connect(this.onAllocatePortsClicked);
            this.retryButton.clicked.connect(this.onRetryClicked);
            this.progressCopyButton.clicked.connect(this.onProgressCopyClicked);
            this.progressDismissButton.clicked.connect(this.onProgressDismissClicked);

            this.setupRestartActions();
            this.setupStopActions();
            this.render();
        }

        private void render () {
            var selected = this.state.selectedApp;
            if (selected == null) {
                this.set_visible(false);
                return;
            }
            this.set_visible(true);

            this.pathRow.set_subtitle(selected.path);
            this.renderEnvironment(selected);

            bool showProject = selected.projectName != "" && selected.projectName != selected.name;
            this.projectRow.set_visible(showProject);
            if (showProject) {
                this.projectRow.set_subtitle(selected.projectName);
            }

            this.renderStatus(selected);
            this.updateActionButtons(selected);
            this.renderProgress(selected);
            this.renderShortcuts(selected);
            this.engineBanner.set_visible(!this.state.engineReachable);
            this.renderServices(selected);
        }

        private void renderStatus (Logic.ComposeApp selected) {
            int runningCount = selected.runningCount;
            int serviceCount = selected.serviceCount;
            string statusText = Logic.AppStatus.labelForCounts(serviceCount, runningCount);
            string dotColor = Logic.AppStatus.dotColorForCounts(serviceCount, runningCount);
            string markup = "<span foreground='%s' size='large'>●</span> %s".printf(dotColor, statusText);
            this.statusRow.set_subtitle(markup);

            this.refreshedLabel.set_text(Logic.AppStatus.freshnessLabel(this.state.lastUpdated));
        }

        private void updateActionButtons (Logic.ComposeApp selected) {
            /*
             * The Stop split stays visible whenever services are declared,
             * not just while containers exist: volumes and images are
             * invisible to discovery, so after a Down the app looks empty
             * but Wipe must stay reachable. compose down on an empty
             * project is a harmless no-op, as is main Stop with nothing
             * running.
             */
            bool busy = this.state.actionInProgress;
            this.startButton.set_visible(!busy && !selected.running);
            this.stopButton.set_visible(!busy && selected.serviceCount > 0);
            this.restartButton.set_visible(!busy && selected.running);
            this.orphanButton.set_visible(!busy && selected.orphanCount > 0);
            this.allocateButton.set_visible(!busy && Logic.PortAllocator.appHasPortVars(selected));

            this.actionSpinner.set_visible(busy);
        }

        private void renderServices (Logic.ComposeApp selected) {
            foreach (var group in this.serviceGroups) {
                this.servicesBox.remove(group);
            }
            this.serviceGroups = new GLib.List<Adw.PreferencesGroup>();

            foreach (var service in selected.services) {
                var section = new Views.AppServiceSection(service, selected, this.get_toplevel_window());
                this.servicesBox.append(section);
                this.serviceGroups.append(section);
            }
        }

        /*
         * Whether this app's progress log should show: global bulk
         * actions always show, single-app actions only for their app.
         */
        private bool progressApplies (Logic.ComposeApp app) {
            if (this.state.actionApp == "") {
                return true;
            }
            return this.state.actionApp == app.name;
        }

        private void renderProgress (Logic.ComposeApp app) {
            bool hasLog = this.state.actionLog != "" || this.state.actionInProgress;
            bool show = hasLog && this.progressApplies(app);
            this.progressGroup.set_visible(show);
            this.progressScroll.set_visible(show);
            this.progressActions.set_visible(show);
            if (!show) {
                return;
            }
            this.renderProgressLog();
        }

        /*
         * Live log text update without rebuilding the service list.
         * Fires on action_log_changed so streaming compose output
         * stays cheap while a pull runs.
         */
        private void renderProgressLog () {
            var selected = this.state.selectedApp;
            if (selected == null) {
                return;
            }
            if (!this.progressApplies(selected)) {
                return;
            }
            if (this.state.actionLog == "" && !this.state.actionInProgress) {
                return;
            }

            string title = this.state.actionTitle != ""
                ? this.state.actionTitle
                : "Working…";
            this.progressTitleRow.set_title(title);
            string summary = this.state.actionInProgress ? "Running…" : "Finished.";
            if (this.state.actionLog != "") {
                int lines = this.state.actionLog.split("\n").length;
                summary = "%d line%s — %s".printf(
                    lines, lines == 1 ? "" : "s",
                    this.state.actionInProgress ? "live" : "finished");
            }
            this.progressTitleRow.set_subtitle(summary);

            string newText = this.state.actionLog != "" ? this.state.actionLog : Views.ProgressLogHelper.PLACEHOLDER;
            this.progressLog.update(this.progressScroll, this.progressView, newText);
            this.progressDismissButton.set_visible(!this.state.actionInProgress);
        }

        private void onProgressCopyClicked () {
            var display = Gdk.Display.get_default();
            var clipboard = display.get_clipboard();
            clipboard.set_text(this.state.actionLog);
        }

        private void onProgressDismissClicked () {
            if (this.state.actionInProgress) {
                return;
            }
            this.state.clearActionLog();
            this.state.changed();
        }

        /*
         * Summarizes the app's .env file next to the Environment row.
         */
        private void renderEnvironment (Logic.ComposeApp app) {
            string summary;
            if (!app.hasEnvFile) {
                summary = "No .env file";
            } else if (app.envVarCount == 0) {
                summary = "Empty";
            } else {
                summary = "%d variable%s".printf(
                    app.envVarCount, app.envVarCount == 1 ? "" : "s");
            }
            this.envSummary.set_text(summary);
        }

        /*
         * Shows every shortcut published for the selected app, with the
         * icon and name from its desktop entry, and makes each one launch.
         */
        private void renderShortcuts (Logic.ComposeApp app) {
            foreach (var row in this.shortcutRows) {
                this.shortcutsGroup.remove(row);
            }
            this.shortcutRows = new GLib.List<Adw.PreferencesRow>();

            var shortcuts = Logic.ShortcutStore.listAppShortcuts(app);
            bool hasShortcuts = shortcuts.length() > 0;
            this.shortcutsHeading.set_visible(hasShortcuts);
            this.shortcutsGroup.set_visible(hasShortcuts);

            foreach (var shortcut in shortcuts) {
                this.appendShortcutRow(app, shortcut);
            }

        }

        private void appendShortcutRow (Logic.ComposeApp app, Logic.AppShortcut shortcut) {
            var row = new Views.ShortcutRow(shortcut);
            row.change_requested.connect(() => {
                var dialog = new Views.ShortcutEditor(app.name, shortcut.port, this.get_toplevel_window());
                dialog.present(this);
            });
            row.open_requested.connect(() => this.launchShortcut(shortcut));
            this.shortcutsGroup.add(row);
            this.shortcutRows.append(row);
        }

        /*
         * Launches the shortcut's desktop entry through the host so
         * app-mode browsers also work from inside the Flatpak sandbox.
         */
        private void launchShortcut (Logic.AppShortcut shortcut) {
            Logic.ComposeDeck.launchShortcut(shortcut);
        }

        private void onOpenDirClicked () {
            var selected = this.state.selectedApp;
            if (selected == null) {
                return;
            }
            Logic.ComposeDeck.openPath(selected.path);
        }

        private void onComposeClicked () {
            var selected = this.state.selectedApp;
            if (selected == null) {
                return;
            }
            Logic.ComposeDeck.openComposeFile(selected.path);
        }

        private void onPathCopyClicked () {
            var selected = this.state.selectedApp;
            if (selected == null) {
                return;
            }
            var display = Gdk.Display.get_default();
            var clipboard = display.get_clipboard();
            clipboard.set_text(selected.path);
        }

        private void onEnvironmentClicked () {
            var selected = this.state.selectedApp;
            if (selected == null) {
                return;
            }
            var dialog = new Views.EnvironmentEditor(selected);
            dialog.present(this);
        }

        private Gtk.Window? get_toplevel_window () {
            var top = this.get_root();
            if (top != null && top is Gtk.Window) {
                return (Gtk.Window) top;
            }
            return null;
        }

        private void onStartAppClicked () {
            var selected = this.state.selectedApp;
            if (selected == null) {
                return;
            }
            Logic.ComposeDeck.startApp(selected);
        }

        private void onStopAppClicked () {
            var selected = this.state.selectedApp;
            if (selected == null) {
                return;
            }
            Logic.ComposeDeck.stopApp(selected);
        }

        private void onRestartAppClicked () {
            var selected = this.state.selectedApp;
            if (selected == null) {
                return;
            }
            Logic.ComposeDeck.restartApp(selected);
        }

        /*
         * Builds the stop menu attached to the Stop split button.
         * The button itself keeps the fast container stop (pause);
         * Down removes containers and networks via compose down,
         * Wipe removes containers, volumes and images via compose wipe.
         */
        private void setupStopActions () {
            this.stopActions = new GLib.SimpleActionGroup();

            var down = new GLib.SimpleAction("down", null);
            down.activate.connect(this.onDownActivated);
            this.stopActions.add_action(down);

            var wipe = new GLib.SimpleAction("wipe", null);
            wipe.activate.connect(this.onWipeActivated);
            this.stopActions.add_action(wipe);

            this.insert_action_group("stop", this.stopActions);
        }

        private void onDownActivated (GLib.Variant? parameter) {
            var selected = this.state.selectedApp;
            if (selected == null) {
                return;
            }
            Logic.ComposeDeck.downApp(selected);
        }

        private void onWipeActivated (GLib.Variant? parameter) {
            var selected = this.state.selectedApp;
            if (selected == null) {
                return;
            }
            var dialog = new Views.WipeDialog(
                selected.name);
            dialog.response.connect((d, response) => {
                if (response == "wipe") {
                    Logic.ComposeDeck.wipeApp(selected);
                }
                d.close();
            });
            dialog.present(this);
        }

        /*
         * Builds the restart menu attached to the Restart split button.
         * The button itself keeps the plain container restart.
         */
        private void setupRestartActions () {
            this.restartActions = new GLib.SimpleActionGroup();

            var recreate = new GLib.SimpleAction("recreate", null);
            recreate.activate.connect(this.onRecreateActivated);
            this.restartActions.add_action(recreate);

            var rebuild = new GLib.SimpleAction("rebuild", null);
            rebuild.activate.connect(this.onRebuildActivated);
            this.restartActions.add_action(rebuild);

            var teardown = new GLib.SimpleAction("teardown", null);
            teardown.activate.connect(this.onTeardownActivated);
            this.restartActions.add_action(teardown);

            this.insert_action_group("restart", this.restartActions);
        }

        private void onRecreateActivated (GLib.Variant? parameter) {
            var selected = this.state.selectedApp;
            if (selected == null) {
                return;
            }
            Logic.ComposeDeck.recreateApp(selected);
        }

        private void onRebuildActivated (GLib.Variant? parameter) {
            var selected = this.state.selectedApp;
            if (selected == null) {
                return;
            }
            Logic.ComposeDeck.rebuildApp(selected);
        }

        private void onTeardownActivated (GLib.Variant? parameter) {
            var selected = this.state.selectedApp;
            if (selected == null) {
                return;
            }
            Logic.ComposeDeck.teardownApp(selected);
        }

        private void onAllocatePortsClicked () {
            var selected = this.state.selectedApp;
            if (selected == null) {
                return;
            }
            Logic.ComposeDeck.allocateAppPorts(selected);
        }

        private void onRemoveOrphansClicked () {
            var selected = this.state.selectedApp;
            if (selected == null) {
                return;
            }

            string names = selected.orphanNamesCsv;
            if (names == "") {
                return;
            }

            var dialog = new Views.OrphansDialog(
                names);
            dialog.response.connect((d, response) => {
                if (response == "remove") {
                    Logic.ComposeDeck.removeOrphans(selected);
                }
                d.close();
            });
            dialog.present(this);
        }

        private void onRetryClicked () {
            Logic.ComposeDeck.discoverApps();
        }
    }
}
