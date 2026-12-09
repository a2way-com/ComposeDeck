using Gtk;

namespace Views {
    /*
     * OverviewRow — marker sidebar row for the Overview entry.
     * Empty on purpose: Sidebar distinguishes it by type, and the
     * label lives in the Blueprint template.
     */

    [GtkTemplate (ui = "/com/a2way/ComposeDeck/OverviewRow.ui")]
    [CCode (cname = "OverviewRow")]
    public class OverviewRow : Gtk.ListBoxRow {
    }
}
