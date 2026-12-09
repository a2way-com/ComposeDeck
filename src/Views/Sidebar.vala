
namespace Views {
    /*
     * Sidebar — view partial (full sidebar incl. header, search, app list).
     */

    [GtkTemplate (ui = "/com/a2way/ComposeDeck/Sidebar.ui")]
    [CCode (cname = "Sidebar")]
    public class Sidebar : Gtk.Box {
        [GtkChild] public unowned Gtk.SearchEntry search;
        [GtkChild] public unowned Gtk.ListBox listBox;
        [GtkChild] public unowned Gtk.MenuButton menuButton;
        [GtkChild] private unowned Gtk.Label noResults;

        private Logic.State state;

        public Sidebar () {
            this.state = Logic.Application.getState();

            this.search.search_changed.connect(this.onSearchChanged);
            this.listBox.row_activated.connect(this.onRowActivated);
            this.state.changed.connect(this.render);
        }

        private void onSearchChanged () {
            string term = this.search.get_text().down();
            this.listBox.set_filter_func((row) => {
                if (row is OverviewRow) {
                    return true;
                }
                var appRow = row as AppRow;
                if (appRow == null) {
                    return true;
                }
                return appRow.app.name.down().contains(term) ||
                       appRow.app.path.down().contains(term);
            });
            this.listBox.invalidate_filter();

            if (term == "") {
                this.noResults.set_visible(false);
                return;
            }
            bool anyMatch = false;
            foreach (var app in this.state.apps) {
                if (app.name.down().contains(term) || app.path.down().contains(term)) {
                    anyMatch = true;
                    break;
                }
            }
            this.noResults.set_visible(!anyMatch);
        }

        private void onRowActivated (Gtk.ListBox box, Gtk.ListBoxRow row) {
            if (row is OverviewRow) {
                this.state.selectedApp = null;
                this.state.changed();
                return;
            }
            var appRow = row as AppRow;
            if (appRow != null) {
                this.state.selectedApp = appRow.app;
                this.state.changed();
            }
        }

        public void removeAllRows () {
            var child = this.listBox.get_first_child();
            while (child != null) {
                var next = child.get_next_sibling();
                this.listBox.remove(child);
                child = next;
            }
        }

        private void appendOverviewRow () {
            var overviewRow = new OverviewRow();
            this.listBox.append(overviewRow);

            if (this.state.overviewSelected) {
                this.listBox.select_row(overviewRow);
            }
        }

        private void appendAppRow (Logic.ComposeApp app) {
            var appRow = new AppRow(app);
            this.listBox.append(appRow);

            if (this.state.selectedApp != null && this.state.selectedApp.path == app.path) {
                this.listBox.select_row(appRow);
            }
        }

        private void render () {
            this.removeAllRows();
            this.appendOverviewRow();
            foreach (var app in this.state.apps) {
                this.appendAppRow(app);
            }
            this.onSearchChanged();
        }
    }
}
