namespace Logic {
    /*
     * EnvSorter — orders a dotenv file's lines alphabetically by
     * entry key: comment blocks travel with their entries, a
     * detached leading block stays on top as the header, and lines
     * after the last entry stay put.
     */
    internal class EnvSorter : GLib.Object {
        private unowned GLib.List<EnvLine> lines;

        public EnvSorter (GLib.List<EnvLine> lines) {
            this.lines = lines;
        }

        /*
         * Sorts the entries alphabetically by key. Comment blocks move
         * with their entries, a detached leading block stays on top as
         * the file header, and lines after the last entry stay put.
         */
        public GLib.List<EnvLine>? sorted () {
            int headerEnd = this.findHeaderEnd();
            int blockCount = this.countEntryBlocks();
            if (blockCount == 0) {
                return null;
            }
            int total = (int) this.lines.length();
            EnvLine[] flat = this.snapshotLines(total);
            int[] starts = new int[blockCount];
            int[] ends = new int[blockCount];
            string[] keys = new string[blockCount];
            this.collectEntryBlocks(flat, total, headerEnd, starts, ends, keys);
            int[] order = this.buildBlockOrder(keys, blockCount);
            return this.rebuildSortedLines(flat, total, headerEnd, starts, ends, order, blockCount);
        }

        /*
         * Finds where the file header ends: a leading comment block
         * only counts as the header when a blank line separates it
         * from the entries. Comments directly above the first entry
         * belong to it, so sorting cannot strand them at the top.
         */
        private int findHeaderEnd () {
            int headerEnd = 0;
            while (headerEnd < this.lines.length() &&
                    this.lines.nth_data(headerEnd).kind == EnvLineKind.COMMENT) {
                headerEnd++;
            }
            if (headerEnd > 0 && headerEnd < this.lines.length() &&
                this.lines.nth_data(headerEnd).kind == EnvLineKind.BLANK) {
                return headerEnd + 1;
            }
            return 0;
        }

        /*
         * Counts the entries; each one anchors a sortable block of
         * the entry plus the comment lines travelling above it.
         */
        private int countEntryBlocks () {
            int blockCount = 0;
            foreach (var line in this.lines) {
                if (line.kind == EnvLineKind.ENTRY) {
                    blockCount++;
                }
            }
            return blockCount;
        }

        /*
         * Snapshots the document into a flat array once: GLib.List
         * nth_data is O(n), so the scan below indexes the array
         * instead of walking the list per lookup.
         */
        private EnvLine[] snapshotLines (int total) {
            var flat = new EnvLine[total];
            int fi = 0;
            foreach (var line in this.lines) {
                flat[fi++] = line;
            }
            return flat;
        }

        /*
         * Records each entry block's line range and upper-cased key
         * for the stable sort. Keys are upper-cased once here.
         */
        private void collectEntryBlocks (EnvLine[] flat, int total, int headerEnd, int[] starts, int[] ends,
            string[] keys) {
            int pendingStart = headerEnd;
            int blockIndex = 0;
            for (int i = 0; i < total; i++) {
                if (flat[i].kind == EnvLineKind.ENTRY) {
                    starts[blockIndex] = pendingStart;
                    ends[blockIndex] = i + 1;
                    keys[blockIndex] = flat[i].key.up();
                    blockIndex++;
                    pendingStart = i + 1;
                }
            }
        }

        /*
         * Orders the block indexes alphabetically by key with an
         * insertion sort; equal keys keep their file order.
         */
        private int[] buildBlockOrder (string[] keys, int blockCount) {
            int[] order = new int[blockCount];
            for (int i = 0; i < blockCount; i++) {
                order[i] = i;
            }
            for (int i = 1; i < blockCount; i++) {
                int current = order[i];
                string currentKey = keys[current];
                int j = i - 1;
                while (j >= 0) {
                    if (GLib.strcmp(keys[order[j]], currentKey) <= 0) {
                        break;
                    }
                    order[j + 1] = order[j];
                    j--;
                }
                order[j + 1] = current;
            }
            return order;
        }

        /*
         * Rebuilds the document: header lines first, then the entry
         * blocks in sorted order, then the trailing lines. A separator
         * that travelled with a reordered block must not become a
         * leading blank line.
         */
        private GLib.List<EnvLine> rebuildSortedLines (EnvLine[] flat, int total, int headerEnd, int[] starts,
            int[] ends, int[] order, int blockCount) {
            var sorted = new GLib.List<EnvLine>();
            for (int i = 0; i < headerEnd; i++) {
                sorted.append(flat[i]);
            }
            foreach (var currentBlock in order) {
                for (int i = starts[currentBlock]; i < ends[currentBlock]; i++) {
                    sorted.append(flat[i]);
                }
            }
            for (int i = ends[blockCount - 1]; i < total; i++) {
                sorted.append(flat[i]);
            }
            while (sorted.length() > 0 &&
                    sorted.nth_data(0).kind == EnvLineKind.BLANK) {
                sorted.remove(sorted.nth_data(0));
            }
            return sorted;
        }
    }
}
