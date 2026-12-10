
namespace Logic {
    public class Application : Adw.Application {
        private Views.Window? window;
        private State? state;
        private static Application? instance;

        public Application () {
            GLib.Object(application_id: ComposeDeck.APP_ID);
        }

        protected override void activate () {
            Application.instance = this;
            if (this.window == null) {
                this.state = new State();
                this.window = new Views.Window(this);
                ComposeDeck.start(this.state);
            }
            this.window.present();
        }

        public static State getState () {
            if (Application.instance == null || Application.instance.state == null) {
                GLib.error("Application state is not initialized");
            }
            return Application.instance.state;
        }
    }
}
