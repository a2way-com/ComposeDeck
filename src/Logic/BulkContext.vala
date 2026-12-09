
namespace Logic {
    /*
     * BulkContext — mutable per-action state for the bulk runner:
     * appended failures, the first engine detail, the affected
     * count, and the optional log line sink.
     */
    public class BulkContext : GLib.Object {
        public GLib.List<string> failed = new GLib.List<string>();
        public string? firstDetail = null;
        public int affected = 0;
        public ComposeRunner.LogLineFunc? logger = null;
    }
}
