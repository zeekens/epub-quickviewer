#!/bin/bash
# Fetch the official Sparkle binary archive only after pinning its release digest.
set -euo pipefail

[ "$#" -eq 1 ] || { echo "Usage: $0 destination" >&2; exit 2; }
destination=$1
version=2.10.1
sha256=1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27
archive="Sparkle-${version}.tar.xz"
# Use a private staging directory and never trust a pre-extracted cache.
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
    --connect-timeout 10 --max-time 120 \
    -o "$scratch/$archive" \
    "https://github.com/sparkle-project/Sparkle/releases/download/$version/$archive"
(cd "$scratch"; printf '%s  %s\n' "$sha256" "$archive" | shasum -a 256 -c >&2)
mkdir "$destination"
tar -xf "$scratch/$archive" -C "$destination"
codesign --verify --deep --strict "$destination/Sparkle.framework"
