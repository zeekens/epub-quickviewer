#!/bin/bash
# Compile and inspect production-shaped updater bundles, without release keys,
# certificates, launching the ad-hoc app or registering anything with macOS.
set -euo pipefail
cd "$(dirname "$0")/.."
source ./install.sh

plain="$PWD/build/$APP_NAME"
app="$PWD/build/ci-updater/$APP_NAME"
appex="$app/Contents/PlugIns/EPUBPreview.appex"
[ -d "$plain" ] || { echo "run ./build.sh first" >&2; exit 1; }

# Only the disposable public half is exported, never a private seed.
public_key=$(swift -e 'import CryptoKit; import Foundation; print(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString())')
QUICKVIEWER_UPDATE_MODE=ci QUICKVIEWER_CODE_SIGN_IDENTITY= QUICKVIEWER_UPDATE_PUBLIC_KEY="$public_key" ./build.sh
verify_bundle "$app"
verify_bundle "$plain"

scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
codesign -d --xml --entitlements - "$app" > "$scratch/reader.plist"
codesign -d --xml --entitlements - "$appex" > "$scratch/quicklook.plist"
python3 - "$app" "$appex" "$scratch" "$public_key" <<'PY'
from pathlib import Path
import plistlib
import re
import subprocess
import sys

app, appex, scratch = map(Path, sys.argv[1:4])
app_id = "com.zeekens.epubquickviewer"
app_info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
appex_info = plistlib.loads((appex / "Contents/Info.plist").read_bytes())

def require(condition, message):
    if not condition:
        raise SystemExit(message)

require(app_info["CFBundleIdentifier"] == app_id, "Unexpected reader bundle ID")
require(appex_info["CFBundleIdentifier"] == app_id + ".quicklook", "Unexpected Quick Look bundle ID")
for field in ("CFBundleVersion", "CFBundleShortVersionString"):
    require(app_info[field] == appex_info[field], f"Reader and Quick Look disagree on {field}")
require(app_info["QuickviewerCIOnly"] is True, "Missing CI-only marker")
require("NSAppTransportSecurity" not in app_info, "Public configuration must not have a fixture ATS exception")
expected = {
    "SUFeedURL": "https://github.com/zeekens/epub-quickviewer/releases/download/appcast/appcast.xml",
    "SUPublicEDKey": sys.argv[4],
    "SURequireSignedFeed": True,
    "SUVerifyUpdateBeforeExtraction": True,
    "SUEnableInstallerLauncherService": True,
    "SUEnableAutomaticChecks": False,
    "SUAutomaticallyUpdate": False,
    "SUAllowsAutomaticUpdates": False,
    "SUEnableSystemProfiling": False,
    "SUEnableJavaScript": False,
    "SUSignedFeedFailureExpirationInterval": 0,
}
actual = {key: value for key, value in app_info.items() if key.startswith("SU")}
require(actual.keys() == expected.keys(), "Unexpected Sparkle configuration keys")
for key, value in expected.items():
    require(type(actual[key]) is type(value) and actual[key] == value, f"Unexpected Sparkle setting: {key}")
require(not any(key.startswith("SU") for key in appex_info), "Updater configuration leaked into Quick Look")
extension_entitlements = {
    "com.apple.security.app-sandbox": True,
    "com.apple.security.files.user-selected.read-only": True,
}
app_entitlements = {
    **extension_entitlements,
    "com.apple.security.network.client": True,
    "com.apple.security.temporary-exception.mach-lookup.global-name": [app_id + "-spks", app_id + "-spki"],
}
for plist, allowed in (("reader.plist", app_entitlements), ("quicklook.plist", extension_entitlements)):
    require(plistlib.loads((scratch / plist).read_bytes()) == allowed, f"Unexpected signed entitlements: {plist}")

for bundle, with_updater, info in ((app, True, app_info), (appex, False, appex_info)):
    signing = subprocess.check_output(["codesign", "-dv", "--verbose=4", str(bundle)], stderr=subprocess.STDOUT, text=True)
    require("Signature=adhoc" in signing.splitlines(), "CI must not use a certificate")
    require(re.search(r"^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*\bruntime\b", signing, re.MULTILINE), "Hardened runtime not enabled")
    binary = bundle / "Contents/MacOS" / info["CFBundleExecutable"]
    linked = subprocess.check_output(["otool", "-L", str(binary)], text=True)
    require(("@rpath/Sparkle.framework/Versions/B/Sparkle" in linked) == with_updater, "Wrong Sparkle linkage")
services = app / "Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices"
require({x.name for x in services.iterdir() if x.suffix == ".xpc"} == {"Installer.xpc"}, "Unexpected Sparkle XPC services")
PY

# Use the installer's real staging routine, but only on scratch destinations.
release_like="$scratch/Existing/$APP_NAME"
mkdir -p "$scratch/Existing" "$scratch/Empty"
ditto "$app" "$release_like"
original_identity=$(stat -f '%d:%i' "$release_like")
if install_bundle "$plain" "$release_like"; then
    echo 'Developer installer replaced an updater-enabled bundle' >&2
    exit 1
fi
[ "$(stat -f '%d:%i' "$release_like")" = "$original_identity" ]
verify_bundle "$release_like"
if check_developer_destination "$release_like"; then
    echo 'Developer installer would shadow a protected bundle in the other Applications folder' >&2
    exit 1
fi

new_dest="$scratch/Empty/$APP_NAME"
if install_bundle "$app" "$new_dest"; then
    echo 'Developer installer installed a CI-only bundle' >&2
    exit 1
fi
[ ! -e "$new_dest" ]
install_bundle "$plain" "$new_dest"
dev_identity=$(stat -f '%d:%i' "$new_dest")
if install_bundle "$app" "$new_dest"; then
    echo 'Developer installer replaced a local build with a CI-only bundle' >&2
    exit 1
fi
[ "$(stat -f '%d:%i' "$new_dest")" = "$dev_identity" ]
verify_bundle "$new_dest"
[ -z "$(find "$scratch" -name '.epub-quickviewer-install.*' -print)" ]
echo "Updater compilation, configuration, and installer isolation checks passed."
