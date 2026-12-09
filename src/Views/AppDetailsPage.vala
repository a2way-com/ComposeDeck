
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
        private const int APP_LOG_MAX_CHARS = 20000;
        private const uint READINESS_WAIT_INTERVAL_MS = 5000;
        private GLib.List<Logic.LogTail> logTails = new GLib.List<Logic.LogTail>();
        private string followedApp = "";
        private string appLog = "";
        private uint readinessWaitSource = 0;
        private uint readinessWaitGeneration = 0;
        private int64 readinessWaitStart = 0;
        private string readinessWaitApp = "";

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
                this.stopLogFollower();
                this.stopReadinessWait();
                this.followedApp = "";
                this.appLog = "";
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
            this.syncAppLog(selected);
            this.syncReadinessWait(selected);
            this.renderProgress(selected);
            this.renderShortcuts(selected);
            this.engineBanner.set_visible(!this.state.engineReachable);
            this.renderServices(selected);
        }

        private void renderStatus (Logic.ComposeApp selected) {
            string actionLabel = this.state.statusFor(selected.name);
            string readiness = this.state.readinessFor(selected.name);
            string statusText = Logic.AppStatus.labelForApp(selected, actionLabel, readiness);
            string dotColor = Logic.AppStatus.dotColorForApp(selected, actionLabel, readiness);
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
            this.renderProgressLog();
        }

        /*
         * Renders the permanent log panel: action output while an action
         * applies, then the followed app logs under a separator.
         */
        private void renderProgressLog () {
            var selected = this.state.selectedApp;
            if (selected == null) {
                return;
            }

            bool actionHere = this.progressApplies(selected);
            bool inProgress = this.state.actionInProgress && actionHere;
            string actionText = actionHere ? this.state.actionLog : "";
            string body = this.mergedLog(actionText);
            bool hasBody = body != "";
            bool live = inProgress || this.logTails.length() > 0;

            this.progressGroup.set_visible(true);
            this.progressGroup.set_title(inProgress ? "Progress" : "Logs");
            this.progressScroll.set_visible(true);
            this.progressActions.set_visible(hasBody);
            this.progressCopyButton.set_visible(hasBody);
            this.progressDismissButton.set_visible(hasBody && !inProgress);

            string title = inProgress && this.state.actionTitle != ""
                ? this.state.actionTitle
                : "App log";
            this.progressTitleRow.set_title(title);
            this.progressTitleRow.set_subtitle(this.logSummary(body, live, inProgress));

            string text = hasBody ? body
                : (inProgress ? Views.ProgressLogHelper.PLACEHOLDER
                    : (live ? "Waiting for output…" : "No logs yet."));
            this.progressLog.update(this.progressScroll, this.progressView, text);
        }

        /*
         * Line count and live/finished caption for the panel.
         */
        private string logSummary (string body, bool live, bool inProgress) {
            if (body == "") {
                if (inProgress) {
                    return "Starting…";
                }
                return live ? "Waiting for output…" : "No logs yet";
            }
            int lines = body.split("\n").length;
            return "%d line%s — %s".printf(lines, lines == 1 ? "" : "s", live ? "live" : "finished");
        }

        /*
         * Action output, then the followed app log under a separator.
         */
        private string mergedLog (string actionText) {
            if (actionText != "" && this.appLog != "") {
                return actionText + "\n\n— app logs —\n" + this.appLog;
            }
            if (actionText != "") {
                return actionText;
            }
            return this.appLog;
        }

        /*
         * Keeps the follower in step with the selection and the action:
         * follow while the app runs untouched, stop while an action for
         * it runs, and tail once when a stopped app is selected.
         */
        private void syncAppLog (Logic.ComposeApp app) {
            bool actionTouches = this.state.actionInProgress && this.progressApplies(app);
            if (actionTouches) {
                this.stopLogFollower();
                if (this.state.actionStatus != "Stopping") {
                    this.appLog = "";
                }
                return;
            }

            bool wantFollow = app.running && app.hasContainers;
            if (this.followedApp != app.name) {
                this.stopLogFollower();
                this.followedApp = app.name;
                this.appLog = "";
                if (wantFollow) {
                    this.startLogFollower(app);
                } else if (app.hasContainers) {
                    this.loadLogTail(app);
                }
                return;
            }
            if (this.logTails.length() == 0 && wantFollow) {
                this.startLogFollower(app);
            } else if (this.logTails.length() > 0 && !wantFollow) {
                this.stopLogFollower();
            }
        }

        /*
         * Ticks a waiting line into the app log while the selected app is
         * up but its published ports are still being probed, so the
         * post-compose wait is visible without a running action.
         */
        private void syncReadinessWait (Logic.ComposeApp app) {
            bool actionTouches = this.state.actionInProgress && this.progressApplies(app);
            bool waiting = app.running && !actionTouches
                && this.state.readinessFor(app.name) == Logic.State.READINESS_CHECKING;
            if (!waiting) {
                bool wasWaiting = this.readinessWaitSource != 0
                    && this.readinessWaitApp == app.name
                    && app.running
                    && !actionTouches;
                if (wasWaiting) {
                    this.finishReadinessWait(app);
                }
                this.stopReadinessWait();
                return;
            }
            if (this.readinessWaitApp == app.name && this.readinessWaitSource != 0) {
                return;
            }
            this.stopReadinessWait();
            this.readinessWaitApp = app.name;
            this.readinessWaitStart = GLib.get_monotonic_time();
            uint generation = ++this.readinessWaitGeneration;
            this.readinessWaitSource = GLib.Timeout.add(READINESS_WAIT_INTERVAL_MS, () => {
                return this.onReadinessWaitTick(generation);
            });
        }

        /*
         * Closes a finished readiness wait with its outcome, so the log
         * does not end on the last "waiting" tick.
         */
        private void finishReadinessWait (Logic.ComposeApp app) {
            int elapsed = (int) ((GLib.get_monotonic_time() - this.readinessWaitStart) / 1000000);
            string readiness = this.state.readinessFor(app.name);
            string line;
            if (readiness == Logic.State.READINESS_READY) {
                line = "… %s became reachable (%d s)".printf(app.name, elapsed);
            } else if (readiness == Logic.State.READINESS_PARTIAL) {
                string detail = Logic.Engine.readinessDetailFor(app.name);
                line = "… %s partly reachable (%d s)%s".printf(app.name, elapsed,
                    detail != "" ? " — " + detail : "");
            } else if (readiness == Logic.State.READINESS_UNREACHABLE) {
                line = "… %s did not become reachable (%d s)".printf(app.name, elapsed);
            } else {
                return;
            }
            this.appendToAppLog(line);
            this.renderProgressLog();
        }

        private void stopReadinessWait () {
            this.readinessWaitGeneration++;
            if (this.readinessWaitSource != 0) {
                GLib.Source.remove(this.readinessWaitSource);
                this.readinessWaitSource = 0;
            }
            this.readinessWaitApp = "";
        }

        private bool onReadinessWaitTick (uint generation) {
            if (generation != this.readinessWaitGeneration) {
                return false;
            }
            var selected = this.state.selectedApp;
            if (selected == null || selected.name != this.readinessWaitApp || !selected.running) {
                this.readinessWaitSource = 0;
                return false;
            }
            int elapsed = (int) ((GLib.get_monotonic_time() - this.readinessWaitStart) / 1000000);
            string detail = Logic.Engine.readinessDetailFor(selected.name);
            string suffix = detail != "" ? " — " + detail : "";
            this.appendToAppLog("… waiting for %s to become reachable (%d s)%s".printf(
                selected.name, elapsed, suffix));
            this.renderProgressLog();
            return true;
        }

        private void startLogFollower (Logic.ComposeApp app) {
            string appName = app.name;
            foreach (var service in app.services) {
                if (!service.running || service.containerName == "") {
                    continue;
                }
                string serviceName = service.name;
                string containerName = service.containerName;
                var tail = new Logic.LogTail(containerName, 200, (line) => {
                    this.appendAppLog(appName, "%s | %s".printf(serviceName, line));
                });
                tail.start();
                this.logTails.append(tail);
            }
        }

        private void stopLogFollower () {
            foreach (var tail in this.logTails) {
                tail.stop();
            }
            this.logTails = new GLib.List<Logic.LogTail>();
        }

        /*
         * One-shot tail for a stopped app with containers, so the panel
         * has content without following. Each service's last lines are
         * prefixed with its name, like the live stream.
         */
        private void loadLogTail (Logic.ComposeApp app) {
            string appName = app.name;
            var jobs = new GLib.List<string>();
            foreach (var service in app.services) {
                if (service.containerName != "") {
                    jobs.append("%s\t%s".printf(service.name, service.containerName));
                }
            }
            new GLib.Thread<bool>(null, () => {
                var text = new GLib.StringBuilder();
                foreach (var job in jobs) {
                    var parts = job.split("\t", 2);
                    string? logs = Logic.Engine.containerLogs(parts[1], 200);
                    if (logs == null || logs == "") {
                        continue;
                    }
                    foreach (var line in logs.split("\n")) {
                        if (line.strip() == "") {
                            continue;
                        }
                        text.append("%s | %s\n".printf(parts[0], line.strip()));
                    }
                }
                string result = text.str.strip();
                GLib.MainContext.default().invoke(() => {
                    var selected = this.state.selectedApp;
                    bool actionHere = selected != null
                        && this.state.actionInProgress
                        && this.progressApplies(selected);
                    if (selected != null && selected.name == appName && !actionHere) {
                        this.appLog = result;
                        this.renderProgressLog();
                    }
                    return false;
                });
                return false;
            });
        }

        /*
         * Worker-thread line into the panel, scoped to the selected app.
         */
        private void appendAppLog (string appName, string line) {
            GLib.MainContext.default().invoke(() => {
                var selected = this.state.selectedApp;
                if (selected == null || selected.name != appName) {
                    return false;
                }
                if (this.state.actionInProgress && this.progressApplies(selected)) {
                    return false;
                }
                this.appendToAppLog(line);
                this.renderProgressLog();
                return false;
            });
        }

        private void appendToAppLog (string line) {
            if (this.appLog == "") {
                this.appLog = line;
            } else {
                this.appLog += "\n" + line;
            }
            if (this.appLog.length <= APP_LOG_MAX_CHARS) {
                return;
            }
            int cut = this.appLog.length - APP_LOG_MAX_CHARS;
            int newline = this.appLog.index_of("\n", cut);
            this.appLog = newline >= 0 ? this.appLog.substring(newline + 1) : this.appLog.substring(cut);
        }

        private void onProgressCopyClicked () {
            var selected = this.state.selectedApp;
            if (selected == null) {
                return;
            }
            bool actionHere = this.progressApplies(selected);
            string text = this.mergedLog(actionHere ? this.state.actionLog : "");
            var display = Gdk.Display.get_default();
            var clipboard = display.get_clipboard();
            clipboard.set_text(text);
        }

        private void onProgressDismissClicked () {
            if (this.state.actionInProgress) {
                return;
            }
            var selected = this.state.selectedApp;
            if (selected != null && this.progressApplies(selected)) {
                this.state.clearActionLog();
            }
            this.appLog = "";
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
