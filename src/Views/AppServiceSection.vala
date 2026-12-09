using Logic;

namespace Views {
    /*
     * AppServiceSection — one service's rows inside the "Services" area.
     */

    [GtkTemplate (ui = "/com/a2way/ComposeDeck/AppServiceSection.ui")]
    [CCode (cname = "AppServiceSection")]
    public class AppServiceSection : Adw.PreferencesGroup {
        private static GLib.HashTable<string, bool> expandedStates =
            new GLib.HashTable<string, bool>(GLib.str_hash, GLib.str_equal);

        private Logic.AppService service;
        private Logic.ComposeApp app;
        private Gtk.Window? parentWindow;

        [GtkChild] private unowned Adw.ActionRow headerRow;
        [GtkChild] private unowned Gtk.Button logsButton;
        [GtkChild] private unowned Adw.ActionRow imageRow;
        [GtkChild] private unowned Gtk.Label imageValue;
        [GtkChild] private unowned Gtk.Button imageCopy;
        [GtkChild] private unowned Adw.ActionRow containerRow;
        [GtkChild] private unowned Gtk.Label containerValue;
        [GtkChild] private unowned Gtk.Button containerCopy;
        [GtkChild] private unowned Adw.ExpanderRow portsExpander;

        public AppServiceSection (Logic.AppService service, Logic.ComposeApp app, Gtk.Window? parentWindow = null) {
            this.service = service;
            this.app = app;
            this.parentWindow = parentWindow;

            this.populateHeader();
            this.populateImageRow();
            this.populateContainerRow();
            this.populatePorts();
        }

        private void populateHeader () {
            this.updateHeaderSubtitle();
            this.addStatusDot();
            this.wireLogsButton();
        }

        /*
         * Titles the header with the service name and status,
         * prefixed for orphans and colored for health.
         */
        private void updateHeaderSubtitle () {
            this.headerRow.set_title(this.service.name);
            string subtitle = this.service.statusText != ""
                ? this.service.statusText
                : (this.service.running ? "Running" : "Stopped");
            if (this.service.orphan) {
                subtitle = "Orphan container · " + subtitle;
            }
            if (this.service.healthStatus != "") {
                string hColor = this.service.healthStatus == "healthy" ? Logic.AppStatus.RUNNING
                    : this.service.healthStatus == "unhealthy" ? Logic.AppStatus.STOPPED
                    : Logic.AppStatus.PARTIAL;
                subtitle = "%s · <span foreground='%s'>%s</span>".printf(subtitle, hColor, this.service.healthStatus);
                this.headerRow.set_use_markup(true);
            }
            this.headerRow.set_subtitle(subtitle);
        }

        /*
         * Prefixes the header with the running/stopped dot.
         */
        private void addStatusDot () {
            var dotLabel = new Gtk.Label(null);
            string dotColor = this.service.running
                ? Logic.AppStatus.RUNNING
                : (this.service.statusText == "Not created" ? Logic.AppStatus.NEVER : Logic.AppStatus.STOPPED);
            dotLabel.set_markup("<span foreground='%s'>●</span>".printf(dotColor));
            dotLabel.set_valign(Gtk.Align.CENTER);
            this.headerRow.add_prefix(dotLabel);
        }

        /*
         * Shows the logs button for created containers and opens
         * the log dialog for this service.
         */
        private void wireLogsButton () {
            this.logsButton.set_visible(this.service.containerName != "");
            this.logsButton.clicked.connect(() => {
                var dialog = new LogsDialog(this.service.containerName, this.service.name, this.parentWindow);
                dialog.present(this);
            });
        }

        private void populateImageRow () {
            if (this.service.image == "") {
                return;
            }

            this.imageRow.set_visible(true);
            this.imageValue.set_text(this.service.image);
            this.imageValue.set_tooltip_text(this.service.image);
            this.imageCopy.clicked.connect(() => {
                var display = Gdk.Display.get_default();
                display.get_clipboard().set_text(this.service.image);
            });
        }

        private void populateContainerRow () {
            if (this.service.containerName == "") {
                return;
            }

            this.containerRow.set_visible(true);
            this.containerValue.set_text(this.service.containerName);
            this.containerCopy.clicked.connect(() => {
                var display = Gdk.Display.get_default();
                display.get_clipboard().set_text(this.service.containerName);
            });
        }

