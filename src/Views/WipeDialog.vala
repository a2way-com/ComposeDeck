
namespace Views {
    /*
     * WipeDialog — confirmation for fully removing an app from
     * the engine. Wipe removes containers, networks, named
     * volumes and images; Start recreates it from scratch.
     * Compose files, .env and bind-mounted files are kept.
     */

    [GtkTemplate (ui = "/com/a2way/ComposeDeck/WipeDialog.ui")]
    [CCode (cname = "WipeDialog")]
    public class WipeDialog : Adw.AlertDialog {
        public WipeDialog (string appName) {
            string message = ("This permanently removes containers, networks, named volumes and images " +
                "for \"%s\" from the engine. Start recreates it from scratch. Compose files, .env and " +
                "bind-mounted files are kept. This cannot be undone.").printf(appName);
            this.set_body(message);

            this.add_response("cancel", "Cancel");
            this.add_response("wipe", "Wipe");
            this.set_response_appearance("wipe", Adw.ResponseAppearance.DESTRUCTIVE);
            this.set_default_response("cancel");
            this.set_close_response("cancel");
        }
    }
}
