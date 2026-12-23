
namespace Logic {
    /*
     * Parser state for one compose file's enrichment read: where
     * the scan is and what is still pending. One object per file
     * so the section handlers below stay small and share nothing
     * but this.
     */
    internal class EnrichmentState : GLib.Object {
        public GLib.HashTable<string, string> env;
        public GLib.HashTable<string, AppService> byName;
        public GLib.HashTable<string, bool> livePorts;
        public bool overrideWins = false;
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

        public EnrichmentState (GLib.HashTable<string, string> env, GLib.HashTable<string, AppService> byName,
            GLib.HashTable<string, bool> livePorts, bool overrideWins = false) {
            this.env = env;
            this.byName = byName;
            this.livePorts = livePorts;
            this.overrideWins = overrideWins;
        }
    }
}
