#!/bin/bash
# Manual invocation only: this temporarily opens the scratch fixture on the
# active macOS desktop and drives the real Check for Updates menu and buttons.
set -euo pipefail
cd "$(dirname "$0")/.."
identity=${1:-}
[[ "$identity" == 'Apple Development: '* ]] || {
    echo 'Usage: Tests/check_updater.sh "Apple Development: …"' >&2
    exit 2
}

scratch=$(mktemp -d)
umask 077
mkdir "$scratch"/{feed,installed}
export QUICKVIEWER_FIXTURE_ID=$(openssl rand -hex 6)
fixture_id="com.zeekens.epubquickviewer.updatertest.$QUICKVIEWER_FIXTURE_ID"
ui() { "$scratch/updater-ui" "$fixture_id" "$@"; }
cleanup() {
    local pid
    if [[ -x "$scratch/updater-ui" ]]; then
        pid=$(ui 0 pid 2>/dev/null || true)
        if [[ "$pid" =~ ^[0-9]+$ ]]; then kill -TERM "$pid" 2>/dev/null || true; fi
    fi
    if [[ -n "${server_pid:-}" ]]; then
        kill "$server_pid" 2>/dev/null || true
        wait "$server_pid" 2>/dev/null || true
    fi
    rm -rf -- "$scratch"
}
trap cleanup EXIT
export LC_ALL=en_US.UTF-8
/usr/bin/swiftc Tests/UpdaterUI.swift -o "$scratch/updater-ui"

cat > "$scratch/keys.swift" <<'SWIFT'
import CryptoKit
import Foundation

let key = Curve25519.Signing.PrivateKey()
try key.rawRepresentation.base64EncodedString().write(toFile: CommandLine.arguments[1], atomically: true, encoding: .utf8)
try key.publicKey.rawRepresentation.base64EncodedString().write(toFile: CommandLine.arguments[2], atomically: true, encoding: .utf8)
SWIFT
/usr/bin/swift "$scratch/keys.swift" "$scratch/private.ed25519" "$scratch/public.ed25519"

# Serve only the fixture appcast and archive; the private seed is outside the web root.
cat > "$scratch/server.py" <<'PYTHON'
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import sys

root = Path(sys.argv[1])
class NoCache(SimpleHTTPRequestHandler):
    def end_headers(self):
        self.send_header("Cache-Control", "no-store")
        super().end_headers()

with ThreadingHTTPServer(("127.0.0.1", 0), partial(NoCache, directory=root / "feed")) as server:
    (root / "port").write_text(str(server.server_port))
    server.serve_forever()
PYTHON
python3 "$scratch/server.py" "$scratch" >"$scratch/feed.log" 2>&1 &
server_pid=$!
for i in {1..30}; do
    [[ -s "$scratch/port" ]] && break
    sleep .1
done
export QUICKVIEWER_FIXTURE_PORT=$(cat "$scratch/port")
export QUICKVIEWER_UPDATE_MODE=fixture
export QUICKVIEWER_CODE_SIGN_IDENTITY="$identity"
export QUICKVIEWER_UPDATE_PUBLIC_KEY=$(cat "$scratch/public.ed25519")

name="Quickviewer-Update-Test"
zip="$scratch/feed/$name.zip"
appcast="$scratch/feed/appcast.xml"
app="$scratch/installed/Quickviewer Update Test.app"
version_at() { plutil -extract CFBundleShortVersionString raw "$1/Contents/Info.plist"; }

QUICKVIEWER_FIXTURE_VERSION=0.8.1 ./build.sh
ditto -c -k --norsrc --noextattr --noqtn --keepParent 'build/EPUB Quickviewer.app' "$zip"
printf 'Update from 0.8 to 0.8.1.\n' > "$scratch/feed/$name.txt"
build/sparkle/bin/generate_appcast --ed-key-file "$scratch/private.ed25519" \
    --maximum-deltas 0 --embed-release-notes \
    --download-url-prefix "http://localhost:$QUICKVIEWER_FIXTURE_PORT/" "$scratch/feed"
