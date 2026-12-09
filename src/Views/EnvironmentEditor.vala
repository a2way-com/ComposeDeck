using Gtk;
using Adw;
using GLib;
using Logic;

namespace Views {
    /*
     * EnvironmentEditor — edits the .env file of one compose project.
     */

    [GtkTemplate (ui = "/com/a2way/ComposeDeck/EnvironmentEditor.ui")]
    [CCode (cname = "EnvironmentEditor")]
    public class EnvironmentEditor : Adw.Dialog {
        [GtkChild] private unowned Gtk.ListBox variableList;
        [GtkChild] private unowned Gtk.Button addButton;
        [GtkChild] private unowned Gtk.Box exampleBox;
        [GtkChild] private unowned Gtk.DropDown exampleDropDown;
        [GtkChild] private unowned Gtk.Button exampleAddButton;
        [GtkChild] private unowned Gtk.Label exampleCommentLabel;
        [GtkChild] private unowned Gtk.Button cancelButton;
        [GtkChild] private unowned Gtk.Button saveButton;
        [GtkChild] private unowned Gtk.CheckButton applyCheck;
        [GtkChild] private unowned Gtk.Label fileLabel;
        [GtkChild] private unowned Gtk.Label emptyLabel;
        [GtkChild] private unowned Adw.ToastOverlay toastOverlay;
        [GtkChild] private unowned Adw.WindowTitle windowTitle;

        private Logic.ComposeApp app;
        private Logic.EnvDocument document;
        private List<Views.EnvVariableRow> rows = new List<Views.EnvVariableRow> ();
        private string[] exampleKeys = {};
        private string[] exampleValues = {};
        private string[] exampleComments = {};

        public EnvironmentEditor (Logic.ComposeApp app) {
            this.app = app;
            this.windowTitle.set_subtitle (app.name);

            string path = Logic.EnvDocument.envPath (app.path);
            this.fileLabel.set_text (path);

            string? error;
            this.document = Logic.EnvDocument.load (path, out error);
            if (error != null) {
                this.toastOverlay.add_toast (
                    new Adw.Toast ("Could not read .env: %s".printf (error)));
            }

            this.cancelButton.clicked.connect (() => this.close ());
            this.saveButton.clicked.connect (this.onSaveClicked);
            this.addButton.clicked.connect (this.onAddClicked);
            this.exampleAddButton.clicked.connect (this.onExampleAddClicked);
            this.exampleDropDown.notify["selected"].connect (this.updateExampleComment);

            bool hasContainers = false;
            foreach (var service in app.services) {
                if (service.containerName != "") {
                    hasContainers = true;
                    break;
                }
            }
            bool running = app.runningCount > 0;
            this.applyCheck.set_visible (hasContainers);
            this.applyCheck.set_active (running);
            this.applyCheck.set_tooltip_text (
                "Runs compose up with --force-recreate, which recreates the containers and starts the app if it is stopped.");

            var entries = this.document.entries ();
            entries.sort ((a, b) => {
                int comparison = strcmp (a.key.up (), b.key.up ());
                if (comparison != 0) return comparison;
                return strcmp (a.key, b.key);
            });
            foreach (var line in entries) {
                this.appendRow (line);
            }
            this.updateEmptyState ();
            this.refreshExampleSuggestions ();
        }

        private Views.EnvVariableRow appendRow (Logic.EnvLine line) {
            var row = new Views.EnvVariableRow (line, this.document.commentFor (line));
            row.remove_requested.connect (() => this.onRemoveRequested (row));
            this.variableList.append (row);
            this.rows.append (row);
            return row;
        }

        private void onRemoveRequested (Views.EnvVariableRow row) {
            this.variableList.remove (row);
            this.rows.remove (row);
            this.document.removeEntry (row.line);
            this.updateEmptyState ();
            this.refreshExampleSuggestions ();
        }

        private void onAddClicked () {
            if (!this.commitRows ()) {
                this.toastOverlay.add_toast (new Adw.Toast ("Fix the highlighted names first."));
                return;
            }

            var line = this.document.appendEntry ("", "");
            var row = this.appendRow (line);
            this.updateEmptyState ();
            this.refreshExampleSuggestions ();
            row.grabKeyFocus ();
        }

