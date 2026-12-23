namespace Logic {
    /*
     * ComposeEnrichment — reads image and ports for services the
     * engine knows nothing about yet (and for stopped containers that
     * publish nothing) from the compose files, with .env substitution.
     * Best-effort YAML: indentation decides structure, and long-syntax
     * ports are collected across their indented continuation lines.
     */
    public class ComposeEnrichment {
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
            var env = ComposeEnrichment.composeEnvMap(appPath);
            string? filePath = ComposeFiles.composeFilePath(appPath);
            if (filePath == null) {
                return;
            }
            string? overrideFile = ComposeFiles.composeOverridePath(appPath);
            foreach (var file in ComposeFiles.composeModelFiles(appPath, filePath)) {
                bool overrideWins = file == overrideFile;
                ComposeEnrichment.parseComposeFileForEnrichment(file, env, byName, livePorts, overrideWins);
            }
        }

        /*
         * Reads one compose file's image:, build: and ports: for the
         * services in byName. Best-effort YAML: indentation decides
         * structure, quotes and ${VAR} are resolved, long-syntax ports
         * are collected across their indented continuation lines.
         * Services in livePorts already publish from the engine, so
         * declared ports never mix with live ones. overrideWins lets
         * an override file's image replace one from a base file.
         */
        public static void parseComposeFileForEnrichment (string file, GLib.HashTable<string, string> env,
            GLib.HashTable<string, AppService> byName, GLib.HashTable<string, bool> livePorts, bool overrideWins = false) {
            string? text = FileUtil.readText(file);
            if (text == null) {
                return;
            }
            var state = new EnrichmentState(env, byName, livePorts, overrideWins);
            foreach (var line in text.split("\n")) {
                if (!ComposeEnrichment.processEnrichmentLine(state, line)) {
                    break;
                }
            }
            ComposeEnrichment.finishService(state);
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
                ComposeEnrichment.scanServicesHeader(state, line);
                return true;
            }
            int indent = ComposeYaml.measureIndent(line);
            if (indent == 0) {
                ComposeEnrichment.finishService(state);
                return false;
            }
            ComposeEnrichment.processSectionLine(state, trimmed, indent);
            return true;
        }

        /*
         * Routes one indented line inside the services section to the
         * service-boundary, build, ports, or property handler below.
         */
        private static void processSectionLine (EnrichmentState state, string trimmed, int indent) {
            if (state.serviceIndent < 0) {
                ComposeEnrichment.scanServiceName(state, trimmed, indent);
                return;
            }
            if (indent == state.serviceIndent) {
                ComposeEnrichment.restartService(state, trimmed);
                return;
            }
            var current = state.current;
            if (current == null || indent <= state.serviceIndent) {
                return;
            }
            if (state.inBuild) {
                if (ComposeEnrichment.processBuildLine(state, trimmed, indent)) {
                    return;
                }
            }
            if (state.inPorts) {
                if (ComposeEnrichment.processPortsLine(state, trimmed, indent)) {
                    return;
                }
            }
            if (trimmed.has_prefix("-")) {
                return;
            }
            ComposeEnrichment.processPropertyLine(state, trimmed, indent);
        }

        /*
         * Opens the services section on a top-level "services:" line;
         * every earlier line is skipped.
         */
        private static void scanServicesHeader (EnrichmentState state, string line) {
            int indent = ComposeYaml.measureIndent(line);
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
                string name = ComposeScalar.unquoteComposeScalar(
                    ComposeScalar.stripComposeComment(trimmed.substring(0, colon).strip()));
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
            ComposeEnrichment.flushPendingLongPort(state);
            ComposeEnrichment.flushBuildContext(state);
            string name = ComposeScalar.unquoteComposeScalar(
                ComposeScalar.stripComposeComment(trimmed.substring(0, colon).strip()));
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
                        string buildVal = ComposeScalar.parseComposeScalar(buildValRaw, state.env);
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
                ComposeEnrichment.flushPendingLongPort(state);
                state.inPorts = false;
                return false;
            }
            if (trimmed.has_prefix("-")) {
                ComposeEnrichment.processPortsItem(state, trimmed, indent);
                return true;
            }
            var pending = state.pendingLong;
            if (pending != null && indent > state.pendingIndent) {
                int marker = trimmed.index_of(":");
                if (marker > 0) {
                    string contKey = trimmed.substring(0, marker).strip();
                    string contVal = trimmed.substring(marker + 1);
                    pending.insert(contKey, ComposeScalar.stripComposeComment(contVal).strip());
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
            ComposeEnrichment.flushPendingLongPort(state);
            string itemRaw = ComposeScalar.stripComposeComment(trimmed.substring(1).strip());
            if (itemRaw == "") {
                state.pendingLong = new GLib.HashTable<string, string>(GLib.str_hash, GLib.str_equal);
                state.pendingIndent = indent;
                return;
            }
            int marker = itemRaw.index_of(":");
            string itemKey = marker >= 0 ? itemRaw.substring(0, marker).strip() : "";
            if (marker > 0 && ComposePorts.isLongPortKey(itemKey)) {
                var pending = new GLib.HashTable<string, string>(GLib.str_hash, GLib.str_equal);
                state.pendingIndent = indent;
                string itemVal = itemRaw.substring(marker + 1);
                pending.insert(itemKey, ComposeScalar.stripComposeComment(itemVal).strip());
                state.pendingLong = pending;
                return;
            }
            ComposeEnrichment.appendShortPort(state, itemRaw);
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
            var parsed = ComposePorts.parseShortPort(itemRaw, state.env);
            if (parsed != null && !state.livePorts.contains(current) && !ComposePorts.portExists(target, parsed)) {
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
                ComposeEnrichment.processImageProp(state, propValRaw);
            } else if (propKey == "build") {
                ComposeEnrichment.processBuildProp(state, propValRaw, indent);
            } else if (propKey == "ports") {
                ComposeEnrichment.processPortsProp(state, propValRaw, indent);
            }
        }

        /*
         * Records the service image, replacing an earlier one when the
         * file being read is an override.
         */
        private static void processImageProp (EnrichmentState state, string propValRaw) {
            var current = state.current;
            if (current == null) {
                return;
            }
            var target = state.byName.lookup(current);
            if (target == null || (target.image != "" && !state.overrideWins)) {
                return;
            }
            string parsed = ComposeScalar.parseComposeScalar(propValRaw, state.env);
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
            string probe = ComposeScalar.stripComposeComment(propValRaw).strip();
            if (probe != "") {
                string parsed = ComposeScalar.parseComposeScalar(propValRaw, state.env);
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
            string inline = ComposeScalar.stripComposeComment(propValRaw).strip();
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
            ComposeEnrichment.appendShortPortList(state, inner);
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
                var parsed = ComposePorts.parseShortPort(candidate, state.env);
                if (parsed != null && !state.livePorts.contains(current) && !ComposePorts.portExists(target, parsed)) {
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
            ComposeEnrichment.flushPendingLongPort(state);
            ComposeEnrichment.flushBuildContext(state);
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
                var built = ComposePorts.buildLongPort(pending, state.env);
                if (built != null && !state.livePorts.contains(current) && !ComposePorts.portExists(flushed, built)) {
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
    }
}
