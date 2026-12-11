#!/bin/bash
# Build "EPUB Quickviewer.app" with its Quick Look preview extension using only
# the Command Line Tools (no Xcode required). Default: ad-hoc signed, arm64.
set -euo pipefail
cd "$(dirname "$0")"

TARGET="arm64-apple-macos13.0"
UPDATE_MODE=${QUICKVIEWER_UPDATE_MODE:-disabled}
BUILD=build
# A compile-only PR check must not replace the ordinary installer input.
if [[ "$UPDATE_MODE" == ci ]]; then BUILD=build/ci-updater; fi
APP="$BUILD/EPUB Quickviewer.app"
APPEX="$APP/Contents/PlugIns/EPUBPreview.appex"
CORE=(Sources/Core/ZipArchive.swift Sources/Core/EPUBBook.swift Sources/Core/PreviewBuilder.swift)
SDK="$(xcrun --sdk macosx --show-sdk-path)"
SWIFTC=(swiftc -O -target "$TARGET" -I Sources/CPreviewSupport -Xcc "-I$SDK/usr/include/libxml2")

rm -rf "$BUILD"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APPEX/Contents/MacOS"

APP_ENTITLEMENTS=Resources/app.entitlements
CODE_SIGN_IDENTITY=-
APP_SWIFTC=()
if [[ "$UPDATE_MODE" != disabled ]]; then
    source scripts/configure-updater.sh
fi
SIGN_FLAGS=(--sign "$CODE_SIGN_IDENTITY" --options runtime)
if [[ "$UPDATE_MODE" == release ]]; then SIGN_FLAGS+=(--timestamp); fi

echo "==> Compiling CLI test harness"
"${SWIFTC[@]}" -module-name epubcli "${CORE[@]}" Sources/CLI/main.swift \
    -o "$BUILD/epub-preview-cli"

echo "==> Compiling app"
"${SWIFTC[@]}" -parse-as-library -module-name EPUBQuickviewer \
    "${CORE[@]}" Sources/App/AppMain.swift \
    -framework AppKit -framework WebKit ${APP_SWIFTC[@]+"${APP_SWIFTC[@]}"} \
    -o "$APP/Contents/MacOS/EPUB Quickviewer"

echo "==> Compiling Quick Look extension"
"${SWIFTC[@]}" -parse-as-library -application-extension -module-name EPUBPreview \
    "${CORE[@]}" Sources/Extension/PreviewProvider.swift \
    -framework QuickLookUI \
    -Xlinker -e -Xlinker _NSExtensionMain \
    -o "$APPEX/Contents/MacOS/EPUBPreview"

echo "==> Assembling bundles"
cp Resources/App-Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp Resources/Appex-Info.plist "$APPEX/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"

if [[ "$UPDATE_MODE" != disabled ]]; then configure_updater; fi

echo "==> Signing"
xattr -cr "$APP"
codesign --force "${SIGN_FLAGS[@]}" --entitlements Resources/appex.entitlements "$APPEX"
codesign --force "${SIGN_FLAGS[@]}" --entitlements "$APP_ENTITLEMENTS" "$APP"
codesign --verify --deep --strict "$APP"

if [[ "$UPDATE_MODE" == release ]] &&
   ! codesign -dv --verbose=4 "$APP" 2>&1 | grep -q '^Authority=Developer ID Application: '; then
    echo "Expected a Developer ID Application signature." >&2
    exit 1
fi

echo "==> Done: $APP"
