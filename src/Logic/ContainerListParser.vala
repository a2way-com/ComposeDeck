namespace Logic {
    /*
     * ContainerListParser — turns the engine's container list JSON
     * into AppService records: compose labels, names, image, status,
     * ports and health, skipping entries the engine describes
     * incompletely.
     */
    internal class ContainerListParser {
        /*
         * Parses the container list JSON into services, skipping
         * entries the engine describes incompletely.
         */
        internal static void parseContainerArray (string body, ref GLib.List<AppService> result) throws GLib.Error {
            var parser = new Json.Parser();
            parser.load_from_data(body, -1);
            var root = parser.get_root();
            if (root == null) {
                return;
            }
            var array = root.get_array();
            if (array == null) {
                return;
            }
            for (int i = 0; i < array.get_length(); i++) {
                var obj = array.get_object_element(i);
                if (obj == null) {
                    continue;
                }
                result.append(ContainerListParser.buildAppService(obj));
            }
        }

        /*
         * Builds one AppService from a container list entry: labels,
         * names, image, status, ports and health.
         */
        private static AppService buildAppService (Json.Object obj) {
            string state = obj.get_string_member("State");
            bool running = (state == "running");
            string svcName;
            string projectLabel;
            string configFiles;
            string workingDir;
            ContainerListParser.parseContainerLabels(obj, out svcName, out projectLabel, out configFiles, out workingDir);
            string containerName = ContainerListParser.parseContainerName(obj, ref svcName);
            string image = obj.has_member("Image") ? obj.get_string_member("Image") : "";
            string status = obj.has_member("Status") ? obj.get_string_member("Status") : "";
            var ports = ContainerListParser.parseContainerPorts(obj);
            var service = new AppService(svcName, running);
            service.containerName = containerName;
            service.projectLabel = projectLabel;
            service.configFiles = configFiles;
            service.workingDir = workingDir;
            service.image = image;
            service.statusText = status;
            service.healthStatus = ContainerListParser.fetchHealthStatus(containerName);
            foreach (var port in ports) {
                service.ports.append(port);
            }
            return service;
        }

        /*
         * Compose origin labels for one listed container: service,
         * project, config files, and working directory.
         */
        private static void parseContainerLabels (Json.Object obj, out string svcName, out string projectLabel,
            out string configFiles, out string workingDir) {
            svcName = "";
            projectLabel = "";
            configFiles = "";
            workingDir = "";
            if (!obj.has_member("Labels")) {
                return;
            }
            var labels = obj.get_object_member("Labels");
            if (labels == null) {
                return;
            }
            if (labels.has_member("com.docker.compose.service")) {
                svcName = labels.get_string_member("com.docker.compose.service");
            }
            if (labels.has_member("com.docker.compose.project")) {
                projectLabel = labels.get_string_member("com.docker.compose.project");
            }
            if (labels.has_member("com.docker.compose.project.config_files")) {
                configFiles = labels.get_string_member("com.docker.compose.project.config_files");
            }
            if (labels.has_member("com.docker.compose.project.working_dir")) {
                workingDir = labels.get_string_member("com.docker.compose.project.working_dir");
            }
        }

        /*
         * The container's bare name, falling back to it as the service
         * name when no label names one. Engines without labels simply
         * show their services as not created otherwise.
         */
        private static string parseContainerName (Json.Object obj, ref string svcName) {
            if (!obj.has_member("Names")) {
                return "";
            }
            var names = obj.get_array_member("Names");
            if (names == null || names.get_length() == 0) {
                return "";
            }
            string? nm = names.get_string_element(0);
            if (nm == null) {
                return "";
            }
            string bare = nm;
            while (bare.has_prefix("/")) {
                bare = bare.substring(1);
            }
            if (svcName == "" && bare.index_of("/") < 0 && bare != "") {
                svcName = bare;
            }
            return bare;
        }

        /*
         * Published port mappings for one listed container.
         */
        private static GLib.List<AppPort> parseContainerPorts (Json.Object obj) {
            var ports = new GLib.List<AppPort>();
            if (!obj.has_member("Ports")) {
                return ports;
            }
            var portArray = obj.get_array_member("Ports");
            if (portArray == null) {
                return ports;
            }
            for (int p = 0; p < portArray.get_length(); p++) {
                var portObj = portArray.get_object_element(p);
                if (portObj == null) {
                    continue;
                }
                int privatePort = 0;
                int publicPort = 0;
                string type = "tcp";
                if (portObj.has_member("PrivatePort")) {
                    privatePort = (int) portObj.get_int_member("PrivatePort");
                }
                if (portObj.has_member("PublicPort")) {
                    publicPort = (int) portObj.get_int_member("PublicPort");
                }
                if (portObj.has_member("Type")) {
                    type = portObj.get_string_member("Type");
                }
                ports.append(new AppPort(publicPort, privatePort, type));
            }
            return ports;
        }

        /*
         * The health status from a container inspect, or "" when the
         * container reports none. Malformed responses stay empty.
         */
        private static string fetchHealthStatus (string containerName) {
            if (containerName == "") {
                return "";
            }
            string? inspect = ContainerApi.containerInspect(containerName);
            if (inspect == null) {
                return "";
            }
            try {
                var hParser = new Json.Parser();
                hParser.load_from_data(inspect, -1);
                var hRoot = hParser.get_root();
                var hObj = hRoot != null ? hRoot.get_object() : null;
                if (hObj == null) {
                    return "";
                }
                var hState = hObj.get_object_member("State");
                if (hState == null || !hState.has_member("Health")) {
                    return "";
                }
                var hHealth = hState.get_object_member("Health");
                if (hHealth != null && hHealth.has_member("Status")) {
                    return hHealth.get_string_member("Status");
                }
            } catch (GLib.Error e) {
                // Ignore malformed inspect response.
            }
            return "";
        }
    }
}
