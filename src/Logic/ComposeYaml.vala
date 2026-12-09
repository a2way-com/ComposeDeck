namespace Logic {
    /*
     * ComposeYaml — best-effort compose file reading for discovery and
     * enrichment. Indentation decides structure; quotes and ${VAR}
     * are resolved with .env values. Extracted from ComposeDeck so
     * orchestration stays in ComposeDeck and parsing stays here.
     */
    public class ComposeYaml {
        /*
         * The compose file ComposeDeck uses for an app folder, or null when
         * the folder has none.
         */
        public static string? composeFilePath (string path) {
            string[] composeNames = {
                "compose.yaml", "compose.yml",
                "docker-compose.yaml", "docker-compose.yml"
            };
            foreach (var composeName in composeNames) {
                string candidate = path + "/" + composeName;
                if (GLib.File.new_for_path(candidate).query_exists()) {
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
        public static string composeProjectName (string path) {
            string fallback = GLib.Path.get_basename(path).down();
            string? filePath = composeFilePath(path);
            if (filePath == null) {
                return fallback;
            }
            string? projText = FileUtil.readText(filePath);
            if (projText == null) {
                return fallback;
            }
            string name = scanTopLevelName(projText);
            if (name == "") {
                return fallback;
            }
            return name;
        }

        /*
         * Scans the compose file's top-level lines for a "name:" key.
         * Only unindented lines count; nested names belong to
         * services. Empty when the file sets no project name.
         */
        private static string scanTopLevelName (string modelText) {
            foreach (var rawLine in modelText.split("\n")) {
                if (rawLine.length == 0) {
                    continue;
                }
                // Only top-level keys: no leading whitespace.
                if (rawLine[0] == ' ' || rawLine[0] == '\t') {
                    continue;
                }
                string? name = parseTopLevelName(rawLine);
                if (name != null) {
                    return name;
                }
            }
            return "";
        }

        /*
         * Parses one top-level line as a "name:" key: exact key match,
         * comment stripped, quotes removed. Null when the line carries
         * no usable project name.
         */
        private static string? parseTopLevelName (string rawLine) {
            if (!rawLine.has_prefix("name")) {
                return null;
            }
            int colon = rawLine.index_of(":");
            if (colon < 0) {
                return null;
            }
            if (rawLine.substring(0, colon).strip() != "name") {
                return null;
            }
            string value = rawLine.substring(colon + 1).strip();
            int comment = value.index_of(" #");
            if (comment >= 0) {
                value = value.substring(0, comment).strip();
            }
            if (value.length >= 2) {
                if ((value[0] == '"' && value[value.length - 1] == '"') ||
                    (value[0] == '\'' && value[value.length - 1] == '\'')) {
                    value = value.substring(1, value.length - 2);
                }
            }
            if (value == "") {
                return null;
            }
            return value;
        }

        /*
         * Service names in one compose file, in file order. Only the
         * top-level `services:` keys are read; nothing is resolved.
         */
        public static GLib.List<string> scanFileServiceNames (string file) {
            var names = new GLib.List<string>();
            string? scanText = FileUtil.readText(file);
            if (scanText == null) {
                return names;
            }
            bool inServices = false;
            int serviceIndent = -1;
            foreach (var line in scanText.split("\n")) {
                if (!scanServiceLine(line, names, ref inServices, ref serviceIndent)) {
                    break;
                }
            }
            return names;
        }

        /*
         * Scans one line of a compose file for a service name.
         * Returns false when the services section ends at top level,
         * which stops the file scan.
         */
        private static bool scanServiceLine (string line, GLib.List<string> names, ref bool inServices, ref int serviceIndent) {
            string trimmed = line.strip();
            if (trimmed == "" || trimmed.has_prefix("#")) {
                return true;
            }
            int indent = measureIndent(line);
            if (!inServices) {
                if (line.has_prefix("services:")) {
                    inServices = true;
                }
                return true;
            }
            if (indent == 0) {
                return false;
            }
            if (serviceIndent < 0) {
                serviceIndent = indent;
            }
            if (indent != serviceIndent) {
                return true;
            }
            appendServiceName(trimmed, names);
            return true;
        }

        /*
         * Appends one "name:" service line, skipping keyless and
         * nameless lines.
         */
        private static void appendServiceName (string trimmed, GLib.List<string> names) {
            int colon = trimmed.index_of(":");
            if (colon <= 0) {
                return;
            }
            string name = trimmed.substring(0, colon).strip();
            if (name == "") {
                return;
            }
            names.append(name);
        }

        /*
         * Service names for one app in file order: the main compose
         * file plus its includes, deduplicated. This is the only
         * thing ComposeDeck still reads from compose files besides
         * finding them; everything else comes from the engine.
         */
        public static GLib.List<string> scanServiceNames (string path) {
            var names = new GLib.List<string>();
            var seen = new GLib.HashTable<string, bool>(GLib.str_hash, GLib.str_equal);
            string? filePath = composeFilePath(path);
            if (filePath == null) {
                return names;
            }
            foreach (var file in composeModelFiles(path, filePath)) {
                foreach (var name in scanFileServiceNames(file)) {
                    if (seen.contains(name)) {
                        continue;
                    }
                    seen.insert(name, true);
                    names.append(name);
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
        public static GLib.HashTable<string, string> composeEnvMap (string appPath) {
            var map = new GLib.HashTable<string, string>(GLib.str_hash, GLib.str_equal);
            string? loadError;
            var document = EnvDocument.load(EnvDocument.envPath(appPath), out loadError);
            foreach (var line in document.entries()) {
                map.insert(line.key, line.value);
            }
            return map;
        }

        /*
         * Removes a trailing " # comment" that is not inside single or
         * double quotes, so compose scalars parse without their comment.
         */
        public static string stripComposeComment (string text) {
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
                    if (i > 0 && text[i - 1] == '\\') {
                        continue;
                    }
                    inDouble = !inDouble;
                } else if (ch == '#' && !inSingle && !inDouble) {
                    if (i > 0 && (text[i - 1] == ' ' || text[i - 1] == '\t')) {
                        return text.substring(0, i).strip();
                    }
                }
            }
            return text.strip();
        }

        public static string unquoteComposeScalar (string text) {
            string trimmed = text.strip();
            if (trimmed.length >= 2) {
                if ((trimmed[0] == '"' && trimmed[trimmed.length - 1] == '"') ||
                    (trimmed[0] == '\'' && trimmed[trimmed.length - 1] == '\'')) {
                    return trimmed.substring(1, trimmed.length - 2);
                }
            }
            return trimmed;
        }

        /*
         * Expands $VAR, ${VAR}, ${VAR:-default}, ${VAR-default},
         * ${VAR:?err}, ${VAR?err}, ${VAR:+alt} and $$ from the app's
         * .env values with the process environment as fallback.
         */
        public static string substituteComposeEnv (string text, GLib.HashTable<string, string> env) {
            if (text == "" || text.index_of("$") < 0) {
                return text;
            }
            var output = new GLib.StringBuilder();
            int i = 0;
            while (i < text.length) {
                char ch = text[i];
                if (ch != '$') {
                    output.append_c(ch);
                    i++;
                    continue;
                }
                if (i + 1 < text.length && text[i + 1] == '$') {
                    output.append_c('$');
                    i += 2;
                    continue;
                }
                if (i + 1 < text.length && text[i + 1] == '{') {
                    i = appendBracedVar(output, env, text, i);
                    continue;
                }
                i = appendBareVar(output, env, text, i, ch);
            }
            return output.str;
        }

        /*
         * Looks a variable up in the app's .env values first, then in
         * the process environment. Returns null when set nowhere.
         */
        private static string? lookupComposeVar (GLib.HashTable<string, string> env, string varName) {
            if (env.contains(varName)) {
                return env.lookup(varName);
            }
            return GLib.Environment.get_variable(varName);
        }

        /*
         * Scans a variable name ($VAR or ${VAR...}) from the offset
         * and returns the offset just past its last name character.
         */
        private static int scanVarNameEnd (string s, int start) {
            int k = start;
            while (k < s.length) {
                char c = s[k];
                if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
                    (c >= '0' && c <= '9') || c == '_') {
                    k++;
                } else {
                    break;
                }
            }
            return k;
        }

        /*
         * Appends one braced ${...} reference and returns the offset
         * just past it. A missing "}" keeps the "$" literally.
         */
        private static int appendBracedVar (GLib.StringBuilder output, GLib.HashTable<string, string> env, string text, int i) {
            int end = text.index_of("}", i + 2);
            if (end < 0) {
                output.append_c(text[i]);
                return i + 1;
            }
            output.append(expandBraced(env, text.substring(i + 2, end - (i + 2))));
            return end + 1;
        }

        /*
         * Expands one braced ${...} body: plain names read the value,
         * operator suffixes (:-, -, :+, :?, and their short forms)
         * pick defaults, alternates, or the value itself.
         */
        private static string expandBraced (GLib.HashTable<string, string> env, string inner) {
            int vn = scanVarNameEnd(inner, 0);
            string varName = inner.substring(0, vn);
            string rest = vn < inner.length ? inner.substring(vn) : "";
            string? stored = lookupComposeVar(env, varName);
            string currentValue = stored ?? "";
            if (rest == "") {
                return currentValue;
            }
            return applyVarOperator(env, rest, stored, currentValue);
        }

        /*
         * Applies one braced operator suffix (:-, -, :+, +, :?, ?).
         * Unknown suffixes keep the plain value, matching the
         * original reader, as does the ignored :? error text.
         */
        private static string applyVarOperator (GLib.HashTable<string, string> env, string rest, string? stored, string currentValue) {
            if (rest.has_prefix(":-")) {
                if (currentValue != "") {
                    return currentValue;
                }
                return substituteComposeEnv(rest.substring(2), env);
            }
            if (rest.has_prefix("-")) {
                if (stored != null) {
                    return currentValue;
                }
                return substituteComposeEnv(rest.substring(1), env);
            }
            if (rest.has_prefix(":+") || rest.has_prefix("+")) {
                int plus = rest.index_of("+");
                string alt = plus >= 0 ? rest.substring(plus + 1) : "";
                bool useColon = rest.has_prefix(":");
                bool nonEmpty = currentValue != "";
                if ((useColon && nonEmpty) || (!useColon && stored != null)) {
                    return substituteComposeEnv(alt, env);
                }
                return "";
            }
            return currentValue;
        }

        /*
         * Appends one bare $VAR reference and returns the offset just
         * past it. A "$" with no name character after it is kept.
         */
        private static int appendBareVar (GLib.StringBuilder output, GLib.HashTable<string, string> env, string text, int i, char ch) {
            int j = scanVarNameEnd(text, i + 1);
            if (j == i + 1) {
                output.append_c(ch);
                return i + 1;
            }
            output.append(lookupComposeVar(env, text.substring(i + 1, j - (i + 1))) ?? "");
            return j;
        }

        /*
         * One compose scalar with comment stripping, env expansion
         * and quote removal.
         */
        public static string parseComposeScalar (string raw, GLib.HashTable<string, string> env) {
            string noComment = stripComposeComment(raw);
            string substituted = substituteComposeEnv(noComment, env);
            return unquoteComposeScalar(substituted.strip());
        }

        public static bool isLongPortKey (string key) {
            return key == "target" || key == "published" || key == "host_ip" ||
                key == "protocol" || key == "mode" || key == "app_protocol";
        }

        public static bool portExists (AppService service, AppPort port) {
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
        public static AppPort? parseShortPort (string raw, GLib.HashTable<string, string> env) {
            string text = normalizePortText(raw, env);
            if (text == "") {
                return null;
            }
            string proto;
            text = splitPortProtocol(text, out proto);
            string hostPart;
            string contPart;
            if (!splitPortParts(text, out hostPart, out contPart)) {
                return null;
            }
            return buildValidatedPort(hostPart, contPart, proto);
        }

        /*
         * Strips comments, expands env and unquotes one short-syntax
         * port, or empty when nothing usable remains.
         */
        private static string normalizePortText (string raw, GLib.HashTable<string, string> env) {
            string noComment = stripComposeComment(raw).strip();
            if (noComment == "") {
                return "";
            }
            string substituted = substituteComposeEnv(noComment, env).strip();
            return unquoteComposeScalar(substituted.strip());
        }

        /*
         * Splits the "/protocol" suffix off a port, defaulting to
         * tcp, and returns the remaining host:container part.
         */
        private static string splitPortProtocol (string text, out string proto) {
            proto = "tcp";
            int slash = text.last_index_of("/");
            if (slash < 0) {
                return text;
            }
            proto = text.substring(slash + 1).strip().down();
            if (proto == "") {
                proto = "tcp";
            }
            return text.substring(0, slash).strip();
        }

        /*
         * Splits the host and container halves of a port, keeping the
         * last two segments of an IPv6-style value, and drops any
         * range suffix from each half.
         */
        private static bool splitPortParts (string text, out string hostPart, out string contPart) {
            string[] parts = text.split(":");
            hostPart = "";
            contPart = "";
            if (parts.length == 1) {
                contPart = parts[0].strip();
            } else if (parts.length == 2) {
                hostPart = parts[0].strip();
                contPart = parts[1].strip();
            } else if (parts.length >= 3) {
                hostPart = parts[parts.length - 2].strip();
                contPart = parts[parts.length - 1].strip();
            } else {
                return false;
            }
            hostPart = stripPortRange(hostPart);
            contPart = stripPortRange(contPart);
            return true;
        }

        /*
         * Drops a range suffix ("8000-8010" publishes from 8000).
         */
        private static string stripPortRange (string part) {
            int dash = part.index_of("-");
            if (dash < 0) {
                return part;
            }
            return part.substring(0, dash).strip();
        }

        /*
         * Builds the port from validated halves: the container port
         * must be a real port, the host port falls back to 0.
         */
        private static AppPort? buildValidatedPort (string hostPart, string contPart, string proto) {
            int priv = 0;
            if (!int.try_parse(contPart, out priv)) {
                return null;
            }
            int pub = 0;
            if (hostPart != "") {
                if (!int.try_parse(hostPart, out pub)) {
                    pub = 0;
                }
            }
            if (priv <= 0 || priv > 65535) {
                return null;
            }
            if (pub < 0 || pub > 65535) {
                pub = 0;
            }
            return new AppPort(pub, priv, proto);
        }

        /*
         * Long-syntax port ({target, published, protocol}) with env
         * expansion. Null when the target is unusable.
         */
        public static AppPort? buildLongPort (GLib.HashTable<string, string> fields, GLib.HashTable<string, string> env) {
            if (!fields.contains("target")) {
                return null;
            }
            string targetText = expandPortField(fields, "target", env, "");
            string publishedText = expandPortField(fields, "published", env, "");
            string proto = expandPortField(fields, "protocol", env, "tcp").down();
            if (proto == "") {
                proto = "tcp";
            }
            return buildValidatedPort(publishedText.strip(), targetText.strip(), proto);
        }

        /*
         * Expands one long-syntax port field: comment stripped,
         * variables substituted, quotes removed, or the fallback
         * when the field is missing.
         */
        private static string expandPortField (GLib.HashTable<string, string> fields, string key, GLib.HashTable<string, string> env, string fallback) {
            string raw = fields.contains(key) ? fields.lookup(key) : fallback;
            return unquoteComposeScalar(
                substituteComposeEnv(
                    stripComposeComment(raw).strip(), env).strip());
        }

        /*
         * Fills image and ports for services the engine knows nothing
         * about yet (and for stopped containers that publish nothing)
         * from the compose files. Existing engine values are never
         * overwritten; declared values only fill the gaps.
         */
        public static void enrichDeclaredServices (string appPath, GLib.List<AppService> services) {
            if (services.length() == 0) {
                return;
            }
            var byName = new GLib.HashTable<string, AppService>(GLib.str_hash, GLib.str_equal);
            var livePorts = new GLib.HashTable<string, bool>(GLib.str_hash, GLib.str_equal);
            foreach (var svc in services) {
                if (!byName.contains(svc.name)) {
                    byName.insert(svc.name, svc);
                }
                if (svc.ports.length() > 0) {
                    livePorts.insert(svc.name, true);
                }
            }
            var env = composeEnvMap(appPath);
            string? filePath = composeFilePath(appPath);
            if (filePath == null) {
                return;
            }
            foreach (var file in composeModelFiles(appPath, filePath)) {
                parseComposeFileForEnrichment(file, env, byName, livePorts);
            }
        }

        /*
         * Parser state for one compose file's enrichment read: where
         * the scan is and what is still pending. One object per file
         * so the section handlers below stay small and share nothing
         * but this.
         */
        private class EnrichmentState : GLib.Object {
            public GLib.HashTable<string, string> env;
            public GLib.HashTable<string, AppService> byName;
            public GLib.HashTable<string, bool> livePorts;
            public bool inServices = false;
            public int serviceIndent = -1;
            public string? current = null;
            public bool inPorts = false;
            public int portsIndent = -1;
            public bool inBuild = false;
            public int buildIndent = -1;
            public string buildContext = "";
            public GLib.HashTable<string, string>? pendingLong = null;
            public int pendingIndent = -1;

            public EnrichmentState (GLib.HashTable<string, string> env, GLib.HashTable<string, AppService> byName, GLib.HashTable<string, bool> livePorts) {
                this.env = env;
                this.byName = byName;
                this.livePorts = livePorts;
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
        public static void parseComposeFileForEnrichment (string file, GLib.HashTable<string, string> env, GLib.HashTable<string, AppService> byName, GLib.HashTable<string, bool> livePorts) {
            string? text = FileUtil.readText(file);
            if (text == null) {
                return;
            }
            var state = new EnrichmentState(env, byName, livePorts);
            foreach (var line in text.split("\n")) {
                if (!processEnrichmentLine(state, line)) {
                    break;
                }
            }
            finishService(state);
        }

        /*
         * Routes one raw line through the section scan. Returns false
         * only when the services section ends at top level, which stops
         * the file loop; every other line is consumed or skipped.
         */
        private static bool processEnrichmentLine (EnrichmentState state, string line) {
            string trimmed = line.strip();
            if (trimmed == "" || trimmed.has_prefix("#")) {
                return true;
            }
            if (!state.inServices) {
                scanServicesHeader(state, line);
                return true;
            }
            int indent = measureIndent(line);
            if (indent == 0) {
                finishService(state);
                return false;
            }
            processSectionLine(state, trimmed, indent);
            return true;
        }

        /*
         * Routes one indented line inside the services section to the
         * service-boundary, build, ports, or property handler below.
         */
        private static void processSectionLine (EnrichmentState state, string trimmed, int indent) {
            if (state.serviceIndent < 0) {
                scanServiceName(state, trimmed, indent);
                return;
            }
            if (indent == state.serviceIndent) {
                restartService(state, trimmed);
                return;
            }
            var current = state.current;
            if (current == null || indent <= state.serviceIndent) {
                return;
            }
            if (state.inBuild) {
                if (processBuildLine(state, trimmed, indent)) {
                    return;
                }
            }
            if (state.inPorts) {
                if (processPortsLine(state, trimmed, indent)) {
                    return;
                }
            }
            if (trimmed.has_prefix("-")) {
                return;
            }
            processPropertyLine(state, trimmed, indent);
        }

        /*
         * Counts the leading spaces of a raw compose line; tabs never
         * occur in the files this parser accepts.
         */
        private static int measureIndent (string line) {
            int indent = 0;
            while (indent < line.length && line[indent] == ' ') {
                indent++;
            }
            return indent;
        }

        /*
         * Opens the services section on a top-level "services:" line;
         * every earlier line is skipped.
         */
        private static void scanServicesHeader (EnrichmentState state, string line) {
            int indent = measureIndent(line);
            if (indent != 0) {
                return;
            }
            int marker = line.index_of(":");
            if (marker >= 0 && line.substring(0, marker).strip() == "services") {
                state.inServices = true;
            }
        }

        /*
         * Takes the first indented mapping key as the service name and
         * resets the per-service section flags for it.
         */
        private static void scanServiceName (EnrichmentState state, string trimmed, int indent) {
            int colon = trimmed.index_of(":");
            if (indent > 0 && colon > 0) {
                string name = unquoteComposeScalar(
                    stripComposeComment(trimmed.substring(0, colon).strip()));
                if (name != "" && !name.contains(" ") && !name.contains("\t")) {
                    state.serviceIndent = indent;
                    state.current = name;
                    state.inPorts = false;
                    state.inBuild = false;
                    state.buildContext = "";
                    state.pendingLong = null;
                }
            }
        }

        /*
         * Starts the next service at the section indent, flushing the
         * previous service's pending port and build context first.
         */
        private static void restartService (EnrichmentState state, string trimmed) {
            int colon = trimmed.index_of(":");
            if (colon <= 0) {
                return;
            }
            flushPendingLongPort(state);
            flushBuildContext(state);
            string name = unquoteComposeScalar(
                stripComposeComment(trimmed.substring(0, colon).strip()));
            if (name == "") {
                return;
            }
            state.current = name;
            state.inPorts = false;
            state.inBuild = false;
            state.buildContext = "";
            state.pendingLong = null;
        }

        /*
         * Handles one line while a build: mapping is open. Returns true
         * when the line is consumed; closing the mapping falls through
         * so the same line is also read as a property.
         */
        private static bool processBuildLine (EnrichmentState state, string trimmed, int indent) {
            if (indent <= state.buildIndent) {
                state.inBuild = false;
                return false;
            }
            if (!trimmed.has_prefix("-")) {
                int marker = trimmed.index_of(":");
                if (marker > 0) {
                    string buildKey = trimmed.substring(0, marker).strip();
                    string buildValRaw = trimmed.substring(marker + 1);
                    if (buildKey == "context") {
                        string buildVal = parseComposeScalar(buildValRaw, state.env);
                        if (buildVal != "") {
                            state.buildContext = buildVal;
                        }
                    }
                }
            }
            return true;
        }

        /*
         * Handles one line while a ports: list is open. Returns true
         * when the line is consumed; closing the list falls through so
         * the same line is also read as a property.
         */
        private static bool processPortsLine (EnrichmentState state, string trimmed, int indent) {
            if (indent <= state.portsIndent) {
                flushPendingLongPort(state);
                state.inPorts = false;
                return false;
            }
            if (trimmed.has_prefix("-")) {
                processPortsItem(state, trimmed, indent);
                return true;
            }
            var pending = state.pendingLong;
            if (pending != null && indent > state.pendingIndent) {
                int marker = trimmed.index_of(":");
                if (marker > 0) {
                    string contKey = trimmed.substring(0, marker).strip();
                    string contVal = trimmed.substring(marker + 1);
                    pending.insert(contKey, stripComposeComment(contVal).strip());
                }
            }
            return true;
        }

        /*
         * Handles one "-" item inside a ports: list: a blank item opens
         * a pending long-form port, a keyed item either continues one
         * or appends a short-form port.
         */
        private static void processPortsItem (EnrichmentState state, string trimmed, int indent) {
            flushPendingLongPort(state);
            string itemRaw = stripComposeComment(trimmed.substring(1).strip());
            if (itemRaw == "") {
                state.pendingLong = new GLib.HashTable<string, string>(GLib.str_hash, GLib.str_equal);
                state.pendingIndent = indent;
                return;
            }
            int marker = itemRaw.index_of(":");
            string itemKey = marker >= 0 ? itemRaw.substring(0, marker).strip() : "";
            if (marker > 0 && isLongPortKey(itemKey)) {
                var pending = new GLib.HashTable<string, string>(GLib.str_hash, GLib.str_equal);
                state.pendingIndent = indent;
                string itemVal = itemRaw.substring(marker + 1);
                pending.insert(itemKey, stripComposeComment(itemVal).strip());
                state.pendingLong = pending;
                return;
            }
            appendShortPort(state, itemRaw);
        }

        /*
         * Appends one short-form port item to its service, unless the
         * engine already publishes the service or the mapping exists.
         */
        private static void appendShortPort (EnrichmentState state, string itemRaw) {
            var current = state.current;
            if (current == null) {
                return;
            }
            var target = state.byName.lookup(current);
            if (target == null) {
                return;
            }
            var parsed = parseShortPort(itemRaw, state.env);
            if (parsed != null && !state.livePorts.contains(current) && !portExists(target, parsed)) {
                target.ports.append(parsed);
            }
        }

        /*
         * Routes one "key: value" property line to the image, build, or
         * ports handler; anything else is ignored.
         */
        private static void processPropertyLine (EnrichmentState state, string trimmed, int indent) {
            int propColon = trimmed.index_of(":");
            if (propColon <= 0) {
                return;
            }
            string propKey = trimmed.substring(0, propColon).strip();
            string propValRaw = trimmed.substring(propColon + 1);
            if (propKey == "image") {
                processImageProp(state, propValRaw);
            } else if (propKey == "build") {
                processBuildProp(state, propValRaw, indent);
            } else if (propKey == "ports") {
                processPortsProp(state, propValRaw, indent);
            }
        }

        /*
         * Records the service image the first time one is declared.
         */
        private static void processImageProp (EnrichmentState state, string propValRaw) {
            var current = state.current;
            if (current == null) {
                return;
            }
            var target = state.byName.lookup(current);
            if (target == null || target.image != "") {
                return;
            }
            string parsed = parseComposeScalar(propValRaw, state.env);
            if (parsed == "") {
                return;
            }
            target.image = parsed;
        }

        /*
         * Records an inline "build: <context>" value, or opens a build:
         * mapping whose context line arrives further indented below.
         */
        private static void processBuildProp (EnrichmentState state, string propValRaw, int indent) {
            string probe = stripComposeComment(propValRaw).strip();
            if (probe != "") {
                string parsed = parseComposeScalar(propValRaw, state.env);
                if (parsed != "") {
                    state.buildContext = parsed;
                }
                state.inBuild = false;
                return;
            }
            state.inBuild = true;
            state.buildIndent = indent;
            state.buildContext = "";
        }

        /*
         * Records an inline ports: list, or opens a ports: list whose
         * items arrive further indented below.
         */
        private static void processPortsProp (EnrichmentState state, string propValRaw, int indent) {
            string inline = stripComposeComment(propValRaw).strip();
            if (inline == "") {
                state.inPorts = true;
                state.portsIndent = indent;
                state.pendingLong = null;
                return;
            }
            string inner = inline;
            if (inner.has_prefix("[") && inner.has_suffix("]")) {
                inner = inner.substring(1, inner.length - 2);
            }
            appendShortPortList(state, inner);
            state.inPorts = false;
        }

        /*
         * Appends each comma-separated short-form port of an inline
         * ports: list to its service.
         */
        private static void appendShortPortList (EnrichmentState state, string inner) {
            foreach (var part in inner.split(",")) {
                string candidate = part.strip();
                if (candidate == "") {
                    continue;
                }
                var current = state.current;
                if (current == null) {
                    continue;
                }
                var target = state.byName.lookup(current);
                if (target == null) {
                    continue;
                }
                var parsed = parseShortPort(candidate, state.env);
                if (parsed != null && !state.livePorts.contains(current) && !portExists(target, parsed)) {
                    target.ports.append(parsed);
                }
            }
        }

        /*
         * Writes the pending build context into its service as a
         * "build: <context>" image placeholder, unless the service
         * already finished or reported an image.
         */
        private static void finishService (EnrichmentState state) {
            flushPendingLongPort(state);
            flushBuildContext(state);
        }

        /*
         * Flushes a pending long-form port into its service: builds the
         * port, skips it when the engine already publishes the service
         * or the mapping exists, and clears the pending entry.
         */
        private static void flushPendingLongPort (EnrichmentState state) {
            var pending = state.pendingLong;
            var current = state.current;
            if (pending == null || current == null) {
                return;
            }
            var flushed = state.byName.lookup(current);
            if (flushed != null) {
                var built = buildLongPort(pending, state.env);
                if (built != null && !state.livePorts.contains(current) && !portExists(flushed, built)) {
                    flushed.ports.append(built);
                }
            }
            state.pendingLong = null;
        }

        /*
         * Flushes a pending build context into its service as a
         * "build: <context>" image placeholder, unless the engine
         * already reported an image.
         */
        private static void flushBuildContext (EnrichmentState state) {
            var current = state.current;
            if (current == null || state.buildContext == "") {
                return;
            }
            var flushed = state.byName.lookup(current);
            if (flushed != null && flushed.image == "") {
                flushed.image = "build: " + state.buildContext;
            }
        }

        /*
         * The files the engines merge into one model for this app: the
         * main compose file plus everything its top-level `include:`
         * names. Relative paths resolve against the app directory,
         * matching compose itself.
         */
        public static GLib.List<string> composeModelFiles (string path, string filePath) {
            var files = new GLib.List<string>();
            files.append(filePath);
            string? modelText = FileUtil.readText(filePath);
            if (modelText != null) {
                collectIncludeFiles(modelText, path, files);
            }
            return files;
        }

        /*
         * Collects the files listed under a top-level "include:" key.
         * Only indented "-" items count; quoting, "path:" keys and
         * trailing comments are stripped by normalizeIncludeItem.
         */
        private static void collectIncludeFiles (string modelText, string path, GLib.List<string> files) {
            bool inInclude = false;
            foreach (var line in modelText.split("\n")) {
                if (line.length == 0) {
                    continue;
                }
                if (line[0] != ' ' && line[0] != '\t') {
                    inInclude = (line == "include:");
                    continue;
                }
                if (!inInclude) {
                    continue;
                }
                string trimmed = line.strip();
                if (!trimmed.has_prefix("-")) {
                    continue;
                }
                string item = normalizeIncludeItem(trimmed.substring(1).strip(), path);
                if (item != "") {
                    files.append(item);
                }
            }
        }

        /*
         * Normalizes one include item: "path:" keys, trailing comments
         * and quotes go away, relative paths resolve against the app
         * folder. Empty when nothing usable remains.
         */
        private static string normalizeIncludeItem (string rawItem, string path) {
            string item = rawItem;
            if (item.has_prefix("path:")) {
                item = item.substring(5).strip();
            }
            int comment = item.index_of(" #");
            if (comment >= 0) {
                item = item.substring(0, comment).strip();
            }
            if (item.length >= 2 && item.has_prefix("\"") && item.has_suffix("\"")) {
                item = item.substring(1, item.length - 2);
            } else if (item.length >= 2 && item.has_prefix("'") && item.has_suffix("'")) {
                item = item.substring(1, item.length - 2);
            }
            if (item == "") {
                return "";
            }
            if (item.has_prefix("/")) {
                return item;
            }
            return path + "/" + item;
        }
        /*
         * A Podman-only override document passed on stdin (-f -) so the
         * shared compose file stays free of engine-specific keys. Carries
         * keep-id for every declared service so bind-mounted project files
         * stay owned by the invoking user. Null when no services could be
         * scanned; Docker never sees it.
         */
        public static string? composeOverrideStdin (string path) {
            var names = scanServiceNames(path);
            if (names.length() == 0) {
                return null;
            }
            var text = new GLib.StringBuilder("services:\n");
            foreach (var name in names) {
                text.append("  %s:\n".printf(name));
                text.append("    userns_mode: keep-id\n");
            }
            return text.str;
        }
    }
}
