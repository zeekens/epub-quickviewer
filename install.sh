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

is_developer_bundle() {
    local bundle="$1" info="$1/Contents/Info.plist" signature key
    signature=$(codesign -dv --verbose=4 "$bundle" 2>&1) || return
    # The source-tree installer is only for updater-free ad-hoc builds. Use a
    # notarized download or the in-app updater for distribution installs.
    grep -Fxq 'Signature=adhoc' <<< "$signature" || return 1
    for key in SUFeedURL SUPublicEDKey QuickviewerCIOnly; do
        if /usr/bin/plutil -extract "$key" xml1 -o - "$info" >/dev/null 2>&1; then
            return 1
        fi
    done
    [[ ! -e "$bundle/Contents/Frameworks/Sparkle.framework" &&
       ! -L "$bundle/Contents/Frameworks/Sparkle.framework" ]]
}

check_developer_destination() {
    local dest="$1"
    if [ ! -e "$dest" ] && [ ! -L "$dest" ]; then
        return 0
    fi
    if [ ! -d "$dest" ] || [ -L "$dest" ]; then
        echo "Refusing to replace non-bundle destination: $dest" >&2
        return 1
    fi
    if ! verify_bundle "$dest"; then
        echo "Refusing to replace an unverified existing bundle: $dest" >&2
        return 1
    fi
    if ! is_developer_bundle "$dest"; then
        echo "Keeping the signed or updater-enabled app at $dest. Update it from the app or use a notarized download." >&2
        return 1
    fi
}

install_bundle() (
    local src="$1" dest="$2" stage staged mode=exclusive previous_identity= new_identity= preserve_stage=0
    # Stage beside the destination so both names are on the same filesystem.
    # A private directory also keeps incomplete bundles away from LaunchServices.
    stage=$(mktemp -d "$(dirname "$dest")/.epub-quickviewer-install.XXXXXX") || return
    trap '
        if [ "$preserve_stage" -eq 0 ]; then
            rm -rf -- "$stage"
        else
            printf "Installation staging retained for recovery: %s\n" "$stage" >&2
        fi
    ' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    staged="$stage/$APP_NAME"
    ditto "$src" "$staged" || return
    verify_bundle "$staged" || return
    if ! is_developer_bundle "$staged"; then
        echo "This installer only accepts updater-free ad-hoc builds. For a release, use a notarized download instead." >&2
        return 1
    fi
    if [ -e "$dest" ] || [ -L "$dest" ]; then
        previous_identity=$(stat -f '%d:%i' "$dest") || return
        check_developer_destination "$dest" || return
        mode=swap
        # The staging path may contain the old app after exchange. Do not
        # remove it until its identity and signature have been checked there.
        preserve_stage=1
    fi

    new_identity=$(stat -f '%d:%i' "$staged") || return
    if ! rename_bundle "$staged" "$dest" "$mode" "$previous_identity"; then
        if [ "$(stat -f '%d:%i' "$staged" 2>/dev/null)" = "$new_identity" ]; then
            preserve_stage=0
        fi
        return 1
    fi
    if [ "$mode" = swap ]; then
        if [ "$(stat -f '%d:%i' "$staged" 2>/dev/null)" != "$previous_identity" ] ||
            ! verify_bundle "$staged" || ! is_developer_bundle "$staged"; then
            echo "Destination changed during installation; restoring the previous item." >&2
            if ! rename_bundle "$staged" "$dest" swap "$new_identity"; then
                echo "Could not restore automatically. The displaced item has not been deleted." >&2
                return 1
            fi
            preserve_stage=0
            return 1
        fi
        preserve_stage=0
    fi
)

rename_bundle() {
    swift - "$@" <<'SWIFT'
import Darwin

let arguments = CommandLine.arguments
let swapping = arguments[3] == "swap"
if swapping {
    var info = stat()
    guard lstat(arguments[2], &info) == 0,
          (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
          "\(info.st_dev):\(info.st_ino)" == arguments[4] else {
        fputs("Installation destination changed; refusing to replace it.\n", stderr)
        exit(1)
    }
}
let flags = UInt32(swapping ? RENAME_SWAP : RENAME_EXCL)
if renamex_np(arguments[1], arguments[2], flags) != 0 {
    perror("Could not install EPUB Quickviewer")
    exit(1)
}
SWIFT
}

main() {
    local src="build/$APP_NAME" dest_dir=/Applications other_dir="$HOME/Applications" dest
    [ -d "$src" ] || { echo "run ./build.sh first" >&2; return 1; }

    # Prefer /Applications; fall back to ~/Applications when not writable.
    if [ ! -w "$dest_dir" ]; then
        dest_dir="$HOME/Applications"
        other_dir=/Applications
    fi
    # Installing a second copy can also replace the active Quick Look handler.
    # Do not shadow a protected copy just because the other folder is writable.
    check_developer_destination "$other_dir/$APP_NAME" || return
    mkdir -p "$dest_dir" || return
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
