#!/bin/bash
# Test bundle installation without registering or changing any installed app.
set -euo pipefail
cd "$(dirname "$0")/.."
source ./install.sh

src="$PWD/build/$APP_NAME"
[ -d "$src" ] || { echo "run ./build.sh first" >&2; exit 1; }
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
mkdir "$scratch/Applications"

dest="$scratch/Applications/$APP_NAME"
install_bundle "$src" "$dest"
verify_bundle "$dest"
installed_identity=$(stat -f '%d:%i' "$dest")

# A staged invalid copy must leave the working bundle completely untouched.
invalid="$scratch/Invalid.app"
ditto "$src" "$invalid"
/usr/libexec/PlistBuddy -c 'Set CFBundleVersion 9999' "$invalid/Contents/Info.plist"
if install_bundle "$invalid" "$dest"; then
    echo "Accepted a bundle with a broken signature" >&2
    exit 1
fi
[ "$(stat -f '%d:%i' "$dest")" = "$installed_identity" ]
verify_bundle "$dest"

# A valid replacement takes the same path and leaves only the verified bundle.
install_bundle "$src" "$dest"
verify_bundle "$dest"
[ "$(stat -f '%d:%i' "$dest")" != "$installed_identity" ]
[ -z "$(find "$scratch/Applications" -name '.epub-quickviewer-install.*' -print)" ]

# Verify that a non-app path is never replaced.
mkdir "$scratch/NotApplications"
non_app="$scratch/NotApplications/$APP_NAME"
printf 'keep me\n' > "$non_app"
if install_bundle "$src" "$non_app"; then
    echo "Overwrote a non-app destination" >&2
    exit 1
fi
grep -qx 'keep me' "$non_app"
# A directory with the expected name may still contain unrelated user files.
mkdir -p "$scratch/Unrelated/$APP_NAME/Contents"
other="$scratch/Unrelated/$APP_NAME"
printf 'keep this data\n' > "$other/Contents/notes.txt"
other_identity=$(stat -f '%d:%i' "$other")
if install_bundle "$src" "$other"; then
    echo "Overwrote an unrelated directory" >&2
    exit 1
fi
[ "$(stat -f '%d:%i' "$other")" = "$other_identity" ]
grep -qx 'keep this data' "$other/Contents/notes.txt"

# Even with the expected bundle identifiers, an unverifiable copy is retained.
invalid_identity=$(stat -f '%d:%i' "$invalid")
if install_bundle "$src" "$invalid"; then
    echo "Overwrote an existing bundle with a broken signature" >&2
    exit 1
fi
[ "$(stat -f '%d:%i' "$invalid")" = "$invalid_identity" ]
[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$invalid/Contents/Info.plist")" = 9999 ]
echo "Installer checks passed."
