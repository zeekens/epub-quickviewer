# In-app updater: build and release

Only the standalone reader contains Sparkle. The Quick Look extension stays
sandboxed with read-only files and no network entitlement. The reader keeps
its hardened runtime and library validation. It enables only Sparkle's
Installer XPC service and the two exact, app-specific Mach names documented
in [Sparkle's sandboxing guide](https://sparkle-project.org/documentation/sandboxing/).
The network client entitlement already allows a user-directed download, so
the Downloader service is not embedded. No shell command, custom archive
unpacker, or bespoke replacement implementation runs for app updates.

## Developer testing

The default `./build.sh` builds locally without including Sparkle. To test
installing in the real UI on a Mac with a local Apple Development identity,
call:

```sh
Tests/check_updater.sh 'Apple Development: <identity name>'
```

This needs an unlocked macOS GUI session, an already-authorized Accessibility
client, Xcode Command Line Tools, and Python 3. It temporarily opens a
separate test app on that desktop. The test only addresses that app's unique
bundle ID. It creates its own private, disposable Ed25519 seed on disk, a
loopback-only feed, and two builds in scratch. It checks unsigned feed and
corrupt archive rejection before running **Check for Updates → Install Update
→ Install and Relaunch**. It checks the updated app, extension, signatures,
and reader window in a new process. The scratch app does not register
itself as an EPUB handler. It never uses the installed app, modifies
Gatekeeper, or uses production keys. An ad-hoc-signed probe fails to load
Sparkle with hardened runtime library validation enabled, so use a same-team
certificate for these builds; do not disable library validation.

The PR check also compiles the Sparkle-enabled reader with production feed
and sandbox settings using an ad-hoc signature and a freshly generated public
test key. It checks the resulting configuration, signed entitlements, and
installer separation. This CI-only build is not launched or packaged, does
not use any release secrets, and does not replace the real UI or notarized
distribution tests.

## Release preparation (not enabled in the legacy GitHub workflow)

1. Establish a dedicated Ed25519 release identity and securely retain the
   private key outside source control, together with a backup. Use only its
   public key when building the reader. A matching Developer ID Application
   identity and an Apple notarization setup are separately required for
   public distribution; Apple Development is for local testing only.
2. Build the production app. The release mode has a fixed HTTPS feed URL and
   no loopback exception, uses Developer ID signing with hardened runtime for
   the app, extension and helpers, and pins the official Sparkle 2.10.1 TAR
   archive and its SHA-256 digest. The two build-time inputs are the Apple
   signing identity name and the base64-encoded **public** Ed25519 key:
   ```sh
   QUICKVIEWER_UPDATE_MODE=release \
   QUICKVIEWER_CODE_SIGN_IDENTITY='Developer ID Application: <identity name>' \
   QUICKVIEWER_UPDATE_PUBLIC_KEY='<public key>' \
     ./build.sh
   ```
3. Notarize the Developer ID-signed bundle and staple it **before** making
   the final application zip. Verify the staple and Gatekeeper assessment on
   the packaged app, and verify that both the reader and extension display
   the expected version. Increase `CFBundleVersion` monotonically across
   releases. Do not repackage or alter the ZIP after giving it a signature.
4. Sign the release ZIP and appcast using the tools from the same verified
   Sparkle archive. `generate_appcast` can do both, with
   `--embed-release-notes` and `--maximum-deltas 0` for a full-archive-only
   feed. Use the actual immutable GitHub version-release asset URL and
   verify the output signatures. Use a protected release step isolated from
   pull requests and apply least privilege to credential access.
5. The client polls
   `https://github.com/zeekens/epub-quickviewer/releases/download/appcast/appcast.xml`
   **only** when asked. Bootstrap this stable URL before a public
   updater-enabled release, then publish each exact signed version ZIP
   before replacing the signed appcast asset that advertises it. Use a
   staged feed and a quarantined, notarized package to verify macOS's real
   distribution path, including a Finder Quick Look preview after upgrade.
   Require that test on the protected release job before publishing.
   The current tag workflow deliberately blocks new updater releases until
   it has been wired to this notarized pipeline.

The reader checks the feed's Ed25519 signature without a timeout fallback
and checks the archive signature **before extraction**. Sparkle performs
the install and relaunch. If the private update key is lost, the safest
recovery is a manually distributed, notarized replacement with a new key.
See the [Sparkle publishing guide](https://sparkle-project.org/documentation/publishing/).
