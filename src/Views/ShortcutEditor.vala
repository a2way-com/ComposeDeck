
namespace Views {
    /*
     * ShortcutEditor — dialog for creating or editing the desktop shortcut
     * published for one app port.
     */

    [GtkTemplate (ui = "/com/a2way/ComposeDeck/ShortcutEditor.ui")]
    [CCode (cname = "ShortcutEditor")]
    public class ShortcutEditor : Adw.AlertDialog {
        [GtkChild] private unowned Gtk.Entry nameEntry;
        [GtkChild] private unowned Gtk.Entry urlEntry;
        [GtkChild] private unowned Gtk.Entry iconEntry;
        [GtkChild] private unowned Gtk.Image iconPreview;
        [GtkChild] private unowned Gtk.Button chooseIcon;
        [GtkChild] private unowned Gtk.CheckButton ownBrowserCheck;
        [GtkChild] private unowned Gtk.Button defaultsButton;

        private string appName;
        private uint port;
        private Gtk.Window? dialogParent;

        public static bool exists (string appName, uint port) {
            return GLib.File.new_for_path(Logic.ShortcutStore.shortcutPathFor(appName, port)).query_exists();
        }

        public ShortcutEditor (string appName, uint port, Gtk.Window? parentWindow = null, string suggestedName = "",
            string suggestedUrl = "", string suggestedIcon = "", bool suggestedOwnBrowser = false) {
            this.appName = appName;
            this.port = port;
            this.dialogParent = parentWindow;
            string name;
            string url;
            string icon;
            bool ownBrowser;
            bool exists;
            string resetName;
            string resetUrl;
            string resetIcon;
            bool resetOwnBrowser;
            this.resolveInitialValues(suggestedName, suggestedUrl, suggestedIcon, suggestedOwnBrowser, out name,
                out url, out icon, out ownBrowser, out exists, out resetName, out resetUrl, out resetIcon,
                out resetOwnBrowser);
            this.set_heading(exists ? "Shortcut options" : "Add shortcut");
            this.wireEntryWidgets(name, url, icon);
            this.wireOwnBrowserCheck(ownBrowser);
            this.wireDialogButtons(exists, resetName, resetUrl, resetIcon, resetOwnBrowser);
        }

        /*
         * Resolves the dialog's initial values: factory defaults, the
         * saved values for an existing shortcut, or the suggested
         * values for a new one. The reset snapshot follows the same
         * rule, except an existing shortcut still resets to factory
         * defaults rather than to its saved values.
         */
        private void resolveInitialValues (string suggestedName, string suggestedUrl, string suggestedIcon,
            bool suggestedOwnBrowser, out string name, out string url, out string icon, out bool ownBrowser,
            out bool exists, out string resetName, out string resetUrl, out string resetIcon,
            out bool resetOwnBrowser) {
            string defaultName = "%s — localhost:%u".printf(this.appName, this.port);
            string defaultUrl = "http://localhost:%u".printf(this.port);
            string defaultIcon = "com.a2way.ComposeDeck";
            name = defaultName;
            url = defaultUrl;
            icon = defaultIcon;
            ownBrowser = false;
            exists = ShortcutEditor.exists(this.appName, this.port);
            if (exists) {
                this.loadExistingValues(ref name, ref url, ref icon, ref ownBrowser);
            }
            resetName = defaultName;
            resetUrl = defaultUrl;
            resetIcon = defaultIcon;
            resetOwnBrowser = false;
            if (!exists && (suggestedName != "" || suggestedUrl != "" || suggestedIcon != "" || suggestedOwnBrowser)) {
                this.applySuggestedValues(suggestedName, suggestedUrl, suggestedIcon, suggestedOwnBrowser, ref name,
                    ref url, ref icon, ref ownBrowser);
                resetName = name;
                resetUrl = url;
                resetIcon = icon;
                resetOwnBrowser = ownBrowser;
            }
        }

        /*
         * Fills the entries and wires the icon preview and picker.
         */
        private void wireEntryWidgets (string name, string url, string icon) {
            this.nameEntry.set_text(name);
            this.urlEntry.set_text(url);
            this.iconEntry.set_text(icon);
            this.updateIconPreview(icon);
            this.iconEntry.changed.connect(() => this.updateIconPreview(this.iconEntry.get_text()));
            this.chooseIcon.clicked.connect(this.openIconPicker);
        }

        /*
         * Reflects whether an app-mode browser is available, keeping
         * the toggle usable when one is already selected.
         */
        private void wireOwnBrowserCheck (bool ownBrowser) {
            this.ownBrowserCheck.set_active(ownBrowser);
            bool canOwnBrowser = Logic.WebAppBrowser.resolve(Logic.Application.getState().webAppBrowser) != null;
            this.ownBrowserCheck.set_sensitive(canOwnBrowser || ownBrowser);
            if (!canOwnBrowser) {
                this.ownBrowserCheck.set_tooltip_text("Install Chromium, Chrome, Brave, Edge, Vivaldi, or GNOME Web");
            }
        }

