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
            if (projText != null) {
                foreach (var rawLine in projText.split("\n")) {
                    if (rawLine.length == 0) {
                        continue;
                    }
                    // Only top-level keys: no leading whitespace.
                    if (rawLine[0] == ' ' || rawLine[0] == '\t') {
                        continue;
                    }
                    if (!rawLine.has_prefix("name")) {
                        continue;
                    }
                    int colon = rawLine.index_of(":");
                    if (colon < 0) {
                        continue;
                    }
                    if (rawLine.substring(0, colon).strip() != "name") {
                        continue;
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
                    if (value != "") {
                        return value;
                    }
                }
            }
            return fallback;
        }

        /*
         * Service names in one compose file, in file order. Only the
         * top-level `services:` keys are read; nothing is resolved.
         */
        public static GLib.List<string> scanFileServiceNames (string file) {
            var names = new GLib.List<string>();
            string? scanText = FileUtil.readText(file);
            if (scanText != null) {
                bool inServices = false;
                int serviceIndent = -1;
                foreach (var line in scanText.split("\n")) {
                    string trimmed = line.strip();
                    if (trimmed == "" || trimmed.has_prefix("#")) {
                        continue;
                    }

                    int indent = 0;
                    while (indent < line.length && line[indent] == ' ') {
                        indent++;
                    }

                    if (!inServices) {
                        if (line.has_prefix("services:")) {
                            inServices = true;
                        }
                        continue;
                    }
                    if (indent == 0) {
                        break;
                    }
                    if (serviceIndent < 0) {
                        serviceIndent = indent;
                    }
                    if (indent != serviceIndent) {
                        continue;
                    }

                    int colon = trimmed.index_of(":");
                    if (colon <= 0) {
                        continue;
                    }
                    string name = trimmed.substring(0, colon).strip();
                    if (name == "") {
                        continue;
                    }
                    names.append(name);
                }
            }
            return names;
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
                    int end = text.index_of("}", i + 2);
                    if (end < 0) {
                        output.append_c(ch);
                        i++;
                        continue;
                    }
                    string inner = text.substring(i + 2, end - (i + 2));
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
                    string varName = inner.substring(0, vn);
                    string rest = vn < inner.length ? inner.substring(vn) : "";
                    string? stored = null;
                    if (env.contains(varName)) {
                        stored = env.lookup(varName);
                    } else {
                        stored = GLib.Environment.get_variable(varName);
                    }
                    string currentValue = stored ?? "";
                    string replacement = currentValue;
                    if (rest.has_prefix(":-")) {
                        string dflt = rest.substring(2);
                        if (replacement == "") {
                            replacement = substituteComposeEnv(dflt, env);
                        }
                    } else if (rest.has_prefix("-")) {
                        string dflt = rest.substring(1);
                        if (stored == null) {
                            replacement = substituteComposeEnv(dflt, env);
                        }
                    } else if (rest.has_prefix(":+") || rest.has_prefix("+")) {
                        int plus = rest.index_of("+");
                        string alt = plus >= 0 ? rest.substring(plus + 1) : "";
                        bool useColon = rest.has_prefix(":");
                        bool isSet = stored != null;
                        bool nonEmpty = currentValue != "";
                        if ((useColon && nonEmpty) || (!useColon && isSet)) {
                            replacement = substituteComposeEnv(alt, env);
                        } else {
                            replacement = "";
                        }
                    } else if (rest.has_prefix(":?") || rest.has_prefix("?")) {
                        // Ignore the error text; use the value or empty.
                    }
                    output.append(replacement);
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
                        output.append_c(ch);
                        i++;
                        continue;
                    }
                    string varName = text.substring(i + 1, j - (i + 1));
                    string? stored = null;
                    if (env.contains(varName)) {
                        stored = env.lookup(varName);
                    } else {
                        stored = GLib.Environment.get_variable(varName);
                    }
                    output.append(stored ?? "");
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
            string noComment = stripComposeComment(raw).strip();
            if (noComment == "") {
                return null;
            }
            string substituted = substituteComposeEnv(noComment, env).strip();
            string text = unquoteComposeScalar(substituted.strip());
            if (text == "") {
                return null;
            }
            string proto = "tcp";
            int slash = text.last_index_of("/");
            if (slash >= 0) {
                proto = text.substring(slash + 1).strip().down();
                text = text.substring(0, slash).strip();
                if (proto == "") {
                    proto = "tcp";
                }
            }
            string[] parts = text.split(":");
            string hostPart = "";
            string contPart = "";
            if (parts.length == 1) {
                contPart = parts[0].strip();
            } else if (parts.length == 2) {
                hostPart = parts[0].strip();
                contPart = parts[1].strip();
            } else if (parts.length >= 3) {
                hostPart = parts[parts.length - 2].strip();
                contPart = parts[parts.length - 1].strip();
            } else {
                return null;
            }
            int dash = hostPart.index_of("-");
            if (dash >= 0) {
                hostPart = hostPart.substring(0, dash).strip();
            }
            dash = contPart.index_of("-");
            if (dash >= 0) {
                contPart = contPart.substring(0, dash).strip();
            }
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
            string targetRaw = fields.lookup("target");
            string publishedRaw = fields.contains("published") ? fields.lookup("published") : "";
            string protocolRaw = fields.contains("protocol") ? fields.lookup("protocol") : "tcp";
            string targetText = unquoteComposeScalar(
                substituteComposeEnv(
                    stripComposeComment(targetRaw).strip(), env).strip());
            string publishedText = unquoteComposeScalar(
                substituteComposeEnv(
                    stripComposeComment(publishedRaw).strip(), env).strip());
            string proto = unquoteComposeScalar(
                substituteComposeEnv(
                    stripComposeComment(protocolRaw).strip(), env).strip()).down();
            if (proto == "") {
                proto = "tcp";
            }
            int priv = 0;
            if (!int.try_parse(targetText.strip(), out priv)) {
                return null;
            }
            int pub = 0;
            if (publishedText != "") {
                if (!int.try_parse(publishedText.strip(), out pub)) {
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
         * Reads one compose file's image:, build: and ports: for the
         * services in byName. Best-effort YAML: indentation decides
         * structure, quotes and ${VAR} are resolved, long-syntax ports
         * are collected across their indented continuation lines.
         * Services in livePorts already publish from the engine, so
         * declared ports never mix with live ones.
         */
        /*
         * Flushes a pending long-form port into its service: builds the
         * port, skips it when the engine already publishes the service
         * or the mapping exists, and clears the pending entry.
         */
        private static void flushPendingLongPort (GLib.HashTable<string, AppService> byName, GLib.HashTable<string, bool> livePorts, GLib.HashTable<string, string> env, ref GLib.HashTable<string, string>? pendingLong, string? current) {
            if (pendingLong == null || current == null) {
                return;
            }
            var flushed = byName.lookup(current);
            if (flushed != null) {
                var built = buildLongPort(pendingLong, env);
                if (built != null && current != null && !livePorts.contains(current) && !portExists(flushed, built)) {
                    flushed.ports.append(built);
                }
            }
            pendingLong = null;
        }

        /*
         * Flushes a pending build context into its service as a
         * "build: <context>" image placeholder, unless the engine
         * already reported an image.
         */
        private static void flushBuildContext (GLib.HashTable<string, AppService> byName, string? current, string buildContext) {
            if (current == null || buildContext == "") {
                return;
            }
            var flushed = byName.lookup(current);
            if (flushed != null && flushed.image == "") {
                flushed.image = "build: " + buildContext;
            }
        }

        public static void parseComposeFileForEnrichment (string file, GLib.HashTable<string, string> env, GLib.HashTable<string, AppService> byName, GLib.HashTable<string, bool> livePorts) {
            string? text = FileUtil.readText(file);
            if (text == null) {
                return;
            }
            {
                bool inServices = false;
                int serviceIndent = -1;
                string? current = null;
                bool inPorts = false;
                int portsIndent = -1;
                bool inBuild = false;
                int buildIndent = -1;
                string buildContext = "";
                GLib.HashTable<string, string>? pendingLong = null;
                int pendingIndent = -1;

                foreach (var line in text.split("\n")) {
                    string trimmed = line.strip();
                    if (trimmed == "" || trimmed.has_prefix("#")) {
                        continue;
                    }
                    int indent = 0;
                    while (indent < line.length && line[indent] == ' ') {
                        indent++;
                    }

                    if (!inServices) {
                        if (indent == 0) {
                            int marker = line.index_of(":");
                            if (marker >= 0 && line.substring(0, marker).strip() == "services") {
                                inServices = true;
                            }
                        }
                        continue;
                    }
                    if (indent == 0) {
                        flushPendingLongPort(byName, livePorts, env, ref pendingLong, current);
                        flushBuildContext(byName, current, buildContext);
                        break;
                    }
                    if (serviceIndent < 0) {
                        int colon = trimmed.index_of(":");
                        if (indent > 0 && colon > 0) {
                            string name = unquoteComposeScalar(
                                stripComposeComment(trimmed.substring(0, colon).strip()));
                            if (name != "" && !name.contains(" ") && !name.contains("\t")) {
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
                        int colon = trimmed.index_of(":");
                        if (colon > 0) {
                            flushPendingLongPort(byName, livePorts, env, ref pendingLong, current);
                            flushBuildContext(byName, current, buildContext);
                            string name = unquoteComposeScalar(
                                stripComposeComment(trimmed.substring(0, colon).strip()));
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
                    if (current == null || indent <= serviceIndent) {
                        continue;
                    }

                    if (inBuild) {
                        if (indent <= buildIndent) {
                            inBuild = false;
                        } else {
                            if (!trimmed.has_prefix("-")) {
                                int marker = trimmed.index_of(":");
                                if (marker > 0) {
                                    string buildKey = trimmed.substring(0, marker).strip();
                                    string buildValRaw = trimmed.substring(marker + 1);
                                    if (buildKey == "context") {
                                        string buildVal = parseComposeScalar(buildValRaw, env);
                                        if (buildVal != "") {
                                            buildContext = buildVal;
                                        }
                                    }
                                }
                            }
                            continue;
                        }
                    }

                    if (inPorts) {
                        if (indent <= portsIndent) {
                            flushPendingLongPort(byName, livePorts, env, ref pendingLong, current);
                            inPorts = false;
                        } else {
                            if (trimmed.has_prefix("-")) {
                                flushPendingLongPort(byName, livePorts, env, ref pendingLong, current);
                                string itemRaw = stripComposeComment(trimmed.substring(1).strip());
                                if (itemRaw == "") {
                                    pendingLong = new GLib.HashTable<string, string>(GLib.str_hash, GLib.str_equal);
                                    pendingIndent = indent;
                                } else {
                                    int marker = itemRaw.index_of(":");
                                    string itemKey = marker >= 0 ? itemRaw.substring(0, marker).strip() : "";
                                    if (marker > 0 && isLongPortKey(itemKey)) {
                                        pendingLong = new GLib.HashTable<string, string>(GLib.str_hash, GLib.str_equal);
                                        pendingIndent = indent;
                                        string itemVal = itemRaw.substring(marker + 1);
                                        pendingLong.insert(itemKey, stripComposeComment(itemVal).strip());
                                    } else {
                                        var target = byName.lookup(current);
                                        if (target != null) {
                                            var parsed = parseShortPort(itemRaw, env);
                                            if (parsed != null && current != null && !livePorts.contains(current) && !portExists(target, parsed)) {
                                                target.ports.append(parsed);
                                            }
                                        }
                                    }
                                }
                                continue;
                            } else {
                                if (pendingLong != null && indent > pendingIndent) {
                                    int marker = trimmed.index_of(":");
                                    if (marker > 0) {
                                        string contKey = trimmed.substring(0, marker).strip();
                                        string contVal = trimmed.substring(marker + 1);
                                        pendingLong.insert(contKey, stripComposeComment(contVal).strip());
                                    }
                                }
                                continue;
                            }
                        }
                    }

                    if (trimmed.has_prefix("-")) {
                        continue;
                    }
                    int propColon = trimmed.index_of(":");
                    if (propColon <= 0) {
                        continue;
                    }
                    string propKey = trimmed.substring(0, propColon).strip();
                    string propValRaw = trimmed.substring(propColon + 1);
                    if (propKey == "image") {
                        var target = byName.lookup(current);
                        if (target != null && target.image == "") {
                            string parsed = parseComposeScalar(propValRaw, env);
                            if (parsed != "") {
                                target.image = parsed;
                            }
                        }
                    } else if (propKey == "build") {
                        string probe = stripComposeComment(propValRaw).strip();
                        if (probe != "") {
                            string parsed = parseComposeScalar(propValRaw, env);
                            if (parsed != "") {
                                buildContext = parsed;
                            }
                            inBuild = false;
                        } else {
                            inBuild = true;
                            buildIndent = indent;
                            buildContext = "";
                        }
                    } else if (propKey == "ports") {
                        string inline = stripComposeComment(propValRaw).strip();
                        if (inline != "") {
                            string inner = inline;
                            if (inner.has_prefix("[") && inner.has_suffix("]")) {
                                inner = inner.substring(1, inner.length - 2);
                            }
                            foreach (var part in inner.split(",")) {
                                string candidate = part.strip();
                                if (candidate == "") {
                                    continue;
                                }
                                var target = byName.lookup(current);
                                if (target == null) {
                                    continue;
                                }
                                var parsed = parseShortPort(candidate, env);
                                if (parsed != null && current != null && !livePorts.contains(current) && !portExists(target, parsed)) {
                                    target.ports.append(parsed);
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

                flushPendingLongPort(byName, livePorts, env, ref pendingLong, current);
                flushBuildContext(byName, current, buildContext);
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
                    string item = trimmed.substring(1).strip();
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
                        continue;
                    }
                    if (item.has_prefix("/")) {
                        files.append(item);
                    } else {
                        files.append(path + "/" + item);
                    }
                }
            }
            return files;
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
