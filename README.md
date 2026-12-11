# epub-quickviewer

A lightweight native macOS EPUB viewer with a **Quick Look extension** — select
any `.epub` in Finder and press **space** to instantly see the book's cover,
metadata, estimated page count, table of contents, and full text.

Built with the Command Line Tools (`swiftc`); no Xcode project or IDE needed.
Only builds with the in-app updater use the pinned Sparkle framework.

![Quick Look preview showing cover, metadata, page estimate and contents](docs/screenshot.png)

## Components

| Target | Purpose |
| --- | --- |
| `EPUBPreview.appex` | Quick Look preview extension (`QLPreviewProvider`, data-based HTML reply). This is what Finder's spacebar uses. |
| `EPUB Quickviewer.app` | Minimal AppKit host app (required to register the appex). Opens EPUBs via ⌘O, drag & drop, or "Open With". |
| `epub-preview-cli` | Test harness: renders an EPUB to HTML and prints stats. |

All three share the same core (`Sources/Core/`):

- **`ZipArchive.swift`** — minimal ZIP reader (central directory +
  stored/deflate via the Compression framework). Also supports
  directory-format EPUBs (as Apple Books stores them).
- **`EPUBBook.swift`** — `container.xml` → OPF parsing (metadata, manifest,
  spine, cover), EPUB3 nav / EPUB2 NCX chapter titles, DRM detection, and
  fast UTF-8 byte-level text statistics.
- **`PreviewBuilder.swift`** — assembles one self-contained HTML page:
  header (cover, title, author, chapters / ≈pages / words), linked table of
  contents, and all chapters with images inlined as data URIs.

Page count is estimated as *(characters incl. spaces) / 1800*, the common
print-page approximation, computed over the whole book even when the rendered
preview is truncated by the text budget, subject to the chapter processing limits.

## Security posture

Book content is treated as untrusted input.

- The preview rebuilds chapter markup from a list of supported text elements
  and attributes. A content security policy limits image loads to inlined
  PNG, JPEG, GIF, and WebP data. The standalone app also disables JavaScript.
- Explicit web, mail, and in-page links are supported. Images must come from
  the book or be embedded as supported raster data.
- Archive reads cap individual entries, total read attempts, and total I/O and
  inflation work. Large or incomplete books can produce a partial preview.
- The final HTML is capped at 16 MB in the app and 8 MB in Finder Quick Look.
  Embedded raster images also have limits on data size, dimensions, and frame count.
- Directory EPUBs only read regular files beneath the book directory.
  Symlinks within the book tree are rejected.
- The Quick Look extension and app run in the App Sandbox with read-only
  access to user-selected files and the hardened runtime enabled.

## Build & install

```sh
./build.sh     # → build/EPUB Quickviewer.app (ad-hoc signed, arm64)
./install.sh   # → /Applications, registers the development Quick Look extension
```

Then select an `.epub` in Finder and press space. This development installer
never replaces a Developer ID-signed or updater-enabled copy. If you have
one of those installed, use its in-app updater or a notarized download.

GitHub tag releases are manual Apple Silicon builds with an ad-hoc signature,
not notarized, and without the in-app updater. The ZIP's SHA-256 checksum is
included with the release. Updater-enabled builds still have separate signing
and notarization requirements.

For a notarized release, open the downloaded archive, move the app to
**Applications**, and launch it once to register Quick Look.

If another app's preview shows instead, prioritize this one under
**System Settings → General → Login Items & Extensions → Quick Look**.

## In-app updates

On a release that includes the updater, choose **EPUB Quickviewer → Check for
Updates…**. If an update is available, choose **Install Update** and then
**Install and Relaunch** if prompted. Quickviewer downloads it inside the app, verifies
the signed update before unpacking it, and replaces the app and Quick Look
extension together.

There are no automatic checks or installs. Checking uses the signed official
release feed and sends no book details or system profile. Finder Quick Look
never checks for updates. An older build without the updater (including 0.7)
needs a one-time manual installation of a newer, updater-enabled release.

See [building, testing, and publishing updater releases](docs/updater.md).
The default development build omits the updater.

## Testing

```sh
Tests/make_sample_epub.sh sample.epub      # synthetic EPUB 3 fixture
./build/epub-preview-cli sample.epub out.html
```

Note: `qlmanage -p -o dir file.epub` crashes on macOS 26.5 for *all*
extension-based previews (Apple's included) — use `qlmanage -p file.epub`
(display mode) to test instead.

## Performance

Measured on an M2 Mac mini (cold, `-O` build):

| Book | Words | Render |
| --- | --- | --- |
| Synthetic 3-chapter sample | 4.7k | 19 ms |
| Typical novel | 123k | ~270 ms |
| Very long epic novel | 355k | ~850 ms |