build/sparkle/bin/sign_update --verify --ed-key-file "$scratch/private.ed25519" "$appcast"
cp "$appcast" "$scratch/signed.xml"
cp "$zip" "$scratch/valid.zip"

QUICKVIEWER_FIXTURE_VERSION=0.8 ./build.sh
ditto 'build/EPUB Quickviewer.app' "$app"
[ "$(version_at "$app")" = 0.8 ]
[ "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" = "$fixture_id" ]

# 1. The real updater menu must refuse an unsigned feed before offering install.
sed '/<!-- sparkle-signatures:/,$d' "$scratch/signed.xml" > "$scratch/unsigned.xml"
# Preserve the closing RSS element if Sparkle put its comment on the same line.
if ! grep -Fq '</rss>' "$scratch/unsigned.xml"; then printf '</rss>\n' >> "$scratch/unsigned.xml"; fi
mv "$scratch/unsigned.xml" "$appcast"
open -n "$app"
ui 8 window 'EPUB Quickviewer'
if grep -Fq 'GET /appcast.xml' "$scratch/feed.log"; then
    echo 'Opening the reader unexpectedly fetched updates' >&2
    exit 1
fi
ui 8 menu 'Check for Updates…'
ui 10 text 'The update feed is improperly signed'
ui 4 click 'Cancel Update'
[ "$(version_at "$app")" = 0.8 ]
if grep -Fq "GET /$name.zip" "$scratch/feed.log"; then
    echo 'The unsigned feed triggered an archive download' >&2
    exit 1
fi

# 2. A signed feed advertising a corrupted download must not install it.
cp "$scratch/signed.xml" "$appcast"
python3 - "$zip" <<'PYTHON'
import sys
# Keep the byte count unchanged so this specifically tests signature verification.
with open(sys.argv[1], "r+b") as archive:
    archive.seek(64)
    byte = archive.read(1)
    archive.seek(64)
    archive.write(bytes([byte[0] ^ 1]))
PYTHON
ui 8 menu 'Check for Updates…'
ui 8 click 'Install Update'
ui 15 text 'The update is improperly signed'
ui 4 click 'Cancel Update'
[ "$(version_at "$app")" = 0.8 ]
codesign --verify --deep --strict "$app"

# 3. The same app now accepts the unmodified signed download by user choice.
mv "$scratch/valid.zip" "$zip"
# Start the positive path in a fresh app process after the intentional failures.
kill -TERM "$(ui 4 pid)"
for i in {1..20}; do
    ui 0 pid >/dev/null 2>&1 || break
    sleep .2
done
open -n "$app"
old_pid=$(ui 8 pid)
ui 8 menu 'Check for Updates…'
ui 8 click 'Install Update'
updated=false
for i in {1..30}; do
    pid=$(ui 0 pid 2>/dev/null || true)
    if [[ -n "$pid" && "$pid" != "$old_pid" && "$(version_at "$app" 2>/dev/null)" == 0.8.1 ]]; then
        updated=true
        break
    fi
    # The standard driver can either offer a separate relaunch button or
    # complete the install directly after the explicit Install Update click.
    ui 0 click 'Install and Relaunch' 2>/dev/null | grep -F '^Button:' || true
    sleep .5
done
if [[ "$updated" != true ]]; then
    ui 1 dump || true
    tail -10 "$scratch/feed.log"
    echo 'The updated bundle did not relaunch.' >&2
    exit 1
fi
[ "$(version_at "$app/Contents/PlugIns/EPUBPreview.appex")" = 0.8.1 ]
codesign --verify --deep --strict "$app"
ui 8 window 'EPUB Quickviewer'
echo 'Signed in-app install/relaunch, unsigned feed rejection and corrupt download rejection passed.'
