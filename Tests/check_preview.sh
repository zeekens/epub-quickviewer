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

SDK="$(xcrun --sdk macosx --show-sdk-path)"
swiftc -parse-as-library -I Sources/CPreviewSupport -Xcc "-I$SDK/usr/include/libxml2" \
    Sources/Core/*.swift Tests/PreviewChecks.swift -o "$WORK/check-preview"
"$WORK/check-preview" "$WORK/sample.epub" "$WORK/book"
