
namespace Logic {
    /*
     * EnvLine — one line of a dotenv file. Lines the editor never touches
     * keep their original text; edited entries are written back from the
     * key and value.
     */
    public class EnvLine : GLib.Object {
        public EnvLineKind kind = EnvLineKind.RAW;
        public string raw = "";
        public string key = "";
        public string value = "";
        public string inlineComment = "";
        public char quote = (char) 0;
        public bool exported = false;
        public bool dirty = false;

        public string render () {
            if (this.kind != EnvLineKind.ENTRY || (!this.dirty && this.raw != "")) {
                return this.raw;
            }
            string prefix = this.exported ? "export " : "";
            return prefix + this.key + "=" +
                EnvDocument.encodeValue(this.value, this.quote) + this.inlineComment;
        }
    }
}