        private void populatePorts () {
            var ports = this.collectPublishedPorts();
            this.sortPortsForDisplay(ports);
            int mappingCount = (int) ports.length();
            if (mappingCount == 0) {
                return;
            }
            this.setupPortsExpander(mappingCount);
            this.portsExpander.add_row(this.buildPortsTable(ports));
        }

        /*
         * Published ports with duplicates merged. Exposed but
         * unpublished ports (no host binding) are not mappings:
         * the engine reports every EXPOSEd port, which would
         * otherwise render as confusing rows for an image that no
         * longer serves them.
         */
        private GLib.List<AppPort> collectPublishedPorts () {
            var ports = new GLib.List<AppPort>();
            var seenKeys = new GLib.HashTable<string, bool>(GLib.str_hash, GLib.str_equal);
            foreach (var port in this.service.ports) {
                if (port.publicPort <= 0) {
                    continue;
                }
                string key = "%d:%d:%s".printf(port.publicPort, port.privatePort, port.protocol);
                if (seenKeys.contains(key)) {
                    continue;
                }
                seenKeys.insert(key, true);
                ports.append(port);
            }
            return ports;
        }

        /*
         * Sorts ports for display so rows don't jump between
         * refreshes: container port, then host port, then protocol.
         */
        private void sortPortsForDisplay (GLib.List<AppPort> ports) {
            ports.sort((a, b) => {
                if (a.privatePort != b.privatePort) {
                    return a.privatePort - b.privatePort;
                }
                if (a.publicPort != b.publicPort) {
                    return a.publicPort - b.publicPort;
                }
                return GLib.strcmp(a.protocol, b.protocol);
            });
        }

        /*
         * Shows the expander with its count subtitle and restores
         * the user's collapsed/expanded choice across refreshes.
         */
        private void setupPortsExpander (int mappingCount) {
            this.portsExpander.set_visible(true);
            this.portsExpander.set_subtitle("%d mapping%s".printf(mappingCount, mappingCount == 1 ? "" : "s"));
            string stateKey = this.app.path + "::" + this.service.name;
            bool expanded = false;
            if (AppServiceSection.expandedStates.contains(stateKey)) {
                expanded = AppServiceSection.expandedStates.get(stateKey);
            }
            this.portsExpander.set_expanded(expanded);
            this.portsExpander.notify["expanded"].connect(() => {
                AppServiceSection.expandedStates.insert(stateKey, this.portsExpander.get_expanded());
            });
        }

        /*
         * Builds the boxed ports grid: padded table, header labels
         * and one row per published port.
         */
        private Gtk.Box buildPortsTable (GLib.List<AppPort> ports) {
            var tableBox = new Gtk.Box(Gtk.Orientation.VERTICAL, 0);
            tableBox.set_margin_top(6);
            tableBox.set_margin_bottom(12);
            tableBox.set_margin_start(16);
            tableBox.set_margin_end(16);
            tableBox.append(this.buildPortsGrid(ports));
            return tableBox;
        }

        /*
         * Builds the grid itself: headers plus one row per port,
         * delegating each row to appendPortRow.
         */
        private Gtk.Grid buildPortsGrid (GLib.List<AppPort> ports) {
            var grid = new Gtk.Grid();
            grid.set_column_spacing(16);
            grid.set_row_spacing(6);
            grid.set_halign(Gtk.Align.START);
            grid.attach(this.tableHeaderLabel("Host"), 0, 0, 1, 1);
            grid.attach(this.tableHeaderLabel("Container"), 1, 0, 1, 1);
            grid.attach(this.tableHeaderLabel("Protocol"), 2, 0, 1, 1);
            int rowIndex = 1;
            foreach (var port in ports) {
                this.appendPortRow(grid, rowIndex, port);
                rowIndex++;
            }
            return grid;
        }

        private Gtk.Label tableHeaderLabel (string text) {
            var header = new Gtk.Label(text);
            header.add_css_class("caption");
            header.add_css_class("dim-label");
            header.set_xalign(0f);
            return header;
        }

