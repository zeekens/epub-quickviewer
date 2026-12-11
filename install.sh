#!/bin/bash
# Install "EPUB Quickviewer.app" and register its Quick Look extension.

APP_NAME="EPUB Quickviewer.app"
QUICK_LOOK_ID="com.zeekens.epubquickviewer.quicklook"

verify_bundle() {
    local bundle="$1"
    local extension="$bundle/Contents/PlugIns/EPUBPreview.appex"
    local app_id extension_id
    app_id=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$bundle/Contents/Info.plist") || return
    extension_id=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$extension/Contents/Info.plist") || return
    if [ "$app_id" != com.zeekens.epubquickviewer ] || [ "$extension_id" != "$QUICK_LOOK_ID" ]; then
        echo "Unexpected app or Quick Look extension identifier." >&2
        return 1
    fi
    codesign --verify --deep --strict "$extension" &&
        codesign --verify --deep --strict "$bundle"
}

install_bundle() (
    local src="$1" dest="$2" stage staged mode=exclusive
    # Stage beside the destination so both names are on the same filesystem.
    # A private directory also keeps incomplete bundles away from LaunchServices.
    stage=$(mktemp -d "$(dirname "$dest")/.epub-quickviewer-install.XXXXXX") || return
    trap 'rm -rf -- "$stage"' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    staged="$stage/$APP_NAME"
    ditto "$src" "$staged" || return
    verify_bundle "$staged" || return
    if [ -e "$dest" ] || [ -L "$dest" ]; then
        if [ ! -d "$dest" ] || [ -L "$dest" ]; then
            echo "Refusing to replace non-bundle destination: $dest" >&2
            return 1
        fi
        mode=swap
    fi

    # Atomic exchange keeps the working bundle in place if replacement fails.
    # On success, the old bundle is now under the private staging directory.
    swift - "$staged" "$dest" "$mode" <<'SWIFT'
import Darwin

let arguments = CommandLine.arguments
let flags = UInt32(arguments[3] == "swap" ? RENAME_SWAP : RENAME_EXCL)
if renamex_np(arguments[1], arguments[2], flags) != 0 {
    perror("Could not install EPUB Quickviewer")
    exit(1)
}
SWIFT
)

main() {
    local src="build/$APP_NAME" dest_dir=/Applications dest
    [ -d "$src" ] || { echo "run ./build.sh first" >&2; return 1; }

    # Prefer /Applications; fall back to ~/Applications when not writable.
    if [ ! -w "$dest_dir" ]; then
        dest_dir="$HOME/Applications"
        mkdir -p "$dest_dir"
    fi
    dest="$dest_dir/$APP_NAME"

    echo "==> Installing to $dest"
    install_bundle "$src" "$dest" || return

    echo "==> Registering with LaunchServices"
    if ! /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
        -f "$dest"; then
        echo "App installed; LaunchServices registration was not confirmed. Open it once to register." >&2
    fi

    echo "==> Registering Quick Look extension"
    pluginkit -a "$dest/Contents/PlugIns/EPUBPreview.appex" || true
    pluginkit -e use -i "$QUICK_LOOK_ID" || true

    echo "==> Resetting Quick Look cache"
    qlmanage -r >/dev/null 2>&1 || true
    qlmanage -r cache >/dev/null 2>&1 || true

    echo "==> Verifying registration"
    sleep 1
    if pluginkit -m -i "$QUICK_LOOK_ID" | grep -q quicklook; then
        pluginkit -m -v -i "$QUICK_LOOK_ID" || true
        echo "OK — select an .epub in Finder and press space."
    else
        echo "Extension not yet visible to pluginkit; launch the app once:"
        printf '  open "%s"\n' "$dest"
    fi
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    set -euo pipefail
    cd "$(dirname "$0")"
    main "$@"
fi
