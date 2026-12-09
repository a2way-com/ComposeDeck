using Gtk;
using Adw;
using GLib;
using Views;

namespace Logic {
    public class ComposeDeck {
        public const string APP_ID = "com.a2way.ComposeDeck";
        public const string APP_NAME = "ComposeDeck";
        public const string VERSION = "0.7.0";
        public const string DEVELOPER_NAME = "a2way";
        public const string APPS_SUBDIR = "Apps";

        // Strip // and /* */ comments from a JSONC document so it can be
        // parsed by Json.Parser.
        public static string strip_jsonc_comments (string text) {
            var result = new StringBuilder ();
            int i = 0;
            while (i < text.length) {
                if (i + 1 < text.length && text[i] == '/' && text[i + 1] == '/') {
                    while (i < text.length && text[i] != '\n') i++;
                } else if (i + 1 < text.length && text[i] == '/' && text[i + 1] == '*') {
                    i += 2;
                    while (i + 1 < text.length && !(text[i] == '*' && text[i + 1] == '/')) i++;
                    i += 2;
                } else {
                    result.append_c (text[i]);
                    i++;
                }
            }
            return result.str;
        }

        private static State state;
        private static int64 lastPoll = 0;

        public static void start (State state) {
            ComposeDeck.state = state;

            ComposeService.setPreferredEngine (state.containerEngine);
            ComposeService.setShortNameFallback (state.shortNameFallback);

            var browser = WebAppBrowser.resolve (state.webAppBrowser);
            if (browser == null) {
                browser = WebAppBrowser.resolve ("");
            }
            if (browser != null && browser.id != state.webAppBrowser) {
                state.webAppBrowser = browser.id;
                state.saveSettings ();
                ComposeDeck.rewriteAppShortcuts ();
            } else if (browser == null && state.webAppBrowser != "") {
                state.webAppBrowser = "";
                state.saveSettings ();
            }

            ComposeDeck.state.selectedApp = null;
            discoverApps();

            Timeout.add_seconds(1, () => {
                int64 now = GLib.get_monotonic_time() / 1000 / 1000;
                if (now - ComposeDeck.lastPoll >= ComposeDeck.state.refreshInterval) {
                    ComposeDeck.lastPoll = now;
                    discoverApps();
                }
                return true;
            });
        }

        /*
         * Changes the engine preference and rediscovers apps. Called from
         * Settings when the user pins Podman or Docker.
         */
        public static void setContainerEngine (string engine) {
            ComposeDeck.state.containerEngine = engine;
            ComposeDeck.state.saveSettings ();
            ComposeService.setPreferredEngine (engine);
            ComposeDeck.discoverApps ();
        }

        /*
         * Changes the short-name fallback registry. Called from Settings;
         * empty disables the fallback. Takes effect on the next compose
         * run, so no rediscovery is needed.
         */
        public static void setShortNameFallback (string registry) {
            string normalized = registry.strip ().down ();
            if (normalized != "" && !ComposeService.isRegistryHost (normalized)) return;
            ComposeDeck.state.shortNameFallback = normalized;
            ComposeDeck.state.saveSettings ();
            ComposeService.setShortNameFallback (normalized);
        }

        /*
         * Blocking discovery: scans ~/Apps/ and queries the container engine
         * for every app. Always runs off the GTK main thread. reachable is
         * false when the engine could not be queried; failedPaths then names
         * the apps whose last known state must be kept.
         */
        private static bool fetchApps (out List<ComposeApp> apps, HashTable<string, bool> failedPaths) {
            apps = new List<ComposeApp> ();
            string appsDir = ComposeDeck.state.appsDir;

            // Probe the engine once; if it's unreachable every app looks empty.
            bool reachable = ComposeService.ensureService();
            string? sock = reachable ? ComposeService.activeSocketPath() : null;

            // One unfiltered container list serves every app; each app
            // picks its own containers from the origin labels below.
            bool queryOk = false;
            var allContainers = ComposeService.listContainers (sock, out queryOk);

            try {
                var handle = Dir.open(appsDir);
                string? entry;
                while ((entry = handle.read_name()) != null) {
                    if (entry == null || entry.has_prefix("."))
                        continue;
                    string path = appsDir + "/" + entry;
                    var file = File.new_for_path(path);
                    if (file.query_file_type(FileQueryInfoFlags.NOFOLLOW_SYMLINKS) != FileType.DIRECTORY)
                        continue;

                    string[] composeNames = {
                        "compose.yaml", "compose.yml",
                        "docker-compose.yaml", "docker-compose.yml"
                    };
                    bool hasCompose = false;
                    foreach (var composeName in composeNames) {
                        if (File.new_for_path(path + "/" + composeName).query_exists()) {
                            hasCompose = true;
                            break;
                        }
                    }
                    if (!hasCompose)
                        continue;

                    if (!queryOk) failedPaths.insert (path, true);

                    // Services declared in the compose files but with no
                    // container yet, so they can be surfaced and created.
                    var declared = ComposeDeck.scanServiceNames (path);
                    var declaredNames = new HashTable<string, bool> (str_hash, str_equal);
                    foreach (var name in declared) declaredNames.insert (name, true);

                    var services = ComposeDeck.selectAppContainers (allContainers, path);

                    // Containers whose service is no longer in the compose
                    // file are orphans; keep them visible until removed.
                    int orphanCount = 0;
                    foreach (var svc in services) {
                        if (declared.length() == 0 || svc.containerName == "")
                            continue;
                        if (declaredNames.contains (svc.name))
                            continue;
                        svc.orphan = true;
                        orphanCount++;
                    }

                    var existingNames = new HashTable<string, bool> (str_hash, str_equal);
                    foreach (var svc in services) existingNames.insert (svc.name, true);
                    foreach (var name in declared) {
                        if (!existingNames.contains (name)) {
                            var missing = new AppService (name, false);
                            missing.statusText = "Not created";
                            services.append (missing);
                        }
                    }

                    // Declared image and ports for services the engine
                    // knows nothing about yet, so a never-run app still
                    // shows checkable rows and shortcut actions.
                    ComposeDeck.enrichDeclaredServices (path, services);

                    int runningCount = 0;
                    foreach (var svc in services) {
                        if (svc.running) runningCount++;
                    }
                    bool anyRunning = runningCount > 0;
                    var app = new ComposeApp(entry, path, anyRunning);

                    // The live project label when anything runs, the file
                    // fallback for dormant apps.
                    string projectName = "";
                    foreach (var svc in services) {
                        if (svc.projectLabel != "") {
                            projectName = svc.projectLabel;
                            break;
                        }
                    }
                    if (projectName == "") projectName = ComposeDeck.composeProjectName (path);
                    app.projectName = projectName;
                    app.runningCount = runningCount;
                    app.serviceCount = (int) services.length();
                    app.orphanCount = orphanCount;
                    app.services = (owned) services;
                    app.services.sort ((a, b) => {
                        if (a.name < b.name) return -1;
                        if (a.name > b.name) return 1;
                        return 0;
                    });

                    // Reorder by compose file order; unknown services stay
                    // in the alphabetical fallback order.
                    if (declared.length() > 0) {
                        var ordered = new List<AppService> ();
                        var used = new HashTable<string, bool> (str_hash, str_equal);
                        foreach (var name in declared) {
                            foreach (var svc in app.services) {
                                if (svc.name == name && !used.contains (name)) {
                                    ordered.append (svc);
                                    used.insert (name, true);
                                    break;
                                }
                            }
                        }
                        foreach (var svc in app.services) {
                            if (!used.contains (svc.name)) ordered.append (svc);
                        }
                        app.services = (owned) ordered;
                    }

                    ComposeDeck.refreshAppEnvironment (app);

                    apps.append(app);
                }
            } catch (Error e) {
                // ~/Apps/ may not exist yet
            }

            apps.sort((a, b) => {
                if (a.name < b.name) return -1;
                if (a.name > b.name) return 1;
                return 0;
            });
            return reachable;
        }

        /*
         * The compose file ComposeDeck uses for an app folder, or null when
         * the folder has none.
         */
        private static string? composeFilePath (string path) {
            string[] composeNames = {
                "compose.yaml", "compose.yml",
                "docker-compose.yaml", "docker-compose.yml"
            };
            foreach (var composeName in composeNames) {
                string candidate = path + "/" + composeName;
                if (File.new_for_path(candidate).query_exists ()) {
                    return candidate;
                }
            }
            return null;
        }

        /*
         * Reads the top-level "name:" from the compose file, falling back to
         * the folder name. Podman and Docker label containers with this
         * project name.
         */
        private static string composeProjectName (string path) {
            string fallback = GLib.Path.get_basename(path).down();
            string? filePath = ComposeDeck.composeFilePath (path);
            if (filePath == null) return fallback;

            try {
                string text;
                GLib.FileUtils.get_contents (filePath, out text);
                foreach (var rawLine in text.split ("\n")) {
                    if (rawLine.length == 0) continue;
                    // Only top-level keys: no leading whitespace.
                    if (rawLine[0] == ' ' || rawLine[0] == '\t') continue;
                    if (!rawLine.has_prefix ("name")) continue;
                    int colon = rawLine.index_of (":");
                    if (colon < 0) continue;
                    if (rawLine.substring (0, colon).strip () != "name") continue;
                    string value = rawLine.substring (colon + 1).strip ();
                    int comment = value.index_of (" #");
                    if (comment >= 0) value = value.substring (0, comment).strip ();
                    if (value.length >= 2) {
                        if ((value[0] == '"' && value[value.length - 1] == '"') ||
                            (value[0] == '\'' && value[value.length - 1] == '\'')) {
                            value = value.substring (1, value.length - 2);
                        }
                    }
                    if (value != "") return value;
                }
            } catch (Error e) {
                // Fall back to the folder name.
            }
            return fallback;
        }

        /*
         * Service names in one compose file, in file order. Only the
         * top-level `services:` keys are read; nothing is resolved.
         */
        private static GLib.List<string> scanFileServiceNames (string file) {
            var names = new GLib.List<string> ();
            try {
                string text;
                GLib.FileUtils.get_contents (file, out text);
                bool inServices = false;
                int serviceIndent = -1;
                foreach (var line in text.split ("\n")) {
                    string trimmed = line.strip ();
                    if (trimmed == "" || trimmed.has_prefix ("#")) continue;

                    int indent = 0;
                    while (indent < line.length && line[indent] == ' ') indent++;

                    if (!inServices) {
                        if (line.has_prefix ("services:")) inServices = true;
                        continue;
                    }
                    if (indent == 0) break;
                    if (serviceIndent < 0) serviceIndent = indent;
                    if (indent != serviceIndent) continue;

                    int colon = trimmed.index_of (":");
                    if (colon <= 0) continue;
                    string name = trimmed.substring (0, colon).strip ();
                    if (name == "") continue;
                    names.append (name);
                }
            } catch (Error e) {
                // Ignore; no names from this file.
            }
            return names;
        }

