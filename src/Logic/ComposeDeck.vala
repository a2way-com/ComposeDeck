
namespace Logic {
    public class ComposeDeck {
        public const string APP_ID = "com.a2way.ComposeDeck";
        public const string APP_NAME = "ComposeDeck";
        public const string VERSION = "0.7.0";
        public const string DEVELOPER_NAME = "a2way";

        /*
         * Strip // line comments and block comments from a JSONC
         * document so it can be parsed by Json.Parser.
         */
        public static string stripJsoncComments (string text) {
            var result = new GLib.StringBuilder();
            int i = 0;
            while (i < text.length) {
                if (i + 1 < text.length && text[i] == '/' && text[i + 1] == '/') {
                    while (i < text.length && text[i] != '\n') {
                        i++;
                    }
                } else if (i + 1 < text.length && text[i] == '/' && text[i + 1] == '*') {
                    i += 2;
                    while (i + 1 < text.length && !(text[i] == '*' && text[i + 1] == '/')) {
                        i++;
                    }
                    i += 2;
                } else {
                    result.append_c(text[i]);
                    i++;
                }
            }
            return result.str;
        }

        private static State state;

        public static void start (State state) {
            ComposeDeck.state = state;

            ComposeService.setPreferredEngine(state.containerEngine);
            ComposeService.setShortNameFallback(state.shortNameFallback);

            var browser = WebAppBrowser.resolve(state.webAppBrowser);
            if (browser == null) {
                browser = WebAppBrowser.resolve("");
            }
            if (browser != null && browser.id != state.webAppBrowser) {
                state.webAppBrowser = browser.id;
                state.saveSettings();
                ShortcutStore.rewriteAppShortcuts();
            } else if (browser == null && state.webAppBrowser != "") {
                state.webAppBrowser = "";
                state.saveSettings();
            }

            ComposeDeck.state.selectedApp = null;
            Discovery.discoverApps();
            Discovery.startPolling();
        }

        /*
         * Changes the engine preference and rediscovers apps. Called from
         * Settings when the user pins Podman or Docker.
         */
        public static void setContainerEngine (string engine) {
            ComposeDeck.state.containerEngine = engine;
            ComposeDeck.state.saveSettings();
            ComposeService.setPreferredEngine(engine);
            Discovery.discoverApps();
        }

        /*
         * Changes the short-name fallback registry. Called from Settings;
         * empty disables the fallback. Takes effect on the next compose
         * run, so no rediscovery is needed.
         */
        public static void setShortNameFallback (string registry) {
            string normalized = registry.strip().down();
            if (normalized != "" && !ComposeService.isRegistryHost(normalized)) {
                return;
            }
            ComposeDeck.state.shortNameFallback = normalized;
            ComposeDeck.state.saveSettings();
            ComposeService.setShortNameFallback(normalized);
        }

        /*
         * Facade over Discovery for views: rediscovers apps without
         * exposing the discovery module's full surface.
         */
        public static void discoverApps () {
            Discovery.discoverApps();
        }

        /*
         * Action facade: implementations live in AppActions
         * (single-app) and BulkActions (all-apps); ComposeDeck
         * keeps the stable entry points views call.
         */
        public static void startApp (ComposeApp app) {
            AppActions.startApp(app);
        }

        public static void stopApp (ComposeApp app) {
            AppActions.stopApp(app);
        }

        public static void downApp (ComposeApp app) {
            AppActions.downApp(app);
        }

        public static void wipeApp (ComposeApp app) {
            AppActions.wipeApp(app);
        }

        public static void restartApp (ComposeApp app) {
            AppActions.restartApp(app);
        }

        public static void recreateApp (ComposeApp app) {
            AppActions.recreateApp(app);
        }

        public static void rebuildApp (ComposeApp app) {
            AppActions.rebuildApp(app);
        }

        public static void teardownApp (ComposeApp app) {
            AppActions.teardownApp(app);
        }

        public static bool saveEnvDocument (ComposeApp app, EnvDocument document) {
            return AppActions.saveEnvDocument(app, document);
        }

        public static void openPath (string path) {
            AppActions.openPath(path);
        }

        public static void openComposeFile (string appPath) {
            AppActions.openComposeFile(appPath);
        }

        public static void launchShortcut (AppShortcut shortcut) {
            AppActions.launchShortcut(shortcut);
        }

        public static void removeOrphans (ComposeApp app) {
            AppActions.removeOrphans(app);
        }

        public static void allocateAppPorts (ComposeApp app) {
            AppActions.allocateAppPorts(app);
        }

        public static void startAllApps () {
            BulkActions.startAllApps();
        }

        public static void stopAllApps () {
            BulkActions.stopAllApps();
        }

        public static void downAllApps () {
            BulkActions.downAllApps();
        }

        public static void restartAllApps () {
            BulkActions.restartAllApps();
        }

    }
}