        /*
         * One published-port row: host binding with an opener, the
         * container port, the protocol, and the shortcut action.
         */
        /*
         * One published-port row: host binding with an opener, the
         * container port, the protocol, and the shortcut action.
         */
        private void appendPortRow (Gtk.Grid grid, int rowIndex, AppPort port) {
            string proto = port.protocol != "" ? port.protocol : "tcp";
            uint publicPort = port.publicPort > 0 ? (uint) port.publicPort : 0;
            bool canOpen = publicPort > 0 && proto == "tcp";
            string? url = canOpen ? "http://localhost:%u".printf(publicPort) : null;
            this.buildHostCell(grid, rowIndex, publicPort, url);
            grid.attach(this.buildMonoLabel("%d".printf(port.privatePort)), 1, rowIndex, 1, 1);
            grid.attach(this.buildMonoLabel(proto), 2, rowIndex, 1, 1);
            this.buildShortcutActions(grid, rowIndex, port, publicPort, canOpen);
        }

        /*
         * The host cell: a dim dash when nothing is published, else
         * the bound port with an opener for http ports.
         */
        private void buildHostCell (Gtk.Grid grid, int rowIndex, uint publicPort, string? url) {
            if (publicPort == 0) {
                var hostLabel = new Gtk.Label("—");
                hostLabel.add_css_class("dim-label");
                hostLabel.set_xalign(0f);
                grid.attach(hostLabel, 0, rowIndex, 1, 1);
                return;
            }
            var hostBox = new Gtk.Box(Gtk.Orientation.HORIZONTAL, 6);
            hostBox.set_halign(Gtk.Align.START);
            hostBox.set_valign(Gtk.Align.CENTER);
            hostBox.append(this.buildMonoLabel("%u".printf(publicPort)));
            if (url != null) {
                hostBox.append(this.buildOpenerButton(url));
            }
            grid.attach(hostBox, 0, rowIndex, 1, 1);
        }

        /*
         * A left-aligned monospace label that can be selected.
         */
        private Gtk.Label buildMonoLabel (string text) {
            var label = new Gtk.Label(text);
            label.add_css_class("monospace");
            label.set_xalign(0f);
            label.set_selectable(true);
            return label;
        }

        /*
         * A flat opener button for one published http port.
         */
        private Gtk.Button buildOpenerButton (string url) {
            var openButton = new Gtk.Button();
            var openIcon = new Gtk.Image();
            openIcon.icon_name = "web-browser-symbolic";
            openIcon.set_pixel_size(16);
            openButton.set_child(openIcon);
            openButton.set_hexpand(false);
            openButton.set_valign(Gtk.Align.CENTER);
            openButton.add_css_class("flat");
            openButton.set_tooltip_text("Open %s".printf(url));
            openButton.clicked.connect(() => {
                this.openPortUrl(url);
            });
            return openButton;
        }

        /*
         * Opens one published port in the browser, reporting failures
         * on the app's action error line.
         */
        private void openPortUrl (string url) {
            try {
                GLib.AppInfo.launch_default_for_uri(url, null);
            } catch (GLib.Error e) {
                var state = Logic.Application.getState();
                state.actionError = "Could not open %s".printf(url);
                state.changed();
            }
        }

        /*
         * The trailing actions cell: the shortcut button for
         * openable ports, empty otherwise.
         */
        private void buildShortcutActions (Gtk.Grid grid, int rowIndex, AppPort port, uint publicPort, bool canOpen) {
            var actionsBox = new Gtk.Box(Gtk.Orientation.HORIZONTAL, 6);
            actionsBox.set_halign(Gtk.Align.END);
            actionsBox.set_valign(Gtk.Align.CENTER);
            if (canOpen) {
                actionsBox.append(this.buildShortcutButton(port, publicPort));
            }
            grid.attach(actionsBox, 3, rowIndex, 1, 1);
        }

        /*
         * The shortcut button for one port, opening the shortcut
         * editor for this app and port.
         */
        private Gtk.Button buildShortcutButton (AppPort port, uint publicPort) {
            var shortcutButton = new Gtk.Button();
            shortcutButton.set_label(ShortcutEditor.exists(this.app.name,
                publicPort) ? "Change shortcut" : "Add shortcut");
            shortcutButton.set_hexpand(false);
            shortcutButton.set_valign(Gtk.Align.CENTER);
            shortcutButton.add_css_class("flat");
            shortcutButton.clicked.connect(() => {
                this.openShortcutEditor(port, publicPort);
            });
            return shortcutButton;
        }

        /*
         * Opens the shortcut editor for this app and port.
         */
        private void openShortcutEditor (AppPort port, uint publicPort) {
            var dialog = new ShortcutEditor(this.app.name, publicPort, this.parentWindow, "", "",
                Logic.ShortcutStore.probeAppIcon(this.app.path, this.service.name, port.privatePort), false);
            dialog.present(this);
        }
    }
}
