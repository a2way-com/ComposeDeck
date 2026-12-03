using Gtk;
using Adw;
using GLib;
using Gdk;
using Logic;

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
        [GtkChild] private unowned Gtk.Button stopButton;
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
        private List<Adw.PreferencesGroup> serviceGroups = new List<Adw.PreferencesGroup> ();
        private List<Adw.PreferencesRow> shortcutRows = new List<Adw.PreferencesRow> ();

        public AppDetailsPage () {
            this.state = Logic.Application.getState();
            this.state.changed.connect(this.render);
            this.state.action_log_changed.connect(this.renderProgressLog);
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

            this.setupRestartActions ();
            this.render();
        }

        private void render () {
            var selected = this.state.selectedApp;
            if (selected == null) {
                this.set_visible(false);
                return;
            }
            this.set_visible(true);

            pathRow.set_subtitle(selected.path);
            this.renderEnvironment (selected);

            bool showProject = selected.projectName != "" && selected.projectName != selected.name;
            projectRow.set_visible (showProject);
            if (showProject) {
                projectRow.set_subtitle (selected.projectName);
            }

            int runningCount = selected.runningCount;
            int serviceCount = selected.serviceCount;
            string statusText;
            string dotColor;
            if (serviceCount == 0) {
                statusText = "Never started";
                dotColor = "#9E9E9E";
            } else if (runningCount == serviceCount) {
                statusText = "Running";
                dotColor = "#4CAF50";
            } else if (runningCount > 0) {
                statusText = "%d of %d running".printf(runningCount, serviceCount);
                dotColor = "#FFA500";
            } else {
                statusText = "All stopped";
                dotColor = "#F44336";
            }
            string markup = "<span foreground='%s' size='large'>●</span> %s".printf(dotColor, statusText);
            statusRow.set_subtitle(markup);

            if (this.state.lastUpdated == 0) {
                this.refreshedLabel.set_text ("");
            } else {
                int64 now = GLib.get_monotonic_time() / 1000 / 1000;
                int64 age = now - this.state.lastUpdated;
                if (age <= 1) {
                    this.refreshedLabel.set_text ("Updated just now");
                } else if (age < 60) {
                    this.refreshedLabel.set_text ("Updated %d s ago".printf ((int) age));
                } else {
                    this.refreshedLabel.set_text ("Updated %d min ago".printf ((int) (age / 60)));
                }
            }

            bool busy = this.state.actionInProgress;
            this.startButton.set_visible(!busy && !selected.running);
            this.stopButton.set_visible(!busy && selected.running);
            this.restartButton.set_visible(!busy && selected.running);
            this.orphanButton.set_visible(!busy && selected.orphanCount > 0);
            this.allocateButton.set_visible(!busy && Logic.ComposeDeck.appHasPortVars(selected));

            if (busy) {
                this.actionSpinner.set_visible(true);
            } else {
                this.actionSpinner.set_visible(false);
            }

            this.renderProgress (selected);
            this.renderShortcuts (selected);
            this.engineBanner.set_visible(!this.state.engineReachable);

            foreach (var group in this.serviceGroups) {
                this.servicesBox.remove(group);
            }
            this.serviceGroups = new List<Adw.PreferencesGroup> ();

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
            if (this.state.actionApp == "") return true;
            return this.state.actionApp == app.name;
        }

        private void renderProgress (Logic.ComposeApp app) {
            bool hasLog = this.state.actionLog != "" || this.state.actionInProgress;
            bool show = hasLog && this.progressApplies (app);
            this.progressGroup.set_visible (show);
            this.progressScroll.set_visible (show);
            this.progressActions.set_visible (show);
            if (!show) return;
            this.renderProgressLog ();
        }

        /*
         * Live log text update without rebuilding the service list.
         * Fires on action_log_changed so streaming compose output
         * stays cheap while a pull runs.
         */
        private void renderProgressLog () {
            var selected = this.state.selectedApp;
            if (selected == null) return;
            if (!this.progressApplies (selected)) return;
            if (this.state.actionLog == "" && !this.state.actionInProgress) return;

            string title = this.state.actionTitle != ""
                ? this.state.actionTitle
                : "Working…";
            this.progressTitleRow.set_title (title);
            string summary = this.state.actionInProgress ? "Running…" : "Finished.";
            if (this.state.actionLog != "") {
                int lines = this.state.actionLog.split ("\n").length;
                summary = "%d line%s — %s".printf (
                    lines, lines == 1 ? "" : "s",
                    this.state.actionInProgress ? "live" : "finished");
            }
            this.progressTitleRow.set_subtitle (summary);

            this.progressView.get_buffer ().set_text (
                this.state.actionLog != "" ? this.state.actionLog : "Starting…", -1);
            this.scrollProgressToEnd ();
            this.progressDismissButton.set_visible (!this.state.actionInProgress);
        }

        private void scrollProgressToEnd () {
            var buffer = this.progressView.get_buffer ();
            Gtk.TextIter end;
            buffer.get_end_iter (out end);
            var mark = buffer.create_mark (null, end, false);
            this.progressView.scroll_to_mark (mark, 0.0, true, 0.0, 1.0);
        }

        private void onProgressCopyClicked () {
            var display = Gdk.Display.get_default ();
            var clipboard = display.get_clipboard ();
            clipboard.set_text (this.state.actionLog);
        }

        private void onProgressDismissClicked () {
            if (this.state.actionInProgress) return;
            this.state.clearActionLog ();
            this.state.changed ();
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
                summary = "%d variable%s".printf (
                    app.envVarCount, app.envVarCount == 1 ? "" : "s");
            }
            this.envSummary.set_text (summary);
        }

        /*
         * Shows every shortcut published for the selected app, with the
         * icon and name from its desktop entry, and makes each one launch.
         */
        private void renderShortcuts (Logic.ComposeApp app) {
            foreach (var row in this.shortcutRows) {
                this.shortcutsGroup.remove(row);
            }
            this.shortcutRows = new List<Adw.PreferencesRow>();

            var shortcuts = Logic.ComposeDeck.listAppShortcuts(app);
            bool hasShortcuts = shortcuts.length() > 0;
            this.shortcutsHeading.set_visible(hasShortcuts);
            this.shortcutsGroup.set_visible(hasShortcuts);

            foreach (var shortcut in shortcuts) {
                var row = new Views.ShortcutRow(shortcut);
                row.change_requested.connect(() => {
                    var dialog = new Views.ShortcutEditor(app.name, shortcut.port, this.get_toplevel_window());
                    dialog.present();
                });
                row.open_requested.connect(() => this.launchShortcut(shortcut));
                this.shortcutsGroup.add(row);
                this.shortcutRows.append(row);
            }

        }

        /*
         * Launches the shortcut's desktop entry through the host so
         * app-mode browsers also work from inside the Flatpak sandbox.
         */
        private void launchShortcut (Logic.AppShortcut shortcut) {
            string[] argv = { "flatpak-spawn", "--host", "gio", "launch", shortcut.path };
            try {
                var process = new GLib.Subprocess.newv(argv,
                    GLib.SubprocessFlags.STDOUT_SILENCE | GLib.SubprocessFlags.STDERR_SILENCE);
                if (process.wait_check(null)) return;
            } catch (Error e) {
                // Fall back to opening the URL directly.
            }

            if (shortcut.url == "") {
                var state = Logic.Application.getState();
                state.actionError = "Could not open shortcut.";
                state.changed();
                return;
            }

            try {
                GLib.AppInfo.launch_default_for_uri(shortcut.url, null);
            } catch (Error e) {
                var state = Logic.Application.getState();
                state.actionError = "Could not open %s".printf(shortcut.url);
                state.changed();
            }
        }

        private void onOpenDirClicked () {
            var selected = this.state.selectedApp;
            if (selected == null) return;
            try {
                var file = GLib.File.new_for_path(selected.path);
                GLib.AppInfo.launch_default_for_uri(file.get_uri(), null);
            } catch (Error e) {
                // Ignore; file manager may be unavailable in sandbox.
            }
        }

        private void onComposeClicked () {
            var selected = this.state.selectedApp;
            if (selected == null) return;
            string[] composeFiles = {
                "compose.yaml", "compose.yml",
                "docker-compose.yaml", "docker-compose.yml"
            };
            foreach (var fname in composeFiles) {
                var f = GLib.File.new_for_path(selected.path + "/" + fname);
                if (f.query_exists()) {
                    try {
                        GLib.AppInfo.launch_default_for_uri(f.get_uri(), null);
                    } catch (Error e) {
                        // Ignore.
                    }
                    break;
                }
            }
        }

        private void onPathCopyClicked () {
            var selected = this.state.selectedApp;
            if (selected == null) return;
            var display = Gdk.Display.get_default ();
            var clipboard = display.get_clipboard ();
            clipboard.set_text (selected.path);
        }

        private void onEnvironmentClicked () {
            var selected = this.state.selectedApp;
            if (selected == null) return;
            var dialog = new Views.EnvironmentEditor (selected);
            dialog.present (this.get_toplevel_window ());
        }

        private Gtk.Window? get_toplevel_window () {
            var top = this.get_root ();
            if (top != null && top is Gtk.Window) {
                return (Gtk.Window) top;
            }
            return null;
        }

        private void onStartAppClicked () {
            var selected = this.state.selectedApp;
            if (selected == null) return;
            Logic.ComposeDeck.startApp(selected);
        }

        private void onStopAppClicked () {
            var selected = this.state.selectedApp;
            if (selected == null) return;
            Logic.ComposeDeck.stopApp(selected);
        }

        private void onRestartAppClicked () {
            var selected = this.state.selectedApp;
            if (selected == null) return;
            Logic.ComposeDeck.restartApp(selected);
        }

        /*
         * Builds the restart menu attached to the Restart split button.
         * The button itself keeps the plain container restart.
         */
        private void setupRestartActions () {
            this.restartActions = new GLib.SimpleActionGroup ();

            var recreate = new GLib.SimpleAction ("recreate", null);
            recreate.activate.connect (this.onRecreateActivated);
            this.restartActions.add_action (recreate);

            var rebuild = new GLib.SimpleAction ("rebuild", null);
            rebuild.activate.connect (this.onRebuildActivated);
            this.restartActions.add_action (rebuild);

            var teardown = new GLib.SimpleAction ("teardown", null);
            teardown.activate.connect (this.onTeardownActivated);
            this.restartActions.add_action (teardown);

            this.insert_action_group ("restart", this.restartActions);
        }

        private void onRecreateActivated (GLib.Variant? parameter) {
            var selected = this.state.selectedApp;
            if (selected == null) return;
            Logic.ComposeDeck.recreateApp (selected);
        }

        private void onRebuildActivated (GLib.Variant? parameter) {
            var selected = this.state.selectedApp;
            if (selected == null) return;
            Logic.ComposeDeck.rebuildApp (selected);
        }

        private void onTeardownActivated (GLib.Variant? parameter) {
            var selected = this.state.selectedApp;
            if (selected == null) return;
            Logic.ComposeDeck.teardownApp (selected);
        }

        private void onAllocatePortsClicked () {
            var selected = this.state.selectedApp;
            if (selected == null) return;
            Logic.ComposeDeck.allocateAppPorts (selected);
        }

        private void onRemoveOrphansClicked () {
            var selected = this.state.selectedApp;
            if (selected == null) return;

            var names = new StringBuilder ();
            foreach (var service in selected.services) {
                if (!service.orphan) continue;
                if (names.len > 0) names.append (", ");
                names.append (service.name);
            }
            if (names.len == 0) return;

            var dialog = new Views.OrphansDialog (
                names.str,
                this.get_toplevel_window ());
            dialog.response.connect ((d, response) => {
                if (response == "remove") {
                    Logic.ComposeDeck.removeOrphans (selected);
                }
                d.close ();
            });
            dialog.present ();
        }

        private void onRetryClicked () {
            Logic.ComposeDeck.discoverApps();
        }
    }
}
