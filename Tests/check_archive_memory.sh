#!/bin/bash
# Confirm normal EPUB rendering does not load an unused large ZIP resource.
set -euo pipefail
cd "$(dirname "$0")/.."

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

Tests/make_sample_epub.sh "$WORK/small.epub"
cp "$WORK/small.epub" "$WORK/large.epub"
python3 - "$WORK/large.epub" <<'PY'
import sys
import zipfile

# An ordinary ZIP member that the book never references.
chunk = bytes(1024 * 1024)
with zipfile.ZipFile(sys.argv[1], "a", compression=zipfile.ZIP_STORED) as archive:
    with archive.open("supplementary/unused.bin", "w") as member:
        for _ in range(96):
            member.write(chunk)
PY

PREVIEW_CLI="${1:-build/epub-preview-cli}"
for size in small large; do
    /usr/bin/time -l "$PREVIEW_CLI" "$WORK/$size.epub" "$WORK/$size.html" 2>"$WORK/$size.stats"
done
cmp "$WORK/small.html" "$WORK/large.html"

peak_bytes() {
    awk '/maximum resident set size/ { print $1; exit }' "$1"
}
small=$(peak_bytes "$WORK/small.stats")
large=$(peak_bytes "$WORK/large.stats")
test -n "$small" && test -n "$large"
printf 'Peak RSS: small=%s B, 96 MiB unused resource=%s B\n' "$small" "$large"
test "$large" -le "$((small + 32 * 1024 * 1024))"
