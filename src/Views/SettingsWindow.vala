
namespace Views {
    /*
     * SettingsWindow — application, scanning, and web-app preferences.
     */

    [GtkTemplate (ui = "/com/a2way/ComposeDeck/SettingsWindow.ui")]
    [CCode (cname = "SettingsWindow")]
    public class SettingsWindow : Adw.PreferencesDialog {
        [GtkChild] private unowned Gtk.Entry appsEntry;
        [GtkChild] private unowned Gtk.Button resetButton;
        [GtkChild] private unowned Adw.ComboRow intervalRow;
        [GtkChild] private unowned Adw.ComboRow engineRow;
        [GtkChild] private unowned Adw.ComboRow fallbackRow;
        [GtkChild] private unowned Adw.EntryRow fallbackCustomRow;
        [GtkChild] private unowned Adw.SwitchRow pinnedRow;
        [GtkChild] private unowned Adw.ComboRow browserRow;

        private Logic.State state;
        private int[] intervalValues = { 5, 10, 30, 60 };
        private string[] engineValues = { "auto", "podman", "docker" };
        private string[] fallbackValues = { "docker.io", "quay.io", "ghcr.io", "custom", "" };

        public SettingsWindow () {
            this.state = Logic.Application.getState();

            this.appsEntry.set_text(this.state.appsDir);
            this.appsEntry.notify["text"].connect(() => {
                Logic.SettingsStore.updateAppsDir(this.state, this.appsEntry.text);
                Logic.SettingsStore.save(this.state);
                Logic.ComposeDeck.discoverApps();
            });
            this.resetButton.clicked.connect(this.onResetClicked);

            this.setupEngineRow();
            this.setupFallbackRow();
            this.setupIntervalRow();
            this.setupPinnedRow();

            this.setupBrowserRow();
        }

        private void onResetClicked () {
            string home = GLib.Environment.get_home_dir();
            this.state.appsDir = home + "/Apps";
            Logic.SettingsStore.save(this.state);
            this.appsEntry.text = this.state.appsDir;
            Logic.ComposeDeck.discoverApps();
        }

        private void setupIntervalRow () {
            var intervalModel = new Gtk.StringList(null);
            intervalModel.append("5 seconds");
            intervalModel.append("10 seconds");
            intervalModel.append("30 seconds");
            intervalModel.append("60 seconds");
            this.intervalRow.set_model(intervalModel);
            int selectedIndex = 1;
            for (int i = 0; i < this.intervalValues.length; i++) {
                if (this.intervalValues[i] == this.state.refreshInterval) {
                    selectedIndex = i;
                }
            }
            this.intervalRow.set_selected(selectedIndex);
            this.intervalRow.notify["selected"].connect(() => {
                int index = (int) this.intervalRow.get_selected();
                if (index >= 0 && index < this.intervalValues.length) {
                    this.state.refreshInterval = this.intervalValues[index];
                    Logic.SettingsStore.save(this.state);
                }
            });
        }

        private void setupPinnedRow () {
            this.pinnedRow.set_active(this.state.pinnedFirst);
            this.pinnedRow.notify["active"].connect(() => {
                this.state.pinnedFirst = this.pinnedRow.get_active();
                Logic.SettingsStore.save(this.state);
                this.state.changed();
            });
        }

        private void setupEngineRow () {
            var engineModel = new Gtk.StringList(null);
            engineModel.append("Auto-detect");
            engineModel.append("Podman");
            engineModel.append("Docker");
            this.engineRow.set_model(engineModel);
            int selected = 0;
            for (int i = 0; i < this.engineValues.length; i++) {
                if (this.engineValues[i] == this.state.containerEngine) {
                    selected = i;
                }
            }
            this.engineRow.set_selected((uint) selected);
            this.engineRow.notify["selected"].connect(() => {
                int index = (int) this.engineRow.get_selected();
                if (index >= 0 && index < this.engineValues.length) {
                    Logic.ComposeDeck.setContainerEngine(this.engineValues[index]);
                }
            });
        }

        private void setupFallbackRow () {
            this.fallbackRow.set_model(this.buildFallbackModel());
            this.restoreFallbackSelection();
            this.wireFallbackSelection();
            this.wireCustomFallbackEntry();
        }

        /*
         * Builds the registry drop-down model.
         */
        private Gtk.StringList buildFallbackModel () {
            var fallbackModel = new Gtk.StringList(null);
            fallbackModel.append("Docker Hub (docker.io)");
            fallbackModel.append("Quay.io");
            fallbackModel.append("GitHub (ghcr.io)");
            fallbackModel.append("Custom…");
            fallbackModel.append("Off");
            return fallbackModel;
        }