        /*
         * Service names for one app in file order: the main compose
         * file plus its includes, deduplicated. This is the only
         * thing ComposeDeck still reads from compose files besides
         * finding them; everything else comes from the engine.
         */
        private static GLib.List<string> scanServiceNames (string path) {
            var names = new GLib.List<string> ();
            var seen = new HashTable<string, bool> (str_hash, str_equal);
            string? filePath = ComposeDeck.composeFilePath (path);
            if (filePath == null) return names;
            foreach (var file in ComposeDeck.composeModelFiles (path, filePath)) {
                foreach (var name in ComposeDeck.scanFileServiceNames (file)) {
                    if (seen.contains (name)) continue;
                    seen.insert (name, true);
                    names.append (name);
                }
            }
            return names;
        }

        /*
         * Compose-declared config for services that have no container
         * yet (and for stopped containers that publish nothing): image
         * and ports read from the compose files with .env substitution,
         * so a never-run app still shows something checkable and its
         * ports still offer Add shortcut.
         */
        private static HashTable<string, string> composeEnvMap (string appPath) {
            var map = new HashTable<string, string> (str_hash, str_equal);
            string? loadError;
            var document = Logic.EnvDocument.load (Logic.EnvDocument.envPath (appPath), out loadError);
            foreach (var line in document.entries ()) {
                map.insert (line.key, line.value);
            }
            return map;
        }

        /*
         * Removes a trailing " # comment" that is not inside single or
         * double quotes, so compose scalars parse without their comment.
         */
        private static string stripComposeComment (string text) {
            bool inSingle = false;
            bool inDouble = false;
            for (int i = 0; i < text.length; i++) {
                char ch = text[i];
                if (ch == '\'' && !inDouble) {
                    if (i + 1 < text.length && text[i + 1] == '\'') {
                        i++;
                        continue;
                    }
                    inSingle = !inSingle;
                } else if (ch == '"' && !inSingle) {
                    if (i > 0 && text[i - 1] == '\\') continue;
                    inDouble = !inDouble;
                } else if (ch == '#' && !inSingle && !inDouble) {
                    if (i > 0 && (text[i - 1] == ' ' || text[i - 1] == '\t')) {
                        return text.substring (0, i).strip ();
                    }
                }
            }
            return text.strip ();
        }

        private static string unquoteComposeScalar (string text) {
            string trimmed = text.strip ();
            if (trimmed.length >= 2) {
                if ((trimmed[0] == '"' && trimmed[trimmed.length - 1] == '"') ||
                    (trimmed[0] == '\'' && trimmed[trimmed.length - 1] == '\'')) {
                    return trimmed.substring (1, trimmed.length - 2);
                }
            }
            return trimmed;
        }

