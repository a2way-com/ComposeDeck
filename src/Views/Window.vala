
namespace Views {
    /*
     * Window — pure GUI view for ComposeDeck (reads state; does not drive).
     */

    [GtkTemplate (ui = "/com/a2way/ComposeDeck/Window.ui")]
    [CCode (cname = "Window")]
    public class Window : Adw.ApplicationWindow {
        [GtkChild] private unowned Gtk.Box sidebarBox;
        [GtkChild] private unowned Gtk.Box contentBox;
        [GtkChild] private unowned Adw.ToastOverlay toastOverlay;

        /*
         * gtk_style_context_add_provider_for_display() itself is still
         * the documented way to install a display-wide CssProvider
         * (see Gtk.CssProvider docs); only Vala's whole StyleContext
         * class is marked deprecated, which misfires on this static.
         * Call the C symbol directly to avoid that false positive.
         */
        [CCode (cname = "gtk_style_context_add_provider_for_display", cheader_filename = "gtk/gtk.h")]
        private extern static void add_provider_for_display (Gdk.Display display, Gtk.StyleProvider provider,
            uint priority);

        private Logic.State state;

        public Sidebar sidebar { get; private set; }
        public ContentArea contentArea { get; private set; }
        public Hamburger hamburger { get; private set; }

        public Window (Adw.Application app) {
            this.set_application(app);
            this.state = Logic.Application.getState();
            this.set_default_size(this.state.windowWidth, this.state.windowHeight);
            this.close_request.connect(this.persistWindowSize);
            this.applyCardStyles();
            this.buildMainLayout();
            this.state.changed.connect(this.onStateChanged);
            var shortcuts = new Gtk.EventControllerKey();
            shortcuts.key_pressed.connect(this.handleKeyPress);
            ((Gtk.Widget) this).add_controller(shortcuts);
        }

        /*
         * Persists the window size on close, unless maximized or
         * still unset. Always lets the close proceed.
         */
        private bool persistWindowSize () {
            if (this.is_maximized()) {
                return false;
            }
            int width = this.get_width();
            int height = this.get_height();
            if (width <= 0 || height <= 0) {
                return false;
            }
            this.state.windowWidth = width;
            this.state.windowHeight = height;
            Logic.SettingsStore.save(this.state);
            return false;
        }

        /*
         * Styles overview cards with a background and no hover
         * highlight.
         */
        private void applyCardStyles () {
            // Style overview cards: background without hover highlight.
            var css = new Gtk.CssProvider();
            css.load_from_resource("/com/a2way/ComposeDeck/style.css");
            var display = Gdk.Display.get_default();
            if (display == null) {
                return;
            }
            Window.add_provider_for_display(
                display,
                css,
                Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION + 100
            );
        }

        /*
         * Builds the sidebar, content area and hamburger menu into
         * the split view.
         */
        private void buildMainLayout () {
            this.sidebar = new Sidebar();
            this.contentArea = new ContentArea();
            this.hamburger = new Hamburger(this, this.sidebar.menuButton);
            this.sidebarBox.append(this.sidebar);
            this.contentBox.append(this.contentArea);
        }

        /*
         * Refreshes on F5 or Ctrl+R, focuses search on Ctrl+F.
         */
        private bool handleKeyPress (uint keyval, uint keycode, Gdk.ModifierType mods) {
            bool ctrl = (mods & Gdk.ModifierType.CONTROL_MASK) != 0;
            if (keyval == Gdk.Key.F5 || (ctrl && (keyval == Gdk.Key.r || keyval == Gdk.Key.R))) {
                Logic.ComposeDeck.discoverApps();
                return true;
            }
            if (ctrl && (keyval == Gdk.Key.f || keyval == Gdk.Key.F)) {
                this.sidebar.search.grab_focus();
                return true;
            }
            return false;
        }

        /*
         * Surfaces a failed app action once its busy state ends, no matter
         * which page is showing.
         */
        private void onStateChanged () {
            if (this.state.actionInProgress) {
                return;
            }

            string? error = this.state.consumeActionError();
            if (error != null) {
                this.toastOverlay.add_toast(new Adw.Toast(error));
            } else {
                string? success = this.state.consumeActionSuccess();
                if (success != null) {
                    this.toastOverlay.add_toast(new Adw.Toast(success));
                }
            }
        }

    }
}
