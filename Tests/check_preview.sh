#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

Tests/make_sample_epub.sh "$WORK/sample.epub"
unzip -q "$WORK/sample.epub" -d "$WORK/book"
ln -s mimetype "$WORK/book/linked-mimetype"
ln -s OEBPS "$WORK/book/linked-content"
python3 - "$WORK/book/OEBPS/chapter1.xhtml" <<'PY'
from pathlib import Path
import sys

chapter = Path(sys.argv[1])
chapter.write_text(chapter.read_text().replace(
    '<img src="images/figure.png" alt="figure"/>',
    '<picture><source srcset="https://example.invalid/large.png"/>'
    '<img src="images/figure.png" alt="figure"/></picture>',
))
PY

cp -R "$WORK/book" "$WORK/atlas"
python3 - "$WORK/atlas/OEBPS" <<'PY'
import struct
import sys
import zlib
from pathlib import Path

root = Path(sys.argv[1])

# A full-resolution grayscale illustration from an atlas.
def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

width, height = 4200, 4000
compressor = zlib.compressobj()
scanline = bytes(width + 1)
pixels = b"".join(compressor.compress(scanline) for _ in range(height)) + compressor.flush()
header = struct.pack(">IIBBBBB", width, height, 8, 0, 0, 0, 0)
(root / "images" / "atlas.png").write_bytes(
    b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", pixels) + chunk(b"IEND", b"")
)

package = root / "content.opf"
package.write_text(package.read_text().replace(
    "</manifest>", '<item id="atlas" href="images/atlas.png" media-type="image/png"/></manifest>',
))
chapter = root / "chapter1.xhtml"
illustration = '<p><img src="images/atlas.png" alt="Full-size atlas illustration"/></p>'
entries = "".join(
    f"<p>Field note {number}. North of the ridge &amp; west of the valley, the trail follows the river.</p>"
    for number in range(1200)
)
# A nested inset in the illustrated chapter is followed by ordinary body text.
inset = "<div>" * 130 + "<p>Deep inset caption</p>" + "</div>" * 130
sibling = "<p>Continue reading beside the illustration</p>"
chapter.write_text(chapter.read_text().replace("</body>", illustration + inset + sibling + entries + "</body>"))
PY

SDK="$(xcrun --sdk macosx --show-sdk-path)"
swiftc -parse-as-library -I Sources/CPreviewSupport -Xcc "-I$SDK/usr/include/libxml2" \
    Sources/Core/*.swift Tests/PreviewChecks.swift -o "$WORK/check-preview"
"$WORK/check-preview" "$WORK/sample.epub" "$WORK/book" "$WORK/atlas"