        /*
         * Rebuilds the .env.example picker from keys the example
         * declares but the .env file does not have yet. Hidden when
         * there is no example file or nothing is missing.
         */
        private void refreshExampleSuggestions () {
            this.exampleKeys = {};
            this.exampleValues = {};
            this.exampleComments = {};

            string examplePath = Logic.EnvDocument.examplePath (this.app.path);
            if (GLib.File.new_for_path (examplePath).query_exists ()) {
                string? loadError;
                var example = Logic.EnvDocument.load (examplePath, out loadError);
                if (loadError == null) {
                    var present = new GLib.HashTable<string, bool> (str_hash, str_equal);
                    foreach (var line in this.document.entries ()) {
                        present.insert (line.key, true);
                    }
                    var seen = new GLib.HashTable<string, bool> (str_hash, str_equal);
                    foreach (var line in example.entries ()) {
                        if (line.key == "" || present.contains (line.key)) continue;
                        if (seen.contains (line.key)) continue;
                        seen.insert (line.key, true);
                        this.exampleKeys += line.key;
                        this.exampleValues += line.value;
                        this.exampleComments += this.exampleCommentRaws (example, line);
                    }
                }
            }

            if (this.exampleKeys.length == 0) {
                this.exampleBox.set_visible (false);
                return;
            }

            var labelModel = new Gtk.StringList (null);
            for (int i = 0; i < this.exampleKeys.length; i++) {
                string preview = this.exampleValues[i].strip ();
                if (preview.length > 40) {
                    preview = preview.substring (0, 40) + "…";
                }
                labelModel.append (preview != ""
                    ? "%s — %s".printf (this.exampleKeys[i], preview)
                    : this.exampleKeys[i]);
            }
            this.exampleDropDown.set_model (labelModel);
            this.exampleDropDown.set_selected (0);
            this.exampleBox.set_visible (true);
            this.updateExampleComment ();
        }

        /*
         * The raw "# ..." lines directly above an example entry, in
         * file order, joined by newlines. A blank line ends the block.
         */
        private string exampleCommentRaws (Logic.EnvDocument example, Logic.EnvLine line) {
            int end = -1;
            int index = 0;
            foreach (var candidate in example.lines) {
                if (candidate == line) {
                    end = index;
                    break;
                }
                index++;
            }
            if (end < 0) return "";

            int start = end;
            while (start > 0 &&
                    example.lines.nth_data (start - 1).kind == Logic.EnvLineKind.COMMENT) {
                start--;
            }

            var raws = new StringBuilder ();
            for (int i = start; i < end; i++) {
                if (raws.len > 0) raws.append_c ('\n');
                raws.append (example.lines.nth_data (i).raw);
            }
            return raws.str;
        }

        /*
         * Shows the selected example key's comment under the picker,
         * so multi-line explanations read the same as in the file.
         */
        private void updateExampleComment () {
            int index = (int) this.exampleDropDown.get_selected ();
            string display = "";
            if (index >= 0 && index < this.exampleComments.length) {
                var text = new StringBuilder ();
                foreach (var raw in this.exampleComments[index].split ("\n")) {
                    string stripped = raw.strip ();
                    if (stripped.has_prefix ("#")) {
                        stripped = stripped.substring (1).strip ();
                    }
                    if (text.len > 0) text.append_c ('\n');
                    text.append (stripped);
                }
                display = text.str.strip ();
            }
            this.exampleCommentLabel.set_text (display);
            this.exampleCommentLabel.set_visible (display != "");
        }

        /*
         * Adds the selected .env.example key with its default value
         * and comment block.
         */
        private void onExampleAddClicked () {
            if (!this.commitRows ()) {
                this.toastOverlay.add_toast (new Adw.Toast ("Fix the highlighted names first."));
                return;
            }

            int index = (int) this.exampleDropDown.get_selected ();
            if (index < 0 || index >= this.exampleKeys.length) return;
            string key = this.exampleKeys[index];
            if (this.document.entryFor (key) != null) {
                this.toastOverlay.add_toast (
                    new Adw.Toast ("%s is already added.".printf (key)));
                this.refreshExampleSuggestions ();
                return;
            }

            string[] commentRaws = {};
            if (index < this.exampleComments.length && this.exampleComments[index] != "") {
                commentRaws = this.exampleComments[index].split ("\n");
            }
            var line = this.document.appendEntryWithComments (key, this.exampleValues[index], commentRaws);
            this.appendRow (line);
            this.updateEmptyState ();
            this.refreshExampleSuggestions ();
        }

        /*
         * Copies edited values into the document and reports whether every
         * key is a valid, unique variable name.
         */
        private bool commitRows () {
            var seen = new GLib.HashTable<string, bool> (str_hash, str_equal);
            bool allValid = true;

            foreach (var row in this.rows) {
                string key = row.keyText ();
                bool valid = Logic.EnvDocument.isValidKey (key) && !seen.contains (key);
                row.setInvalid (!valid);
                if (!valid) {
                    allValid = false;
                    continue;
                }
                seen.insert (key, true);
                row.commit ();
            }
            return allValid;
        }

        private void updateEmptyState () {
            this.emptyLabel.set_visible (this.rows.length () == 0);
            this.variableList.set_visible (this.rows.length () > 0);
        }

        private void onSaveClicked () {
            if (!this.commitRows ()) {
                this.toastOverlay.add_toast (
                    new Adw.Toast ("Give every variable a unique name."));
                return;
            }

            bool recreate = this.applyCheck.get_visible () && this.applyCheck.get_active ();
            if (!Logic.ComposeDeck.saveEnvDocument (this.app, this.document)) {
                return;
            }

            if (recreate) {
                Logic.ComposeDeck.recreateApp (this.app);
            } else {
                var state = Logic.Application.getState ();
                state.actionSuccess = "Environment saved.";
                state.changed ();
            }
            this.close ();
        }
    }
}
