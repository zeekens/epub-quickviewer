#!/bin/bash
# Sourced only for explicit updater builds. Package signing keys are never used
# by this script: the verifier's public key is the only feed key in the bundle.

updater_error() { echo "Updater build: $*" >&2; exit 2; }
plist_set() { /usr/bin/plutil -replace "$2" "$3" "$4" "$1"; }
plist_add() { /usr/bin/plutil -insert "$2" "$3" "$4" "$1"; }

CODE_SIGN_IDENTITY=${QUICKVIEWER_CODE_SIGN_IDENTITY:-}
if [[ "$UPDATE_MODE" == release || "$UPDATE_MODE" == ci ]]; then
    if [[ "$UPDATE_MODE" == release ]]; then
        [[ "$CODE_SIGN_IDENTITY" == 'Developer ID Application: '* ]] ||
            updater_error 'a Developer ID Application identity is required for public updater builds.'
    else
        # Compile and inspect production-shaped bundles without accessing any
        # signing identities. The result is not runnable or distributable.
        [[ -z "$CODE_SIGN_IDENTITY" ]] || updater_error 'CI mode does not accept a signing identity.'
        CODE_SIGN_IDENTITY=-
    fi
    feed_url='https://github.com/zeekens/epub-quickviewer/releases/download/appcast/appcast.xml'
elif [[ "$UPDATE_MODE" == fixture ]]; then
    [[ "$CODE_SIGN_IDENTITY" == 'Apple Development: '* ]] ||
        updater_error 'an Apple Development identity is required for fixtures.'
    fixture_id=${QUICKVIEWER_FIXTURE_ID:-}
    port=${QUICKVIEWER_FIXTURE_PORT:-}
    fixture_version=${QUICKVIEWER_FIXTURE_VERSION:-}
    [[ "$fixture_id" =~ ^[[:xdigit:]]{12}$ ]] || updater_error 'invalid fixture identifier.'
    [[ "$port" =~ ^[1-9][0-9]{0,4}$ && "$port" -ge 1024 && "$port" -le 65535 ]] ||
        updater_error 'invalid loopback port.'
    case "$fixture_version" in
        0.8)   fixture_build=80 ;;
        0.8.1) fixture_build=81 ;;
        *)     updater_error 'invalid fixture version.' ;;
    esac
    feed_url="http://localhost:$port/appcast.xml"
else
    updater_error 'invalid update build mode.'
fi
public_key=${QUICKVIEWER_UPDATE_PUBLIC_KEY:-}
[[ "$public_key" =~ ^[A-Za-z0-9+/]{43}=$ ]] ||
    updater_error 'a 32-byte Ed25519 public key (base64) is required.'
"$PWD/scripts/fetch-sparkle.sh" "$BUILD/sparkle"
APP_SWIFTC=(-D QUICKVIEWER_SPARKLE -F "$BUILD/sparkle" -framework Sparkle
            -Xlinker -rpath -Xlinker @executable_path/../Frameworks)

configure_updater() {
    local app_plist="$APP/Contents/Info.plist"
    local extension_plist="$APPEX/Contents/Info.plist"
    local bundle_id
    if [[ "$UPDATE_MODE" == fixture ]]; then
        bundle_id="com.zeekens.epubquickviewer.updatertest.$fixture_id"
        plist_set "$app_plist" CFBundleIdentifier -string "$bundle_id"
        plist_set "$extension_plist" CFBundleIdentifier -string "$bundle_id.quicklook"
        plist_set "$app_plist" CFBundleName -string 'Quickviewer Update Test'
        plist_set "$app_plist" CFBundleDisplayName -string 'Quickviewer Update Test'
        # Don't register the scratch reader/extension as an EPUB handler on this Mac.
        /usr/bin/plutil -remove CFBundleDocumentTypes "$app_plist"
        plist_set "$extension_plist" NSExtension.NSExtensionAttributes.QLSupportedContentTypes.0 -string "$bundle_id.epub"
        for info in "$app_plist" "$extension_plist"; do
            plist_set "$info" CFBundleShortVersionString -string "$fixture_version"
            plist_set "$info" CFBundleVersion -string "$fixture_build"
        done
        # Loopback-only fixture transport, never present in a public build.
        plist_add "$app_plist" NSAppTransportSecurity -xml '<dict><key>NSAllowsLocalNetworking</key><true/></dict>'
    else
        bundle_id=$(/usr/bin/plutil -extract CFBundleIdentifier raw "$app_plist")
    fi

    if [[ "$UPDATE_MODE" == ci ]]; then
        plist_add "$app_plist" QuickviewerCIOnly -bool YES
    fi

    plist_add "$app_plist" SUFeedURL -string "$feed_url"
    plist_add "$app_plist" SUPublicEDKey -string "$public_key"
    for key in SURequireSignedFeed SUVerifyUpdateBeforeExtraction SUEnableInstallerLauncherService; do
        plist_add "$app_plist" "$key" -bool YES
    done
    for key in SUEnableAutomaticChecks SUAutomaticallyUpdate SUAllowsAutomaticUpdates SUEnableSystemProfiling SUEnableJavaScript; do
        plist_add "$app_plist" "$key" -bool NO
    done
    # A missing/invalid feed signature never becomes acceptable after a timeout.
    plist_add "$app_plist" SUSignedFeedFailureExpirationInterval -integer 0
    cp Resources/app.entitlements "$BUILD/app-with-updater.entitlements"
    # PlistBuddy treats dots in entitlement names literally.
    local add=/usr/libexec/PlistBuddy item=com.apple.security.temporary-exception.mach-lookup.global-name
    "$add" -c "Add :$item array" "$BUILD/app-with-updater.entitlements"
    "$add" -c "Add :$item:0 string $bundle_id-spks" "$BUILD/app-with-updater.entitlements"
    "$add" -c "Add :$item:1 string $bundle_id-spki" "$BUILD/app-with-updater.entitlements"
    APP_ENTITLEMENTS="$BUILD/app-with-updater.entitlements"

    local framework="$APP/Contents/Frameworks/Sparkle.framework"
    mkdir -p "$APP/Contents/Frameworks"
    ditto "$BUILD/sparkle/Sparkle.framework" "$framework"
    cp "$BUILD/sparkle/LICENSE" "$APP/Contents/Resources/Sparkle-LICENSE.txt"
    local core="$framework/Versions/B"
    # App already has outgoing network access. No unsandboxed downloader to ship.
    rm -rf -- "$core/XPCServices/Downloader.xpc"
    local helper
    for helper in "$core/XPCServices/Installer.xpc" "$core/Autoupdate" "$core/Updater.app" "$framework"; do
        codesign --force "${SIGN_FLAGS[@]}" "$helper"
    done
}
