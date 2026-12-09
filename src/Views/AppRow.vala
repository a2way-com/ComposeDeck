using Logic;

namespace Views {
    /*
     * AppRow — sidebar row showing an indicator dot + Compose App name.
     * UI is defined in AppRow.ui (GTK blueprint, loaded via GResource).
     */

    [GtkTemplate (ui = "/com/a2way/ComposeDeck/AppRow.ui")]
    [CCode (cname = "AppRow")]
    public class AppRow : Gtk.ListBoxRow {
        public ComposeApp app { get; set; }

        [GtkChild] private unowned Gtk.Label indicator;
        [GtkChild] private unowned Gtk.Label nameLabel;

        public AppRow (ComposeApp app) {
            this.app = app;

            string actionLabel = Logic.Application.getState().statusFor(app.name);
            string readiness = Logic.Application.getState().readinessFor(app.name);
            string dotColor = Logic.AppStatus.dotColorForApp(app, actionLabel, readiness);
            string indicatorText = "●";
            this.indicator.set_markup("<span foreground='%s' size='large'>%s</span>".printf(dotColor, indicatorText));
            this.nameLabel.set_text(this.app.name);

            string subtitle = Logic.AppStatus.labelForApp(app, actionLabel, readiness);
            this.nameLabel.set_tooltip_text(subtitle);
        }

    }
}
