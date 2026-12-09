
namespace Logic {
    /*
     * ComposeApp — model representing a single Compose application
     * discovered under ~/Apps/.
     */
    public class ComposeApp {
        public string name { get; set; }
        public string path { get; set; }
        public string projectName { get; set; }
        public bool running { get; set; }
        public int runningCount { get; set; }
        public int serviceCount { get; set; }
        public int orphanCount { get; set; }
        public bool hasEnvFile { get; set; }
        public int envVarCount { get; set; }
        public GLib.List<AppService> services;

        public bool hasContainers {
            get {
                foreach (var service in this.services) {
                    if (service.containerName != "") {
                        return true;
                    }
                }
                return false;
            }
        }

        /*
         * Whether any declared service still needs creating: no
         * services at all, or any service without a container.
         */
        public bool hasMissingContainers {
            get {
                if (this.services.length() == 0) {
                    return true;
                }
                foreach (var service in this.services) {
                    if (service.containerName == "") {
                        return true;
                    }
                }
                return false;
            }
        }

        public string orphanNamesCsv {
            get {
                var names = new GLib.StringBuilder();
                foreach (var service in this.services) {
                    if (!service.orphan) {
                        continue;
                    }
                    if (names.len > 0) {
                        names.append(", ");
                    }
                    names.append(service.name);
                }
                return names.str;
            }
        }

        public ComposeApp (string name, string path, bool running) {
            this.name = name;
            this.path = path;
            this.projectName = name;
            this.running = running;
            this.runningCount = 0;
            this.serviceCount = 0;
            this.orphanCount = 0;
            this.hasEnvFile = false;
            this.envVarCount = 0;
            this.services = new GLib.List<AppService>();
        }
    }
}