        /*
         * Expands $VAR, ${VAR}, ${VAR:-default}, ${VAR-default},
         * ${VAR:?err}, ${VAR?err}, ${VAR:+alt} and $$ from the app's
         * .env values with the process environment as fallback.
         */
        private static string substituteComposeEnv (string text, HashTable<string, string> env) {
            if (text == "" || text.index_of ("$") < 0) return text;
            var output = new StringBuilder ();
            int i = 0;
            while (i < text.length) {
                char ch = text[i];
                if (ch != '$') {
                    output.append_c (ch);
                    i++;
                    continue;
                }
                if (i + 1 < text.length && text[i + 1] == '$') {
                    output.append_c ('$');
                    i += 2;
                    continue;
                }
                if (i + 1 < text.length && text[i + 1] == '{') {
                    int end = text.index_of ("}", i + 2);
                    if (end < 0) {
                        output.append_c (ch);
                        i++;
                        continue;
                    }
                    string inner = text.substring (i + 2, end - (i + 2));
                    int vn = 0;
                    while (vn < inner.length) {
                        char c = inner[vn];
                        if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
                            (c >= '0' && c <= '9') || c == '_') {
                            vn++;
                        } else {
                            break;
                        }
                    }
                    string varName = inner.substring (0, vn);
                    string rest = vn < inner.length ? inner.substring (vn) : "";
                    string? stored = null;
                    if (env.contains (varName)) stored = env.lookup (varName);
                    else stored = Environment.get_variable (varName);
                    string currentValue = stored ?? "";
                    string replacement = currentValue;
                    if (rest.has_prefix (":-")) {
                        string dflt = rest.substring (2);
                        if (replacement == "") {
                            replacement = ComposeDeck.substituteComposeEnv (dflt, env);
                        }
                    } else if (rest.has_prefix ("-")) {
                        string dflt = rest.substring (1);
                        if (stored == null) {
                            replacement = ComposeDeck.substituteComposeEnv (dflt, env);
                        }
                    } else if (rest.has_prefix (":+") || rest.has_prefix ("+")) {
                        int plus = rest.index_of ("+");
                        string alt = plus >= 0 ? rest.substring (plus + 1) : "";
                        bool useColon = rest.has_prefix (":");
                        bool isSet = stored != null;
                        bool nonEmpty = currentValue != "";
                        if ((useColon && nonEmpty) || (!useColon && isSet)) {
                            replacement = ComposeDeck.substituteComposeEnv (alt, env);
                        } else {
                            replacement = "";
                        }
                    } else if (rest.has_prefix (":?") || rest.has_prefix ("?")) {
                        // Ignore the error text; use the value or empty.
                    }
                    output.append (replacement);
                    i = end + 1;
                    continue;
                } else {
                    int j = i + 1;
                    while (j < text.length) {
                        char c = text[j];
                        if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
                            (c >= '0' && c <= '9') || c == '_') {
                            j++;
                        } else {
                            break;
                        }
                    }
                    if (j == i + 1) {
                        output.append_c (ch);
                        i++;
                        continue;
                    }
                    string varName = text.substring (i + 1, j - (i + 1));
                    string? stored = null;
                    if (env.contains (varName)) stored = env.lookup (varName);
                    else stored = Environment.get_variable (varName);
                    output.append (stored ?? "");
                    i = j;
                    continue;
                }
            }
            return output.str;
        }

        /*
         * One compose scalar with comment stripping, env expansion
         * and quote removal.
         */
        private static string parseComposeScalar (string raw, HashTable<string, string> env) {
            string noComment = ComposeDeck.stripComposeComment (raw);
            string substituted = ComposeDeck.substituteComposeEnv (noComment, env);
            return ComposeDeck.unquoteComposeScalar (substituted.strip ());
        }

        private static bool isLongPortKey (string key) {
            return key == "target" || key == "published" || key == "host_ip" ||
                key == "protocol" || key == "mode" || key == "app_protocol";
        }

        private static bool portExists (AppService service, AppPort port) {
            foreach (var existing in service.ports) {
                if (existing.publicPort == port.publicPort &&
                    existing.privatePort == port.privatePort &&
                    existing.protocol == port.protocol) {
                    return true;
                }
            }
            return false;
        }

        /*
         * Short-syntax port ("8080:80", "127.0.0.1:8080:80/tcp",
         * "${PORT_WEB}:80", "80"). Ranges keep their first port; a
         * non-numeric host (an IP in a two-part entry) means no
         * published port. Null when the container port is unusable.
         */
        private static AppPort? parseShortPort (string raw, HashTable<string, string> env) {
            string noComment = ComposeDeck.stripComposeComment (raw).strip ();
            if (noComment == "") return null;
            string substituted = ComposeDeck.substituteComposeEnv (noComment, env).strip ();
            string text = ComposeDeck.unquoteComposeScalar (substituted.strip ());
            if (text == "") return null;
            string proto = "tcp";
            int slash = text.last_index_of ("/");
            if (slash >= 0) {
                proto = text.substring (slash + 1).strip ().down ();
                text = text.substring (0, slash).strip ();
                if (proto == "") proto = "tcp";
            }
            string[] parts = text.split (":");
            string hostPart = "";
            string contPart = "";
            if (parts.length == 1) {
                contPart = parts[0].strip ();
            } else if (parts.length == 2) {
                hostPart = parts[0].strip ();
                contPart = parts[1].strip ();
            } else if (parts.length >= 3) {
                hostPart = parts[parts.length - 2].strip ();
                contPart = parts[parts.length - 1].strip ();
            } else {
                return null;
            }
            int dash = hostPart.index_of ("-");
            if (dash >= 0) hostPart = hostPart.substring (0, dash).strip ();
            dash = contPart.index_of ("-");
            if (dash >= 0) contPart = contPart.substring (0, dash).strip ();
            int priv = 0;
            if (!int.try_parse (contPart, out priv)) return null;
            int pub = 0;
            if (hostPart != "") {
                if (!int.try_parse (hostPart, out pub)) pub = 0;
            }
            if (priv <= 0 || priv > 65535) return null;
            if (pub < 0 || pub > 65535) pub = 0;
            return new AppPort (pub, priv, proto);
        }

        /*
         * Long-syntax port ({target, published, protocol}) with env
         * expansion. Null when the target is unusable.
         */
        private static AppPort? buildLongPort (HashTable<string, string> fields, HashTable<string, string> env) {
            if (!fields.contains ("target")) return null;
            string targetRaw = fields.lookup ("target");
            string publishedRaw = fields.contains ("published") ? fields.lookup ("published") : "";
            string protocolRaw = fields.contains ("protocol") ? fields.lookup ("protocol") : "tcp";
            string targetText = ComposeDeck.unquoteComposeScalar (
                ComposeDeck.substituteComposeEnv (
                    ComposeDeck.stripComposeComment (targetRaw).strip (), env).strip ());
            string publishedText = ComposeDeck.unquoteComposeScalar (
                ComposeDeck.substituteComposeEnv (
                    ComposeDeck.stripComposeComment (publishedRaw).strip (), env).strip ());
            string proto = ComposeDeck.unquoteComposeScalar (
                ComposeDeck.substituteComposeEnv (
                    ComposeDeck.stripComposeComment (protocolRaw).strip (), env).strip ()).down ();
            if (proto == "") proto = "tcp";
            int priv = 0;
            if (!int.try_parse (targetText.strip (), out priv)) return null;
            int pub = 0;
            if (publishedText != "") {
                if (!int.try_parse (publishedText.strip (), out pub)) pub = 0;
            }
            if (priv <= 0 || priv > 65535) return null;
            if (pub < 0 || pub > 65535) pub = 0;
            return new AppPort (pub, priv, proto);
        }

        /*
         * Fills image and ports for services the engine knows nothing
         * about yet (and for stopped containers that publish nothing)
         * from the compose files. Existing engine values are never
         * overwritten; declared values only fill the gaps.
         */
        private static void enrichDeclaredServices (string appPath, GLib.List<AppService> services) {
            if (services.length () == 0) return;
            var byName = new HashTable<string, AppService> (str_hash, str_equal);
            var livePorts = new HashTable<string, bool> (str_hash, str_equal);
            foreach (var svc in services) {
                if (!byName.contains (svc.name)) byName.insert (svc.name, svc);
                if (svc.ports.length () > 0) livePorts.insert (svc.name, true);
            }
            var env = ComposeDeck.composeEnvMap (appPath);
            string? filePath = ComposeDeck.composeFilePath (appPath);
            if (filePath == null) return;
            foreach (var file in ComposeDeck.composeModelFiles (appPath, filePath)) {
                ComposeDeck.parseComposeFileForEnrichment (file, env, byName, livePorts);
            }
        }

        /*
         * Reads one compose file's image:, build: and ports: for the
         * services in byName. Best-effort YAML: indentation decides
         * structure, quotes and ${VAR} are resolved, long-syntax ports
         * are collected across their indented continuation lines.
         * Services in livePorts already publish from the engine, so
         * declared ports never mix with live ones.
         */
        private static void parseComposeFileForEnrichment (string file, HashTable<string, string> env, HashTable<string, AppService> byName, HashTable<string, bool> livePorts) {
            try {
                string text;
                GLib.FileUtils.get_contents (file, out text);
                bool inServices = false;
                int serviceIndent = -1;
                string? current = null;
                bool inPorts = false;
                int portsIndent = -1;
                bool inBuild = false;
                int buildIndent = -1;
                string buildContext = "";
                HashTable<string, string>? pendingLong = null;
                int pendingIndent = -1;

                foreach (var line in text.split ("\n")) {
                    string trimmed = line.strip ();
                    if (trimmed == "" || trimmed.has_prefix ("#")) continue;
                    int indent = 0;
                    while (indent < line.length && line[indent] == ' ') indent++;

                    if (!inServices) {
                        if (indent == 0) {
                            int marker = line.index_of (":");
                            if (marker >= 0 && line.substring (0, marker).strip () == "services") {
                                inServices = true;
                            }
                        }
                        continue;
                    }
                    if (indent == 0) {
                        if (pendingLong != null && current != null) {
                            var flushed = byName.lookup (current);
                            if (flushed != null) {
                                var built = ComposeDeck.buildLongPort (pendingLong, env);
                                if (built != null && current != null && !livePorts.contains (current) && !ComposeDeck.portExists (flushed, built)) {
                                    flushed.ports.append (built);
                                }
                            }
                            pendingLong = null;
                        }
                        if (current != null && buildContext != "") {
                            var flushed = byName.lookup (current);
                            if (flushed != null && flushed.image == "") {
                                flushed.image = "build: " + buildContext;
                            }
                        }
                        break;
                    }
                    if (serviceIndent < 0) {
                        int colon = trimmed.index_of (":");
                        if (indent > 0 && colon > 0) {
                            string name = ComposeDeck.unquoteComposeScalar (
                                ComposeDeck.stripComposeComment (trimmed.substring (0, colon).strip ()));
                            if (name != "" && !name.contains (" ") && !name.contains ("\t")) {
                                serviceIndent = indent;
                                current = name;
                                inPorts = false;
                                inBuild = false;
                                buildContext = "";
                                pendingLong = null;
                            }
                        }
                        continue;
                    }
                    if (indent == serviceIndent) {
                        int colon = trimmed.index_of (":");
                        if (colon > 0) {
                            if (pendingLong != null && current != null) {
                                var flushed = byName.lookup (current);
                                if (flushed != null) {
                                    var built = ComposeDeck.buildLongPort (pendingLong, env);
                                    if (built != null && current != null && !livePorts.contains (current) && !ComposeDeck.portExists (flushed, built)) {
                                        flushed.ports.append (built);
                                    }
                                }
                                pendingLong = null;
                            }
                            if (current != null && buildContext != "") {
                                var flushed = byName.lookup (current);
                                if (flushed != null && flushed.image == "") {
                                    flushed.image = "build: " + buildContext;
                                }
                            }
                            string name = ComposeDeck.unquoteComposeScalar (
                                ComposeDeck.stripComposeComment (trimmed.substring (0, colon).strip ()));
                            if (name != "") {
                                current = name;
                                inPorts = false;
                                inBuild = false;
                                buildContext = "";
                                pendingLong = null;
                            }
                        }
                        continue;
                    }
                    if (current == null || indent <= serviceIndent) continue;

                    if (inBuild) {
                        if (indent <= buildIndent) {
                            inBuild = false;
                        } else {
                            if (!trimmed.has_prefix ("-")) {
                                int marker = trimmed.index_of (":");
                                if (marker > 0) {
                                    string buildKey = trimmed.substring (0, marker).strip ();
                                    string buildValRaw = trimmed.substring (marker + 1);
                                    if (buildKey == "context") {
                                        string buildVal = ComposeDeck.parseComposeScalar (buildValRaw, env);
                                        if (buildVal != "") buildContext = buildVal;
                                    }
                                }
                            }
                            continue;
                        }
                    }

                    if (inPorts) {
                        if (indent <= portsIndent) {
                            if (pendingLong != null && current != null) {
                                var flushed = byName.lookup (current);
                                if (flushed != null) {
                                    var built = ComposeDeck.buildLongPort (pendingLong, env);
                                    if (built != null && current != null && !livePorts.contains (current) && !ComposeDeck.portExists (flushed, built)) {
                                        flushed.ports.append (built);
                                    }
                                }
                                pendingLong = null;
                            }
                            inPorts = false;
                        } else {
                            if (trimmed.has_prefix ("-")) {
                                if (pendingLong != null && current != null) {
                                    var flushed = byName.lookup (current);
                                    if (flushed != null) {
                                        var built = ComposeDeck.buildLongPort (pendingLong, env);
                                        if (built != null && current != null && !livePorts.contains (current) && !ComposeDeck.portExists (flushed, built)) {
                                            flushed.ports.append (built);
                                        }
                                    }
                                    pendingLong = null;
                                }
                                string itemRaw = ComposeDeck.stripComposeComment (trimmed.substring (1).strip ());
                                if (itemRaw == "") {
                                    pendingLong = new HashTable<string, string> (str_hash, str_equal);
                                    pendingIndent = indent;
                                } else {
                                    int marker = itemRaw.index_of (":");
                                    string itemKey = marker >= 0 ? itemRaw.substring (0, marker).strip () : "";
                                    if (marker > 0 && ComposeDeck.isLongPortKey (itemKey)) {
                                        pendingLong = new HashTable<string, string> (str_hash, str_equal);
                                        pendingIndent = indent;
                                        string itemVal = itemRaw.substring (marker + 1);
                                        pendingLong.insert (itemKey, ComposeDeck.stripComposeComment (itemVal).strip ());
                                    } else {
                                        var target = byName.lookup (current);
                                        if (target != null) {
                                            var parsed = ComposeDeck.parseShortPort (itemRaw, env);
                                            if (parsed != null && current != null && !livePorts.contains (current) && !ComposeDeck.portExists (target, parsed)) {
                                                target.ports.append (parsed);
                                            }
                                        }
                                    }
                                }
                                continue;
                            } else {
                                if (pendingLong != null && indent > pendingIndent) {
                                    int marker = trimmed.index_of (":");
                                    if (marker > 0) {
                                        string contKey = trimmed.substring (0, marker).strip ();
                                        string contVal = trimmed.substring (marker + 1);
                                        pendingLong.insert (contKey, ComposeDeck.stripComposeComment (contVal).strip ());
                                    }
                                }
                                continue;
                            }
                        }
                    }

                    if (trimmed.has_prefix ("-")) continue;
                    int propColon = trimmed.index_of (":");
                    if (propColon <= 0) continue;
                    string propKey = trimmed.substring (0, propColon).strip ();
                    string propValRaw = trimmed.substring (propColon + 1);
                    if (propKey == "image") {
                        var target = byName.lookup (current);
                        if (target != null && target.image == "") {
                            string parsed = ComposeDeck.parseComposeScalar (propValRaw, env);
                            if (parsed != "") target.image = parsed;
                        }
                    } else if (propKey == "build") {
                        string probe = ComposeDeck.stripComposeComment (propValRaw).strip ();
                        if (probe != "") {
                            string parsed = ComposeDeck.parseComposeScalar (propValRaw, env);
                            if (parsed != "") buildContext = parsed;
                            inBuild = false;
                        } else {
                            inBuild = true;
                            buildIndent = indent;
                            buildContext = "";
                        }
                    } else if (propKey == "ports") {
                        string inline = ComposeDeck.stripComposeComment (propValRaw).strip ();
                        if (inline != "") {
                            string inner = inline;
                            if (inner.has_prefix ("[") && inner.has_suffix ("]")) {
                                inner = inner.substring (1, inner.length - 2);
                            }
                            foreach (var part in inner.split (",")) {
                                string candidate = part.strip ();
                                if (candidate == "") continue;
                                var target = byName.lookup (current);
                                if (target == null) continue;
                                var parsed = ComposeDeck.parseShortPort (candidate, env);
                                if (parsed != null && current != null && !livePorts.contains (current) && !ComposeDeck.portExists (target, parsed)) {
                                    target.ports.append (parsed);
                                }
                            }
                            inPorts = false;
                        } else {
                            inPorts = true;
                            portsIndent = indent;
                            pendingLong = null;
                        }
                    }
                }

                if (pendingLong != null && current != null) {
                    var flushed = byName.lookup (current);
                    if (flushed != null) {
                        var built = ComposeDeck.buildLongPort (pendingLong, env);
                        if (built != null && current != null && !livePorts.contains (current) && !ComposeDeck.portExists (flushed, built)) {
                            flushed.ports.append (built);
                        }
                    }
                }
                if (current != null && buildContext != "") {
                    var flushed = byName.lookup (current);
                    if (flushed != null && flushed.image == "") {
                        flushed.image = "build: " + buildContext;
                    }
                }
            } catch (Error e) {
                // Declared config is best-effort; engine state stays.
            }
        }


        /*
         * A Podman-only override document passed on stdin (-f -) so the
         * shared compose file stays free of engine-specific keys. Carries
         * keep-id for every declared service so bind-mounted project files
         * stay owned by the invoking user. Null when no services could be
         * scanned; Docker never sees it.
         */
        public static string? composeOverrideStdin (string path) {
            var names = ComposeDeck.scanServiceNames (path);
            if (names.length () == 0) return null;
            var text = new StringBuilder ("services:\n");
            foreach (var name in names) {
                text.append ("  %s:\n".printf (name));
                text.append ("    userns_mode: keep-id\n");
            }
            return text.str;
        }

        /*
         * Whether an engine container belongs to one app directory:
         * any of its compose files lives there, or it runs with that
         * directory as its working directory.
         */
        private static bool originMatches (AppService svc, string path, string filePath) {
            if (svc.workingDir != "" && svc.workingDir == path) return true;
            if (svc.configFiles == "") return false;
            foreach (var entry in svc.configFiles.split (",")) {
                string file = entry.strip ();
                if (file == "") continue;
                if (file == filePath) return true;
                if (GLib.Path.get_dirname (file) == path) return true;
            }
            return false;
        }

        /*
         * Splits the engine's container list into one app's services.
         * Origin labels decide; engines without them simply show
         * their services as not created.
         */
        private static GLib.List<AppService> selectAppContainers (GLib.List<AppService> all, string path) {
            var mine = new GLib.List<AppService> ();
            string? filePath = ComposeDeck.composeFilePath (path);
            if (filePath == null) return mine;
            foreach (var svc in all) {
                if (ComposeDeck.originMatches (svc, path, filePath)) mine.append (svc);
            }
            return mine;
        }

        /*
         * The files the engines merge into one model for this app: the
         * main compose file plus everything its top-level `include:`
         * names. Relative paths resolve against the app directory,
         * matching compose itself.
         */
        private static GLib.List<string> composeModelFiles (string path, string filePath) {
            var files = new GLib.List<string> ();
            files.append (filePath);
            try {
                string text;
                GLib.FileUtils.get_contents (filePath, out text);
                bool inInclude = false;
                foreach (var line in text.split ("\n")) {
                    if (line.length == 0) continue;
                    if (line[0] != ' ' && line[0] != '\t') {
                        inInclude = (line == "include:");
                        continue;
                    }
                    if (!inInclude) continue;
                    string trimmed = line.strip ();
                    if (!trimmed.has_prefix ("-")) continue;
                    string item = trimmed.substring (1).strip ();
                    if (item.has_prefix ("path:")) {
                        item = item.substring (5).strip ();
                    }
                    int comment = item.index_of (" #");
                    if (comment >= 0) item = item.substring (0, comment).strip ();
                    if (item.length >= 2 && item.has_prefix ("\"") && item.has_suffix ("\"")) {
                        item = item.substring (1, item.length - 2);
                    } else if (item.length >= 2 && item.has_prefix ("'") && item.has_suffix ("'")) {
                        item = item.substring (1, item.length - 2);
                    }
                    if (item == "") continue;
                    if (item.has_prefix ("/")) {
                        files.append (item);
                    } else {
                        files.append (path + "/" + item);
                    }
                }
            } catch (Error e) {
                // The main file alone still identifies the model.
            }
            return files;
        }

        /*
         * Produces the filename-safe part of a published shortcut name.
         */
        public static string shortcutSlug (string value) {
            string lower = value.down();
            var safe = new StringBuilder();
            for (int i = 0; i < lower.length; i++) {
                char ch = lower[i];
                if ((ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') || ch == '-' || ch == '.') {
                    safe.append_c(ch);
                } else {
                    safe.append_c('-');
                }
            }
            return safe.str;
        }

        /*
         * The basename of the managed shortcut file for one app and port.
         */
        public static string portShortcutFileName (string appName, uint port) {
            return "composedeck-%s-%u.desktop".printf(ComposeDeck.shortcutSlug(appName), port);
        }

        /*
         * A bundled icon to prefill the shortcut dialog: well-known
         * filenames inside the app folder, most specific first —
         * icon-<service>-<port>, then icon-<service>, then plain
         * icon, each preferring SVG over PNG. The container port is
         * the stable number the app author knows, so the match
         * survives host-port reallocation.
         */
        public static string probeAppIcon (string appPath, string service, int containerPort) {
            string[] candidates;
            if (service != "" && containerPort > 0) {
                candidates = {
                    "icon-%s-%d.svg".printf (service, containerPort),
                    "icon-%s-%d.png".printf (service, containerPort),
                    "icon-%s.svg".printf (service),
                    "icon-%s.png".printf (service),
                    "icon.svg",
                    "icon.png"
                };
            } else if (service != "") {
                candidates = {
                    "icon-%s.svg".printf (service),
                    "icon-%s.png".printf (service),
                    "icon.svg",
                    "icon.png"
                };
            } else {
                candidates = { "icon.svg", "icon.png" };
            }
            foreach (var file in candidates) {
                string candidate = appPath + "/" + file;
                if (File.new_for_path (candidate).query_exists ()) {
                    return candidate;
                }
            }
            return "";
        }

        private static bool isPortText (string text) {
            if (text == "") return false;
            for (int i = 0; i < text.length; i++) {
                if (text[i] < '0' || text[i] > '9') return false;
            }
            return true;
        }

        /*
         * Returns every shortcut ComposeDeck published for an app. The
         * managed files are named composedeck-<app>-<port>.desktop.
         */
        public static GLib.List<AppShortcut> listAppShortcuts (ComposeApp app) {
            var result = new GLib.List<AppShortcut>();
            string dirPath = Environment.get_home_dir() + "/.local/share/applications";
            string prefix = "composedeck-" + ComposeDeck.shortcutSlug(app.name) + "-";

            try {
                var handle = Dir.open(dirPath);
                string? entry;
                while ((entry = handle.read_name()) != null) {
                    if (!entry.has_prefix(prefix) || !entry.has_suffix(".desktop")) continue;
                    string portText = entry.substring(prefix.length, entry.length - prefix.length - 8);
                    if (!ComposeDeck.isPortText(portText)) continue;

                    uint port = uint.parse(portText);
                    var shortcut = AppShortcut.load(dirPath + "/" + entry, port);
                    if (shortcut != null) {
                        result.append(shortcut);
                    }
                }
            } catch (Error e) {
                // The applications folder may not exist yet.
            }

            result.sort((a, b) => {
                if (a.port != b.port) return (int) a.port - (int) b.port;
                return strcmp(a.name, b.name);
            });
            return result;
        }

        /*
         * Builds a managed shortcut entry that opens the URL in app mode.
         */
        public static string buildOwnBrowserShortcut (WebAppBrowser browser, string name, string icon, string url, string fileBase) {
            string safeName = name.replace ("\n", " ").replace ("\r", " ");
            string safeUrl = url.replace ("\"", "%22").replace ("\n", "");
            string safeIcon = icon.replace ("\n", " ").replace ("\r", " ");

            string execLine;
            string wmClass = "";
            if (browser.profileMode) {
                execLine = browser.buildExec (safeUrl, fileBase);
                wmClass = browser.profilePrefix + GLib.Checksum.compute_for_string (GLib.ChecksumType.SHA1, safeName);
            } else {
                execLine = browser.buildExec (safeUrl, "");
            }

            string content = "[Desktop Entry]\n" +
                "Version=1.0\n" +
                "Type=Application\n" +
                "Name=%s\n".printf (safeName) +
                "Comment=Open %s\n".printf (safeName) +
                "Exec=%s\n".printf (execLine) +
                "Icon=%s\n".printf (safeIcon) +
                "Terminal=false\n" +
                "Categories=Network;\n" +
                "X-ComposeDeck-OpenInOwnBrowser=true\n";
            if (wmClass != "") {
                content += "StartupWMClass=%s\n".printf (wmClass);
            }
            return content;
        }

        /*
         * Directories that may contain GNOME Web app profiles.
         */
        private static string[] profileBases () {
            string home = Environment.get_home_dir ();
            return {
                home + "/.local/share",
                home + "/.cache",
                home + "/.config",
                home + "/.var/app/org.gnome.Epiphany/data",
                home + "/.var/app/org.gnome.Epiphany/cache",
                home + "/.var/app/org.gnome.Epiphany/config",
                home + "/.var/app/org.gnome.Ephemeral/data",
                home + "/.var/app/org.gnome.Ephemeral/cache",
                home + "/.var/app/org.gnome.Ephemeral/config"
            };
        }

        /*
         * Builds the legacy app/port segment used by the old portal layout.
         */
        public static string legacySegment (string appName, uint port) {
            string lower = appName.down ();
            var safe = new StringBuilder ();
            for (int i = 0; i < lower.length; i++) {
                char ch = lower[i];
                if ((ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9')) {
                    safe.append_c (ch);
                } else {
                    safe.append_c ('_');
                }
            }
            return safe.str + "_" + port.to_string ();
        }

        private static void deleteRecursively (File file) {
            try {
                if (file.query_file_type (GLib.FileQueryInfoFlags.NOFOLLOW_SYMLINKS, null) != GLib.FileType.DIRECTORY) {
                    file.delete (null);
                    return;
                }
                var enumerator = file.enumerate_children (
                    "standard::name,standard::type",
                    GLib.FileQueryInfoFlags.NOFOLLOW_SYMLINKS, null);
                GLib.FileInfo? info;
                while ((info = enumerator.next_file (null)) != null) {
                    var child = file.get_child (info.get_name ());
                    if (info.get_file_type () == GLib.FileType.DIRECTORY) {
                        ComposeDeck.deleteRecursively (child);
                    } else {
                        try {
                            child.delete (null);
                        } catch (Error e) {
                            // Ignore individual files.
                        }
                    }
                }
                enumerator.close (null);
                file.delete (null);
            } catch (Error e) {
                // Ignore.
            }
        }

        /*
         * Removes legacy portal files and profiles for one app/port.
         */
        public static void cleanupLegacyPortalEntriesFor (string segment) {
            string home = Environment.get_home_dir ();
            string[] dirs = {
                home + "/.local/share/applications",
                home + "/.local/share/xdg-desktop-portal/applications"
            };
            string[] prefixes = {
                "org.gnome.Epiphany.WebApp_",
                "org.gnome.Ephemeral.WebApp_"
            };

            foreach (var dirPath in dirs) {
                foreach (var prefix in prefixes) {
                    var file = File.new_for_path (dirPath + "/" + prefix + "composedeck_" + segment + ".desktop");
                    if (!file.query_exists ()) continue;
                    try {
                        file.delete (null);
                    } catch (Error e) {
                        // Ignore.
                    }
                }
            }

            foreach (var baseDir in ComposeDeck.profileBases ()) {
                foreach (var prefix in prefixes) {
                    var profile = File.new_for_path (baseDir + "/" + prefix + "composedeck_" + segment);
                    if (profile.query_exists ()) {
                        ComposeDeck.deleteRecursively (profile);
                    }
                }
            }
        }

        /*
         * Whether any managed shortcut already uses this display name.
         * Names stay free-form, but sharing one also shares the GNOME
         * Web profile behind it.
         */
        public static bool shortcutNameUsed (string name, string excludePath) {
            if (name == "") return false;
            string dirPath = Environment.get_home_dir () + "/.local/share/applications";
            try {
                var handle = Dir.open (dirPath);
                string? entry;
                while ((entry = handle.read_name ()) != null) {
                    if (!entry.has_prefix ("composedeck-") || !entry.has_suffix (".desktop")) continue;
                    string path = dirPath + "/" + entry;
                    if (path == excludePath) continue;
                    string rawText;
                    try {
                        GLib.FileUtils.get_contents (path, out rawText);
                    } catch (Error e) {
                        continue;
                    }
                    foreach (var line in rawText.split ("\n")) {
                        if (line.has_prefix ("Name=") && line.substring (5).strip () == name) {
                            return true;
                        }
                    }
                }
            } catch (Error e) {
                // Treat as unused.
            }
            return false;
        }

        /*
         * Whether another managed shortcut still uses the same web app name.
         */
        public static bool webAppProfileShared (string name, string excludePath) {
            if (name == "") return false;
            string dirPath = Environment.get_home_dir () + "/.local/share/applications";
            try {
                var handle = Dir.open (dirPath);
                string? entry;
                while ((entry = handle.read_name ()) != null) {
                    if (!entry.has_prefix ("composedeck-") || !entry.has_suffix (".desktop")) continue;
                    string path = dirPath + "/" + entry;
                    if (path == excludePath) continue;
                    string rawText;
                    try {
                        GLib.FileUtils.get_contents (path, out rawText);
                    } catch (Error e) {
                        continue;
                    }
                    string other = rawText;
                    if (!other.contains ("X-ComposeDeck-OpenInOwnBrowser=true")) continue;
                    if (!other.contains ("--application-mode")) continue;
                    foreach (var line in other.split ("\n")) {
                        if (line.has_prefix ("Name=") && line.substring (5).strip () == name) {
                            return true;
                        }
                    }
                }
            } catch (Error e) {
                // Treat as not shared.
            }
            return false;
        }

        /*
         * Removes the GNOME Web profile for a shortcut name.
         */
        public static void cleanupWebAppProfile (string name) {
            if (name == "") return;
            string hash = GLib.Checksum.compute_for_string (GLib.ChecksumType.SHA1, name);
            string[] prefixes = {
                "org.gnome.Epiphany.WebApp_",
                "org.gnome.Ephemeral.WebApp_"
            };
            foreach (var baseDir in ComposeDeck.profileBases ()) {
                foreach (var prefix in prefixes) {
                    var profile = File.new_for_path (baseDir + "/" + prefix + hash);
                    if (profile.query_exists ()) {
                        ComposeDeck.deleteRecursively (profile);
                    }
                }
            }
        }

        /*
         * Removes desktop entries left by the old GNOME Web portal layout.
         */
        public static void cleanupLegacyPortalEntries () {
            string home = Environment.get_home_dir ();
            string[] dirs = {
                home + "/.local/share/applications",
                home + "/.local/share/xdg-desktop-portal/applications"
            };
            string[] prefixes = {
                "org.gnome.Epiphany.WebApp_composedeck_",
                "org.gnome.Ephemeral.WebApp_composedeck_"
            };

            foreach (var dirPath in dirs) {
                try {
                    var handle = Dir.open (dirPath);
                    string? entry;
                    while ((entry = handle.read_name ()) != null) {
                        bool match = false;
                        foreach (var prefix in prefixes) {
                            if (entry.has_prefix (prefix)) {
                                match = true;
                                break;
                            }
                        }
                        if (!match) continue;
                        try {
                            File.new_for_path (dirPath + "/" + entry).delete (null);
                        } catch (Error e) {
                            // Ignore individual failures.
                        }
                    }
                } catch (Error e) {
                    // Directory may not exist.
                }
            }

            foreach (var baseDir in ComposeDeck.profileBases ()) {
                try {
                    var handle = Dir.open (baseDir);
                    string? entry;
                    while ((entry = handle.read_name ()) != null) {
                        bool match = false;
                        foreach (var prefix in prefixes) {
                            if (entry.has_prefix (prefix)) {
                                match = true;
                                break;
                            }
                        }
                        if (match) {
                            ComposeDeck.deleteRecursively (File.new_for_path (baseDir + "/" + entry));
                        }
                    }
                } catch (Error e) {
                    // Directory may not exist.
                }
            }
        }

        /*
         * Moves GNOME Web profile data when a shortcut's name changes.
         */
        public static void moveWebAppProfile (string oldName, string newName) {
            if (oldName == "" || newName == "" || oldName == newName) return;

            string oldHash = GLib.Checksum.compute_for_string (GLib.ChecksumType.SHA1, oldName);
            string newHash = GLib.Checksum.compute_for_string (GLib.ChecksumType.SHA1, newName);
            string[] prefixes = {
                "org.gnome.Epiphany.WebApp_",
                "org.gnome.Ephemeral.WebApp_"
            };
            foreach (var baseDir in ComposeDeck.profileBases ()) {
                foreach (var prefix in prefixes) {
                    var oldProfile = File.new_for_path (baseDir + "/" + prefix + oldHash);
                    var newProfile = File.new_for_path (baseDir + "/" + prefix + newHash);
                    if (!oldProfile.query_exists () || newProfile.query_exists ()) continue;
                    try {
                        oldProfile.move (newProfile, GLib.FileCopyFlags.NONE, null, null);
                    } catch (Error e) {
                        // Leave the old profile in place.
                    }
                }
            }
        }

        /*
         * Extracts the last quoted URL from a desktop Exec line.
         */
        public static string extractExecUrl (string line) {
            string last = "";
            int pos = 0;
            while (true) {
                int q1 = line.index_of ("\"", pos);
                if (q1 < 0) break;
                int q2 = line.index_of ("\"", q1 + 1);
                if (q2 < 0) break;
                last = line.substring (q1 + 1, q2 - q1 - 1);
                pos = q2 + 1;
            }
            int http = last.index_of ("http://");
            if (http < 0) http = last.index_of ("https://");
            if (http > 0) last = last.substring (http);
            return last;
        }

        /*
         * Rewrites all ComposeDeck-managed shortcuts that open in app mode
         * so they use the currently selected browser.
         */
        public static int rewriteAppShortcuts () {
            var state = ComposeDeck.state;
            var browser = WebAppBrowser.resolve (state.webAppBrowser);
            if (browser == null) {
                state.actionError = "No app-mode browser is available for the existing shortcuts.";
                state.changed ();
                return 0;
            }

            ComposeDeck.cleanupLegacyPortalEntries ();
            string dirPath = Environment.get_home_dir () + "/.local/share/applications";
            int updated = 0;

            try {
                var handle = Dir.open (dirPath);
                string? entry;
                while ((entry = handle.read_name ()) != null) {
                    if (!entry.has_prefix ("composedeck-") || !entry.has_suffix (".desktop")) continue;
                    string path = dirPath + "/" + entry;

                    string rawText;
                    try {
                        GLib.FileUtils.get_contents (path, out rawText);
                    } catch (Error e) {
                        continue;
                    }
                    string content = rawText;
                    if (!content.contains ("X-ComposeDeck-OpenInOwnBrowser=true")) continue;

                    string name = "";
                    string icon = "";
                    string url = "";
                    foreach (var line in content.split ("\n")) {
                        if (line.has_prefix ("Name=")) {
                            name = line.substring (5).strip ();
                        } else if (line.has_prefix ("Icon=")) {
                            icon = line.substring (5).strip ();
                        } else if (line.has_prefix ("Exec=")) {
                            url = ComposeDeck.extractExecUrl (line);
                        }
                    }
                    if (url == "") continue;
                    if (name == "") name = entry.substring (0, entry.length - 8);

                    string fileBase = entry.substring (0, entry.length - 8);
                    string newContent = ComposeDeck.buildOwnBrowserShortcut (browser, name, icon, url, fileBase);
                    if (newContent == content) continue;

                    try {
                        var file = File.new_for_path (path);
                        var stream = file.replace (null, false, GLib.FileCreateFlags.REPLACE_DESTINATION, null);
                        var data = new uint8[newContent.length];
                        for (int i = 0; i < newContent.length; i++) {
                            data[i] = (uint8) newContent[i];
                        }
                        stream.write_all (data, null);
                        stream.close (null);
                        if (!browser.profileMode && content.contains ("--application-mode") && name != ""
                            && !ComposeDeck.webAppProfileShared (name, path)) {
                            ComposeDeck.cleanupWebAppProfile (name);
                        }
                        updated++;
                    } catch (Error e) {
                        // Leave this shortcut unchanged.
                    }
                }
            } catch (Error e) {
                state.actionError = "Could not update the existing shortcuts.";
                state.changed ();
                return 0;
            }

            if (updated > 0) {
                state.actionSuccess = "Updated %d shortcut%s.".printf (updated, updated == 1 ? "" : "s");
                state.changed ();
            }
            return updated;
        }

        /*
         * Applies a completed discovery on the GTK main thread. Apps whose
         * engine query failed keep their previous object, so a transient
         * engine outage does not render every container as stopped.
         */
        private static void applyApps (List<ComposeApp> apps, HashTable<string, bool> failedPaths, bool reachable) {
            var previous = new HashTable<string, ComposeApp> (str_hash, str_equal);
            foreach (var app in ComposeDeck.state.apps) {
                previous.insert (app.path, app);
            }

            var merged = new List<ComposeApp> ();
            foreach (var app in apps) {
                ComposeApp? old = previous.lookup (app.path);
                if (old != null && failedPaths.contains (app.path)) {
                    merged.append (old);
                } else {
                    merged.append (app);
                }
            }

            ComposeDeck.state.apps = (owned) merged;
            ComposeDeck.state.engineReachable = reachable;
            ComposeDeck.state.lastUpdated = GLib.get_monotonic_time() / 1000 / 1000;

            string? selectedPath = (ComposeDeck.state.selectedApp != null) ? ComposeDeck.state.selectedApp.path : null;
            if (selectedPath != null) {
                ComposeApp? found = null;
                foreach (var app in ComposeDeck.state.apps) {
                    if (app.path == selectedPath) { found = app; break; }
                }
                ComposeDeck.state.selectedApp = found;
            }
        }

        private static GLib.Mutex refreshMutex;
        private static bool refreshInProgress = false;
        private static bool refreshQueued = false;

        /*
         * Refreshes apps on a worker thread. Discovery queries the engine
         * once per project, so keeping it off the GTK main thread is what
         * prevents a slow or wedged engine from freezing the window. Calls
         * made while a refresh is running collapse into one follow-up
         * refresh instead of piling up.
         */
        public static void discoverApps () {
            ComposeDeck.lastPoll = GLib.get_monotonic_time() / 1000 / 1000;
            ComposeDeck.refreshMutex.lock ();
            if (ComposeDeck.refreshInProgress) {
                ComposeDeck.refreshQueued = true;
                ComposeDeck.refreshMutex.unlock ();
                return;
            }
            ComposeDeck.refreshInProgress = true;
            ComposeDeck.refreshMutex.unlock ();

            new GLib.Thread<int> (null, () => {
                    var failedPaths = new HashTable<string, bool> (str_hash, str_equal);
                    List<ComposeApp> apps;
                    bool reachable = ComposeDeck.fetchApps (out apps, failedPaths);

                    bool scheduleAgain = false;
                    GLib.MainContext.default ().invoke (() => {
                        ComposeDeck.applyApps ((owned) apps, failedPaths, reachable);
                        ComposeDeck.state.changed ();

                        ComposeDeck.refreshMutex.lock ();
                        if (ComposeDeck.refreshQueued) {
                            ComposeDeck.refreshQueued = false;
                            scheduleAgain = true;
                        }
                        ComposeDeck.refreshInProgress = false;
                        ComposeDeck.refreshMutex.unlock ();

                        if (scheduleAgain) {
                            ComposeDeck.discoverApps ();
                        }
                        return false;
                    });
                    return 0;
            });
        }

        /*
         * Marks a user-triggered app action as running. The details page
         * renders its spinner and button visibility from this flag, and
         * the progress log renders title and streamed lines from it.
         * appLabel scopes the log: an app name for single-app actions,
         * "" for bulk actions shown everywhere.
         */
        private static void beginAppAction (string title, string appLabel) {
            ComposeDeck.state.actionInProgress = true;
            ComposeDeck.state.actionTitle = title;
            ComposeDeck.state.actionApp = appLabel;
            ComposeDeck.state.actionLog = "";
            ComposeDeck.state.actionError = null;
            ComposeDeck.state.actionSuccess = null;
            ComposeDeck.state.changed();
        }

        /*
         * Forwards one worker-thread log line to the GTK main thread,
         * where it is appended to State and surfaced via
         * action_log_changed without rebuilding the service list.
         */
        private static void pushLog (string line) {
            string text = line;
            GLib.MainContext.default ().invoke (() => {
                ComposeDeck.state.appendActionLog (text);
                return false;
            });
        }

        private static ComposeService.LogLineFunc makeLogger () {
            ComposeService.LogLineFunc logger = (line) => {
                ComposeDeck.pushLog (line);
            };
            return logger;
        }

        /*
         * Refreshes app state after an action and clears the in-progress
         * flag. The flag is held for a minimum time so that fast local
         * container actions still produce visible feedback.
         */
        private static void finishAppAction (int64 startedAt, string? error = null, string? success = null) {
            var failedPaths = new HashTable<string, bool> (str_hash, str_equal);
            List<ComposeApp> apps;
            bool reachable = ComposeDeck.fetchApps (out apps, failedPaths);

            GLib.MainContext.default ().invoke (() => {
                ComposeDeck.applyApps ((owned) apps, failedPaths, reachable);
                ComposeDeck.state.actionError = error;
                ComposeDeck.state.actionSuccess = success;
                if (error != null) {
                    ComposeDeck.state.appendActionLog ("Failed: %s".printf (error));
                } else if (success != null) {
                    ComposeDeck.state.appendActionLog (success);
                }

                int64 elapsedMs = (GLib.get_monotonic_time() - startedAt) / 1000;
                int64 minVisibleMs = 700;
                if (elapsedMs < minVisibleMs) {
                    GLib.Timeout.add ((uint) (minVisibleMs - elapsedMs), () => {
                        ComposeDeck.state.actionInProgress = false;
                        ComposeDeck.state.changed();
                        return false;
                    });
                } else {
                    ComposeDeck.state.actionInProgress = false;
                    ComposeDeck.state.changed();
                }
                return false;
            });
        }

        /*
         * Builds a single-line toast message for the services whose action
         * failed, or returns null when every action succeeded.
         */
        private static string? formatFailures (string verb, List<string> failed) {
            if (failed.length() == 0) return null;

            var names = new StringBuilder ();
            foreach (var name in failed) {
                if (names.len > 0) names.append(", ");
                names.append(name);
            }
            return "Failed to %s: %s".printf (verb, names.str);
        }

        /*
         * Appends the engine's own failure detail to a toast message, so
         * a failed compose run names its cause (e.g. short-name
         * resolution) instead of leaving a bare "Failed to ...".
         */
        private static string? withDetail (string? message, string? detail) {
            if (message == null || detail == null || detail == "") return message;
            return "%s: %s".printf (message, detail);
        }

        public static void startApp (ComposeApp app) {
            if (ComposeDeck.state.actionInProgress) return;
            string appName = app.name;
            string appPath = app.path;
            ComposeDeck.beginAppAction ("Starting %s…".printf (appName), appName);

            int64 startedAt = GLib.get_monotonic_time();
            new GLib.Thread<int> (null, () => {
                var failed = new List<string> ();
                bool changed = false;
                var logger = ComposeDeck.makeLogger ();

                bool hasMissing = app.services.length () == 0;
                foreach (var service in app.services) {
                    if (service.containerName == "") {
                        hasMissing = true;
                        break;
                    }
                }

                string? composeDetail = null;
                string? apiDetail = null;
                if (hasMissing) {
                    ComposeDeck.pushLog ("Starting %s via compose…".printf (appName));
                    changed = ComposeService.composeUp (appPath, out composeDetail, logger);
                    if (!changed) failed.append (appName);
                } else {
                    foreach (var service in app.services) {
                        if (!service.running) {
                            ComposeDeck.pushLog ("Starting %s…".printf (service.name));
                            string? detail = null;
                            if (ComposeService.startContainer (service.containerName, out detail)) {
                                changed = true;
                                ComposeDeck.pushLog ("Started %s.".printf (service.name));
                            } else {
                                failed.append (service.name);
                                if (apiDetail == null) apiDetail = detail;
                                ComposeDeck.pushLog ("Failed to start %s%s".printf (
                                    service.name, detail != null ? ": %s".printf (detail) : ""));
                            }
                        }
                    }
                }

                string? success = changed ? "Started %s".printf (appName) : null;
                string? failureDetail = composeDetail != null ? composeDetail : apiDetail;
                ComposeDeck.finishAppAction (startedAt, ComposeDeck.withDetail (ComposeDeck.formatFailures ("start", failed), failureDetail), success);
                return 0;
            });
        }

        /*
         * Stops an app's containers but keeps them, their networks and
         * other resources for a fast restart. This is the "pause"
         * side of Stop; downApp is the "remove" side.
         */
        public static void stopApp (ComposeApp app) {
            if (ComposeDeck.state.actionInProgress) return;
            string appName = app.name;
            ComposeDeck.beginAppAction ("Stopping %s…".printf (appName), appName);

            int64 startedAt = GLib.get_monotonic_time();
            new GLib.Thread<int> (null, () => {
                var failed = new List<string> ();
                string? apiDetail = null;
                bool changed = false;
                foreach (var service in app.services) {
                    if (service.running) {
                        ComposeDeck.pushLog ("Stopping %s…".printf (service.name));
                        string? detail = null;
                        if (ComposeService.stopContainer (service.containerName, out detail)) {
                            changed = true;
                            ComposeDeck.pushLog ("Stopped %s.".printf (service.name));
                        } else {
                            failed.append (service.name);
                            if (apiDetail == null) apiDetail = detail;
                            ComposeDeck.pushLog ("Failed to stop %s%s".printf (
                                service.name, detail != null ? ": %s".printf (detail) : ""));
                        }
                    }
                }
                string? success = changed ? "Stopped %s".printf (appName) : null;
                ComposeDeck.finishAppAction (startedAt, ComposeDeck.withDetail (ComposeDeck.formatFailures ("stop", failed), apiDetail), success);
                return 0;
            });
        }

        /*
         * Takes an app down: compose down --remove-orphans removes its
         * containers and networks (volumes are kept). Start recreates
         * them from the compose file via compose up.
         */
        public static void downApp (ComposeApp app) {
            if (ComposeDeck.state.actionInProgress) return;
            string appName = app.name;
            string appPath = app.path;
            ComposeDeck.beginAppAction ("Taking down %s…".printf (appName), appName);

            int64 startedAt = GLib.get_monotonic_time();
            new GLib.Thread<int> (null, () => {
                ComposeDeck.pushLog ("Taking down %s via compose…".printf (appName));
                var logger = ComposeDeck.makeLogger ();
                string? detail = null;
                bool tookDown = ComposeService.composeDown (appPath, out detail, logger);
                string? error = tookDown
                    ? null
                    : ComposeDeck.withDetail ("Failed to take down %s".printf (appName), detail);
                string? success = tookDown
                    ? "Took down %s".printf (appName)
                    : null;
                ComposeDeck.finishAppAction (startedAt, error, success);
                return 0;
            });
        }

        /*
         * Wipes an app (WipeDialog confirms first): compose down
         * --volumes --rmi all removes its containers, networks,
         * named volumes and images, leaving nothing in the engine.
         * Start recreates it from scratch.
         */
        public static void wipeApp (ComposeApp app) {
            if (ComposeDeck.state.actionInProgress) return;
            string appName = app.name;
            string appPath = app.path;
            ComposeDeck.beginAppAction ("Wiping %s…".printf (appName), appName);

            int64 startedAt = GLib.get_monotonic_time();
            new GLib.Thread<int> (null, () => {
                ComposeDeck.pushLog ("Wiping %s via compose (removes containers, volumes and images)…".printf (appName));
                var logger = ComposeDeck.makeLogger ();
                string? detail = null;
                bool wiped = ComposeService.composeWipe (appPath, out detail, logger);
                string? error = wiped
                    ? null
                    : ComposeDeck.withDetail ("Failed to wipe %s".printf (appName), detail);
                string? success = wiped
                    ? "Wiped %s".printf (appName)
                    : null;
                ComposeDeck.finishAppAction (startedAt, error, success);
                return 0;
            });
        }

        public static void restartApp (ComposeApp app) {
            if (ComposeDeck.state.actionInProgress) return;
            string appName = app.name;
            string appPath = app.path;
            ComposeDeck.beginAppAction ("Restarting %s…".printf (appName), appName);

            int64 startedAt = GLib.get_monotonic_time();
            new GLib.Thread<int> (null, () => {
                var failed = new List<string> ();
                bool changed = false;
                var logger = ComposeDeck.makeLogger ();

                bool hasMissing = app.services.length () == 0;
                foreach (var service in app.services) {
                    if (service.containerName == "") {
                        hasMissing = true;
                        break;
                    }
                }

                string? composeDetail = null;
                string? apiDetail = null;
                if (hasMissing) {
                    ComposeDeck.pushLog ("Recreating missing containers via compose…");
                    changed = ComposeService.composeUp (appPath, out composeDetail, logger);
                    if (!changed) failed.append (appName);
                } else {
                    foreach (var service in app.services) {
                        ComposeDeck.pushLog ("Restarting %s…".printf (service.name));
                        string? detail = null;
                        if (ComposeService.restartContainer (service.containerName, out detail)) {
                            changed = true;
                            ComposeDeck.pushLog ("Restarted %s.".printf (service.name));
                        } else {
                            failed.append (service.name);
                            if (apiDetail == null) apiDetail = detail;
                            ComposeDeck.pushLog ("Failed to restart %s%s".printf (
                                service.name, detail != null ? ": %s".printf (detail) : ""));
                        }
                    }
                }
                string? success = changed ? "Restarted %s".printf (appName) : null;
                string? failureDetail = composeDetail != null ? composeDetail : apiDetail;
                ComposeDeck.finishAppAction (startedAt, ComposeDeck.withDetail (ComposeDeck.formatFailures ("restart", failed), failureDetail), success);
                return 0;
            });
        }

        /*
         * Recreates an app's containers from its compose file, so edits
         * to the file or its .env values take effect. restartApp only
         * restarts the existing containers and never reads the file.
         */
        public static void recreateApp (ComposeApp app) {
            if (ComposeDeck.state.actionInProgress) return;
            string appName = app.name;
            string appPath = app.path;
            ComposeDeck.beginAppAction ("Recreating %s…".printf (appName), appName);

            int64 startedAt = GLib.get_monotonic_time();
            new GLib.Thread<int> (null, () => {
                ComposeDeck.pushLog ("Recreating %s via compose…".printf (appName));
                var logger = ComposeDeck.makeLogger ();
                string? detail = null;
                bool recreated = ComposeService.composeRecreate (appPath, out detail, logger);
                string? error = recreated
                    ? null
                    : ComposeDeck.withDetail ("Failed to recreate %s".printf (appName), detail);
                string? success = recreated
                    ? "Recreated %s".printf (appName)
                    : null;
                ComposeDeck.finishAppAction (startedAt, error, success);
                return 0;
            });
        }

        /*
         * Rebuilds the app's images and recreates its containers, so
         * Dockerfile and build context changes take effect too.
         */
        public static void rebuildApp (ComposeApp app) {
            if (ComposeDeck.state.actionInProgress) return;
            string appName = app.name;
            string appPath = app.path;
            ComposeDeck.beginAppAction ("Rebuilding %s…".printf (appName), appName);

            int64 startedAt = GLib.get_monotonic_time();
            new GLib.Thread<int> (null, () => {
                ComposeDeck.pushLog ("Rebuilding %s via compose (this can take a while)…".printf (appName));
                var logger = ComposeDeck.makeLogger ();
                string? detail = null;
                bool rebuilt = ComposeService.composeRebuild (appPath, out detail, logger);
                string? error = rebuilt
                    ? null
                    : ComposeDeck.withDetail ("Failed to rebuild %s".printf (appName), detail);
                string? success = rebuilt
                    ? "Rebuilt and recreated %s".printf (appName)
                    : null;
                ComposeDeck.finishAppAction (startedAt, error, success);
                return 0;
            });
        }

        /*
         * Removes the app's containers and networks, then starts it from
         * the compose file again.
         */
        public static void teardownApp (ComposeApp app) {
            if (ComposeDeck.state.actionInProgress) return;
            string appName = app.name;
            string appPath = app.path;
            ComposeDeck.beginAppAction ("Restarting %s from scratch…".printf (appName), appName);

            int64 startedAt = GLib.get_monotonic_time();
            new GLib.Thread<int> (null, () => {
                ComposeDeck.pushLog ("Tearing down %s…".printf (appName));
                var logger = ComposeDeck.makeLogger ();
                string? detail = null;
                bool restarted = ComposeService.composeTeardown (appPath, out detail, logger);
                string? error = restarted
                    ? null
                    : ComposeDeck.withDetail ("Failed to restart %s from scratch".printf (appName), detail);
                string? success = restarted
                    ? "Restarted %s from scratch".printf (appName)
                    : null;
                ComposeDeck.finishAppAction (startedAt, error, success);
                return 0;
            });
        }

        /*
         * Environment
         */

        /*
         * Records whether the app has a .env file and how many variables it
         * declares, so the details page can summarize it without reading
         * the file on every render.
         */
        public static void refreshAppEnvironment (ComposeApp app) {
            string path = Logic.EnvDocument.envPath (app.path);
            app.hasEnvFile = File.new_for_path (path).query_exists ();

            string? error;
            var document = Logic.EnvDocument.load (path, out error);
            app.envVarCount = document.entryCount ();
        }

        /*
         * Writes an edited .env document back to the app folder and refreshes
         * the cached summary. Errors are surfaced through State; callers
         * decide whether to report success or recreate the containers.
         */
        public static bool saveEnvDocument (ComposeApp app, Logic.EnvDocument document) {
            string path = Logic.EnvDocument.envPath (app.path);
            string? error;
            if (!document.save (path, out error)) {
                ComposeDeck.state.actionError = error != null
                    ? "Could not save .env: %s".printf (error)
                    : "Could not save .env.";
                ComposeDeck.state.changed ();
                return false;
            }

            foreach (var candidate in ComposeDeck.state.apps) {
                if (candidate.path == app.path) {
                    ComposeDeck.refreshAppEnvironment (candidate);
                }
            }
            ComposeDeck.state.changed ();
            return true;
        }

        /*
         * Removes containers belonging to this app's project that are no
         * longer declared in its compose file.
         */
        public static void removeOrphans (ComposeApp app) {
            if (ComposeDeck.state.actionInProgress) return;
            string appName = app.name;
            string appPath = app.path;
            ComposeDeck.beginAppAction ("Removing orphans from %s…".printf (appName), appName);

            int64 startedAt = GLib.get_monotonic_time();
            new GLib.Thread<int> (null, () => {
                ComposeDeck.pushLog ("Checking %s for orphan containers…".printf (appName));
                var failed = new List<string> ();
                int removed = 0;
                int orphanCount = 0;

                var declared = ComposeDeck.scanServiceNames (appPath);
                var declaredNames = new HashTable<string, bool> (str_hash, str_equal);
                foreach (var name in declared) declaredNames.insert (name, true);

                // An empty declaration list means the compose files could
                // not be parsed; never treat every container as an orphan then.
                string? queryError = null;
                string? apiDetail = null;
                if (declared.length() > 0) {
                    string? sock = ComposeService.activeSocketPath ();
                    if (sock == null && !ComposeService.ensureService ()) {
                        queryError = "Could not query containers for %s".printf(appName);
                    } else {
                        bool queryOk = false;
                        var all = ComposeService.listContainers (ComposeService.activeSocketPath (), out queryOk);
                        if (!queryOk) {
                            queryError = "Could not query containers for %s".printf(appName);
                        } else {
                            var services = ComposeDeck.selectAppContainers (all, appPath);
                            foreach (var service in services) {
                                if (service.containerName == "") continue;
                                if (declaredNames.contains(service.name)) continue;
                                orphanCount++;
                                ComposeDeck.pushLog ("Removing orphan %s…".printf (service.name));
                                string? detail = null;
                                if (ComposeService.removeContainer(service.containerName, out detail)) {
                                    removed++;
                                    ComposeDeck.pushLog ("Removed orphan %s.".printf (service.name));
                                } else {
                                    failed.append(service.name);
                                    if (apiDetail == null) apiDetail = detail;
                                    ComposeDeck.pushLog ("Failed to remove %s%s".printf (
                                        service.name, detail != null ? ": %s".printf (detail) : ""));
                                }
                            }
                        }
                    }
                }

                string? error = queryError != null
                    ? queryError
                    : ComposeDeck.withDetail (ComposeDeck.formatFailures("remove", failed), apiDetail);
                string? success = null;
                if (error != null) {
                    success = null;
                } else if (orphanCount == 0) {
                    success = "No orphan containers found in %s".printf(appName);
                } else if (removed > 0) {
                    success = "Removed %d orphan%s from %s".printf(
                        removed, removed == 1 ? "" : "s", appName);
                }
                ComposeDeck.finishAppAction(startedAt, error, success);
                return 0;
            });
        }

        /*
         * Host-port variables every ComposeDeck-managed app uses. The
         * prefix lets the allocator find them without knowing the app.
         */
        private const string PORT_PREFIX = "PORT_";

        /*
         * A stripped decimal port number, or 0 when the value is not
         * a usable TCP port.
         */
        private static int parsePort (string value) {
            string text = value.strip ();
            if (text == "" || text.length > 5) return 0;
            for (int i = 0; i < text.length; i++) {
                if (text[i] < '0' || text[i] > '9') return 0;
            }
            int port = int.parse (text);
            return (port > 0 && port <= 65535) ? port : 0;
        }

        /*
         * The first free host port at or above the desired one. The
         * convention of defaulting host ports to their container port
         * makes this try the container port first on a fresh install.
         */
        private static string findFreePort (int desired, HashTable<string, bool> taken) {
            for (int port = desired; port <= 65535 && port < desired + 1000; port++) {
                string text = port.to_string ();
                if (taken.contains (text)) continue;
                if (ComposeService.tcpPortOpen ((uint) port)) continue;
                return text;
            }
            return "";
        }

        /*
         * Whether this app declares any host-port variables in its
         * .env file. Drives the Allocate ports button.
         */
        public static bool appHasPortVars (ComposeApp app) {
            string? error;
            var document = Logic.EnvDocument.load (Logic.EnvDocument.envPath (app.path), out error);
            foreach (var line in document.entries ()) {
                if (line.key.has_prefix (ComposeDeck.PORT_PREFIX)) return true;
            }
            return false;
        }

        /*
         * Assigns free host ports to this app's PORT_ variables and
         * recreates running containers so the bindings apply. The
         * current value wins when free; otherwise the scan moves up
         * from it. Ports the app itself already publishes are treated
         * as its own and kept.
         */
        public static void allocateAppPorts (ComposeApp app) {
            if (ComposeDeck.state.actionInProgress) return;
            string appName = app.name;
            string appPath = app.path;
            ComposeDeck.beginAppAction ("Allocating ports for %s…".printf (appName), appName);

            int64 startedAt = GLib.get_monotonic_time();
            new GLib.Thread<int> (null, () => {
                ComposeDeck.pushLog ("Scanning ports for %s…".printf (appName));
                string? error = null;
                string? success = null;

                // Ports claimed elsewhere: other apps' .env values and
                // the ports their containers still claim. Stopped
                // containers count too: they can be restarted later.
                var taken = new HashTable<string, bool> (str_hash, str_equal);
                foreach (var other in ComposeDeck.state.apps) {
                    if (other.path == appPath) continue;
                    string? loadError;
                    var otherEnv = Logic.EnvDocument.load (Logic.EnvDocument.envPath (other.path), out loadError);
                    foreach (var line in otherEnv.entries ()) {
                        if (line.key.has_prefix (ComposeDeck.PORT_PREFIX) && ComposeDeck.parsePort (line.value) > 0) {
                            taken.insert (line.value.strip (), true);
                        }
                    }
                    foreach (var svc in other.services) {
                        foreach (var published in svc.ports) {
                            if (published.publicPort > 0) {
                                taken.insert (published.publicPort.to_string (), true);
                            }
                        }
                    }
                }

                // Desired values come from the app's own .env file.
                // ComposeDeck does not read any example file.
                var keys = new GLib.List<string> ();
                var seen = new HashTable<string, bool> (str_hash, str_equal);
                string? envError;
                var document = Logic.EnvDocument.load (Logic.EnvDocument.envPath (appPath), out envError);
                if (envError != null) {
                    error = "Could not read .env: %s".printf (envError);
                    ComposeDeck.finishAppAction (startedAt, error, null);
                    return 0;
                }
                foreach (var line in document.entries ()) {
                    if (line.key.has_prefix (ComposeDeck.PORT_PREFIX) && !seen.contains (line.key)) {
                        seen.insert (line.key, true);
                        keys.append (line.key);
                    }
                }

                if (keys.length () == 0) {
                    ComposeDeck.finishAppAction (startedAt, null, "No PORT_ variables to allocate.");
                    return 0;
                }

                // This app's own live ports are exempt: recreating the
                // app replaces these containers, so they are not
                // conflicts. Stopped containers hold nothing and must
                // not block a move — including this app's own corpse
                // from a failed start.
                var ownLive = new HashTable<string, bool> (str_hash, str_equal);
                foreach (var svc in app.services) {
                    if (!svc.running) continue;
                    foreach (var published in svc.ports) {
                        if (published.publicPort > 0) {
                            ownLive.insert (published.publicPort.to_string (), true);
                        }
                    }
                }

                var assigned = new GLib.List<string> ();
                bool changed = false;
                foreach (var key in keys) {
                    var existing = document.entryFor (key);
                    if (existing == null) continue;
                    if (ComposeDeck.parsePort (existing.value) <= 0) continue;
                    string desired = existing.value.strip ();
                    string final = desired;
                    if (!ownLive.contains (desired) &&
                        (taken.contains (desired) || ComposeService.tcpPortOpen ((uint) int.parse (desired)))) {
                        final = ComposeDeck.findFreePort (int.parse (desired), taken);
                        if (final == "") {
                            error = "No free port found for %s.".printf (key);
                            break;
                        }
                    }
                    taken.insert (final, true);
                    if (existing.value.strip () != final) {
                        existing.value = final;
                        existing.dirty = true;
                        changed = true;
                        assigned.append ("%s=%s".printf (key, final));
                    }
                }
                if (error != null) {
                    ComposeDeck.finishAppAction (startedAt, error, null);
                    return 0;
                }

                if (changed && !ComposeDeck.saveEnvDocument (app, document)) {
                    ComposeDeck.finishAppAction (startedAt, ComposeDeck.state.actionError, null);
                    return 0;
                }
                foreach (var assignment in assigned) {
                    ComposeDeck.pushLog ("Allocated %s.".printf (assignment));
                }

                // Dormant apps may still own containers baked with the old
                // bindings; Start would revive those instead of creating
                // fresh ones, so remove them now. Volumes are untouched.
                bool cleaned = false;
                if (changed && !app.running) {
                    var stale = new List<string> ();
                    string? apiDetail = null;
                    foreach (var svc in app.services) {
                        if (svc.containerName == "") continue;
                        ComposeDeck.pushLog ("Removing stale %s…".printf (svc.name));
                        string? detail = null;
                        if (ComposeService.removeContainer (svc.containerName, out detail)) {
                            cleaned = true;
                        } else {
                            stale.append (svc.name);
                            if (apiDetail == null) apiDetail = detail;
                        }
                    }
                    if (stale.length () > 0) {
                        var names = new StringBuilder ();
                        foreach (var name in stale) {
                            if (names.len > 0) names.append (", ");
                            names.append (name);
                        }
                        error = ComposeDeck.withDetail (
                            "Allocated ports but could not remove old containers: %s.".printf (names.str), apiDetail);
                    }
                }
                if (error == null && changed && app.running) {
                    ComposeDeck.pushLog ("Recreating %s so new ports apply…".printf (appName));
                    var logger = ComposeDeck.makeLogger ();
                    string? detail = null;
                    if (!ComposeService.composeRecreate (appPath, out detail, logger)) {
                        error = ComposeDeck.withDetail ("Allocated ports but failed to recreate %s.".printf (appName), detail);
                    }
                }
                if (error == null && changed) {
                    var summary = new StringBuilder ();
                    foreach (var assignment in assigned) {
                        if (summary.len > 0) summary.append (", ");
                        summary.append (assignment);
                    }
                    if (app.running) {
                        success = "Allocated ports and recreated %s: %s.".printf (appName, summary.str);
                    } else if (cleaned) {
                        success = "Allocated ports for %s: %s. Old containers removed; applies on next start.".printf (appName, summary.str);
                    } else {
                        success = "Allocated ports for %s: %s. Applies on next start.".printf (appName, summary.str);
                    }
                } else if (error == null) {
                    success = "All ports for %s are already free.".printf (appName);
                }
                ComposeDeck.finishAppAction (startedAt, error, success);
                return 0;
            });
        }

        public static void startAllApps () {
            if (ComposeDeck.state.actionInProgress) return;
            ComposeDeck.beginAppAction ("Starting all apps…", "");

            int64 startedAt = GLib.get_monotonic_time();
            new GLib.Thread<int> (null, () => {
                var failed = new List<string> ();
                string? firstDetail = null;
                int affected = 0;
                var logger = ComposeDeck.makeLogger ();
                foreach (var app in ComposeDeck.state.apps) {
                    string appName = app.name;
                    string appPath = app.path;
                    bool changed = false;

                    bool hasMissing = app.services.length () == 0;
                    foreach (var service in app.services) {
                        if (service.containerName == "") {
                            hasMissing = true;
                            break;
                        }
                    }

                    if (hasMissing) {
                        ComposeDeck.pushLog ("Starting %s via compose…".printf (appName));
                        string? detail = null;
                        changed = ComposeService.composeUp (appPath, out detail, logger);
                        if (!changed) {
                            failed.append (appName);
                            if (firstDetail == null) firstDetail = detail;
                        } else {
                            ComposeDeck.pushLog ("Started %s.".printf (appName));
                        }
                    } else {
                        foreach (var service in app.services) {
                            if (!service.running) {
                                ComposeDeck.pushLog ("Starting %s (%s)…".printf (service.name, appName));
                                string? detail = null;
                                if (ComposeService.startContainer (service.containerName, out detail)) {
                                    changed = true;
                                } else {
                                    failed.append (service.name);
                                    if (firstDetail == null) firstDetail = detail;
                                }
                            }
                        }
                    }
                    if (changed) affected++;
                }
                string? success = affected > 0
                    ? "Started %d app%s".printf (affected, affected == 1 ? "" : "s")
                    : null;
                ComposeDeck.finishAppAction (startedAt, ComposeDeck.withDetail (ComposeDeck.formatFailures ("start", failed), firstDetail), success);
                return 0;
            });
        }

        public static void stopAllApps () {
            if (ComposeDeck.state.actionInProgress) return;
            ComposeDeck.beginAppAction ("Stopping all apps…", "");

            int64 startedAt = GLib.get_monotonic_time();
            new GLib.Thread<int> (null, () => {
                var failed = new List<string> ();
                string? firstDetail = null;
                int affected = 0;
                foreach (var app in ComposeDeck.state.apps) {
                    bool changed = false;
                    foreach (var service in app.services) {
                        if (service.running) {
                            ComposeDeck.pushLog ("Stopping %s (%s)…".printf (service.name, app.name));
                            string? detail = null;
                            if (ComposeService.stopContainer (service.containerName, out detail)) {
                                changed = true;
                            } else {
                                failed.append (service.name);
                                if (firstDetail == null) firstDetail = detail;
                            }
                        }
                    }
                    if (changed) affected++;
                }
                string? success = affected > 0
                    ? "Stopped %d app%s".printf (affected, affected == 1 ? "" : "s")
                    : null;
                ComposeDeck.finishAppAction (startedAt, ComposeDeck.withDetail (ComposeDeck.formatFailures ("stop", failed), firstDetail), success);
                return 0;
            });
        }

        public static void downAllApps () {
            if (ComposeDeck.state.actionInProgress) return;
            ComposeDeck.beginAppAction ("Taking down all apps…", "");

            int64 startedAt = GLib.get_monotonic_time();
            new GLib.Thread<int> (null, () => {
                var failed = new List<string> ();
                string? firstDetail = null;
                int affected = 0;
                var logger = ComposeDeck.makeLogger ();
                foreach (var app in ComposeDeck.state.apps) {
                    bool hasContainers = false;
                    foreach (var service in app.services) {
                        if (service.containerName != "") {
                            hasContainers = true;
                            break;
                        }
                    }
                    if (!hasContainers) continue;
                    ComposeDeck.pushLog ("Taking down %s via compose…".printf (app.name));
                    string? detail = null;
                    if (ComposeService.composeDown (app.path, out detail, logger)) {
                        affected++;
                    } else {
                        failed.append (app.name);
                        if (firstDetail == null) firstDetail = detail;
                    }
                }
                string? success = affected > 0
                    ? "Took down %d app%s".printf (affected, affected == 1 ? "" : "s")
                    : null;
                ComposeDeck.finishAppAction (startedAt, ComposeDeck.withDetail (ComposeDeck.formatFailures ("take down", failed), firstDetail), success);
                return 0;
            });
        }

        public static void restartAllApps () {
            if (ComposeDeck.state.actionInProgress) return;
            ComposeDeck.beginAppAction ("Restarting all apps…", "");

            int64 startedAt = GLib.get_monotonic_time();
            new GLib.Thread<int> (null, () => {
                var failed = new List<string> ();
                string? firstDetail = null;
                int affected = 0;
                var logger = ComposeDeck.makeLogger ();
                foreach (var app in ComposeDeck.state.apps) {
                    string appName = app.name;
                    string appPath = app.path;
                    bool changed = false;

                    bool hasMissing = app.services.length () == 0;
                    foreach (var service in app.services) {
                        if (service.containerName == "") {
                            hasMissing = true;
                            break;
                        }
                    }

                    if (hasMissing) {
                        ComposeDeck.pushLog ("Starting %s via compose…".printf (appName));
                        string? detail = null;
                        changed = ComposeService.composeUp (appPath, out detail, logger);
                        if (!changed) {
                            failed.append (appName);
                            if (firstDetail == null) firstDetail = detail;
                        }
                    } else {
                        foreach (var service in app.services) {
                            ComposeDeck.pushLog ("Restarting %s (%s)…".printf (service.name, appName));
                            string? detail = null;
                            if (ComposeService.restartContainer (service.containerName, out detail)) {
                                changed = true;
                            } else {
                                failed.append (service.name);
                                if (firstDetail == null) firstDetail = detail;
                            }
                        }
                    }
                    if (changed) affected++;
                }
                string? success = affected > 0
                    ? "Restarted %d app%s".printf (affected, affected == 1 ? "" : "s")
                    : null;
                ComposeDeck.finishAppAction (startedAt, ComposeDeck.withDetail (ComposeDeck.formatFailures ("restart", failed), firstDetail), success);
                return 0;
            });
        }


    }
}