        /*
         * Restores the saved selection and the custom field, showing
         * the field only on the Custom row.
         */
        private void restoreFallbackSelection () {
            string current = this.state.shortNameFallback;
            int selected = SettingsWindow.fallbackIndexFor(current);
            if (this.state.shortNameFallbackCustom != "") {
                this.fallbackCustomRow.set_text(this.state.shortNameFallbackCustom);
            } else if (selected == 3) {
                this.fallbackCustomRow.set_text(current);
            }
            this.fallbackCustomRow.set_visible(selected == 3);
            this.fallbackRow.set_selected((uint) selected);
        }

        /*
         * Applies row picks: known hosts and Off apply directly,
         * Custom reads the field below.
         */
        private void wireFallbackSelection () {
            this.fallbackRow.notify["selected"].connect(() => {
                int index = (int) this.fallbackRow.get_selected();
                if (index < 0 || index >= this.fallbackValues.length) {
                    return;
                }
                bool custom = this.fallbackValues[index] == "custom";
                this.fallbackCustomRow.set_visible(custom);
                if (!custom) {
                    this.fallbackCustomRow.remove_css_class("error");
                    Logic.ComposeDeck.setShortNameFallback(this.fallbackValues[index]);
                } else {
                    this.applyCustomFallback();
                }
            });
        }

        /*
         * Reapplies the custom value while it is being typed on the
         * Custom row.
         */
        private void wireCustomFallbackEntry () {
            this.fallbackCustomRow.notify["text"].connect(() => {
                if ((int) this.fallbackRow.get_selected() == 3) {
                    this.applyCustomFallback();
                }
            });
        }

        /*
         * Maps a stored fallback registry to its row: the three known
         * hosts keep their rows, "" means Off, anything else is Custom.
         */
        private static int fallbackIndexFor (string current) {
            if (current == "docker.io") {
                return 0;
            }
            if (current == "quay.io") {
                return 1;
            }
            if (current == "ghcr.io") {
                return 2;
            }
            if (current == "") {
                return 4;
            }
            return 3;
        }

        /*
         * Applies the custom registry entry when it names a valid
         * registry host; otherwise marks the row so the invalid value
         * is never saved or used.
         */
        private void applyCustomFallback () {
            string text = this.fallbackCustomRow.get_text().strip().down();
            this.state.shortNameFallbackCustom = this.fallbackCustomRow.get_text();
            if (Logic.RegistryPolicy.isRegistryHost(text)) {
                this.fallbackCustomRow.remove_css_class("error");
                Logic.ComposeDeck.setShortNameFallback(text);
            } else {
                this.fallbackCustomRow.add_css_class("error");
                Logic.SettingsStore.save(this.state);
            }
        }

        private void setupBrowserRow () {
            Logic.WebAppBrowser.invalidateDetection();
            var browsers = Logic.WebAppBrowser.detect();
            if (browsers.length() == 0) {
                this.disableBrowserRow();
                return;
            }
            this.browserRow.set_model(this.buildBrowserModel(browsers));
            this.browserRow.set_selected((uint) this.selectInitialBrowser(browsers));
            this.wireBrowserSelection(browsers);
        }

        /*
         * Disables the row when no app-mode browser is installed,
         * clearing a stale selection first.
         */
        private void disableBrowserRow () {
            if (this.state.webAppBrowser != "") {
                this.state.webAppBrowser = "";
                Logic.SettingsStore.save(this.state);
            }
            this.browserRow.set_sensitive(false);
            this.browserRow.set_subtitle("No app-mode browser found");
        }

        /*
         * Builds the drop-down model from the detected browsers.
         */
        private Gtk.StringList buildBrowserModel (GLib.List<Logic.WebAppBrowser> browsers) {
            var browserModel = new Gtk.StringList(null);
            foreach (var browser in browsers) {
                browserModel.append(browser.name);
            }
            return browserModel;
        }

        /*
         * Finds the saved browser in the list, falling back to the
         * first one and rewriting shortcuts when nothing matches.
         */
        private int selectInitialBrowser (GLib.List<Logic.WebAppBrowser> browsers) {
            int browserIndex = -1;
            int index = 0;
            foreach (var browser in browsers) {
                if (browser.id == this.state.webAppBrowser) {
                    browserIndex = index;
                }
                index++;
            }
            if (browserIndex >= 0) {
                return browserIndex;
            }
            this.state.webAppBrowser = browsers.nth_data(0).id;
            Logic.SettingsStore.save(this.state);
            Logic.ShortcutStore.rewriteAppShortcuts();
            return 0;
        }

        /*
         * Applies the newly picked browser and rewrites shortcuts.
         */
        private void wireBrowserSelection (GLib.List<Logic.WebAppBrowser> browsers) {
            this.browserRow.notify["selected"].connect(() => {
                int selected = (int) this.browserRow.get_selected();
                if (selected >= 0 && selected < (int) browsers.length()) {
                    this.state.webAppBrowser = browsers.nth_data(selected).id;
                    Logic.SettingsStore.save(this.state);
                    Logic.ShortcutStore.rewriteAppShortcuts();
                }
            });
        }
    }
}