        /*
         * Wires the reset-to-defaults button and the dialog responses,
         * adding Remove only for an existing shortcut.
         */
        private void wireDialogButtons (bool exists, string resetName, string resetUrl, string resetIcon,
            bool resetOwnBrowser) {
            this.defaultsButton.clicked.connect(() => {
                this.nameEntry.set_text(resetName);
                this.urlEntry.set_text(resetUrl);
                this.iconEntry.set_text(resetIcon);
                this.ownBrowserCheck.set_active(resetOwnBrowser);
            });
            this.add_response("cancel", "Cancel");
            this.add_response("save", "Save");
            if (exists) {
                this.add_response("remove", "Remove");
            }
            this.set_default_response("save");
            this.set_close_response("cancel");
            this.response.connect((dialog, response) => this.onResponse(response));
        }

        private string portShortcutPath () {
            return Logic.ShortcutStore.shortcutPathFor(this.appName, this.port);
        }

        /*
         * Fills name, url, icon, and browser mode from the existing
         * .desktop file. Missing values keep their defaults.
         */
        private void loadExistingValues (ref string name, ref string url, ref string icon, ref bool ownBrowser) {
            string? rawText = Logic.FileUtil.readText(this.portShortcutPath());
            if (rawText == null) {
                return;
            }
            foreach (var line in rawText.split("\n")) {
                if (line.has_prefix("Name=")) {
                    name = line.substring(5).strip();
                } else if (line.has_prefix("Icon=")) {
                    icon = line.substring(5).strip();
                } else if (line.has_prefix("Exec=")) {
                    url = Logic.ShortcutContent.extractExecUrl(line);
                } else if (line.has_prefix("X-ComposeDeck-OpenInOwnBrowser=")) {
                    int eq = line.index_of("=");
                    if (eq >= 0) {
                        ownBrowser = line.substring(eq + 1).strip() == "true";
                    }
                }
            }
        }

        /*
         * Applies probed shortcut suggestions, disambiguating a name
         * that another app already uses.
         */
        private void applySuggestedValues (string suggestedName, string suggestedUrl, string suggestedIcon,
            bool suggestedOwnBrowser, ref string name, ref string url, ref string icon, ref bool ownBrowser) {
            if (suggestedName != "") {
                name = suggestedName;
                if (Logic.ShortcutStore.shortcutNameUsed(name, this.portShortcutPath())) {
                    name = "%s — %s".printf(name, this.appName);
                }
            }
            if (suggestedUrl != "") {
                url = suggestedUrl;
            }
            if (suggestedIcon != "") {
                icon = suggestedIcon;
            }
            ownBrowser = suggestedOwnBrowser;
        }

        private void onResponse (string response) {
            if (response == "save") {
                this.savePortShortcut(this.nameEntry.get_text().strip(), this.urlEntry.get_text().strip(),
                    this.iconEntry.get_text().strip(), this.ownBrowserCheck.get_active());
            } else if (response == "remove") {
                this.removePortShortcut();
            }
            this.close();
        }

        private void openIconPicker () {
            var dialog = new Gtk.FileDialog();
            dialog.set_title("Choose icon");

            var filter = new Gtk.FileFilter();
            filter.name = "Images";
            filter.add_pattern("*.png");
            filter.add_pattern("*.svg");
            filter.add_pattern("*.jpg");
            filter.add_pattern("*.jpeg");
            filter.add_pattern("*.webp");

            var filters = new GLib.ListStore(typeof (Gtk.FileFilter));
            filters.append(filter);
            dialog.set_filters(filters);

            dialog.open.begin(this.dialogParent, null, (source, result) => {
                try {
                    var file = dialog.open.end(result);
                    if (file != null) {
                        string? path = file.get_path();
                        if (path != null) {
                            this.iconEntry.set_text(path);
                        }
                    }
                } catch (GLib.Error e) {
                    // Cancelled.
                }
            });
        }

        private void updateIconPreview (string icon) {
            if (icon == "") {
                this.iconPreview.icon_name = "com.a2way.ComposeDeck";
                return;
            }
            if (icon.has_prefix("/")) {
                if (GLib.File.new_for_path(icon).query_exists()) {
                    // Gtk.Image loads SVG as well as raster images here.
                    this.iconPreview.set_from_file(icon);
                } else {
                    this.iconPreview.icon_name = "com.a2way.ComposeDeck";
                }
                return;
            }
            this.iconPreview.icon_name = icon;
        }

        private void savePortShortcut (string name, string url, string icon, bool ownBrowser) {
            var state = Logic.Application.getState();
            string? errorMessage;
            if (!Logic.ShortcutStore.savePortShortcut(this.appName, this.port, name, url, icon, ownBrowser,
                out errorMessage)) {
                state.actionError = errorMessage;
                state.changed();
                return;
            }
            state.actionSuccess = "Shortcut saved.";
            state.changed();
        }

        private void removePortShortcut () {
            var state = Logic.Application.getState();
            string? errorMessage;
            bool? removed = Logic.ShortcutStore.removePortShortcut(this.appName, this.port, out errorMessage);
            if (removed == null) {
                return;
            }
            if (removed == false) {
                state.actionError = errorMessage;
                state.changed();
                return;
            }
            state.actionSuccess = "Shortcut removed.";
            state.changed();
        }
    }
}
