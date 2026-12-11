import Foundation
import CPreviewSupport
import ImageIO
import UniformTypeIdentifiers

/// Builds a single self-contained HTML page for an EPUB: metadata header,
/// cover, and the full spine content with images inlined as data URIs.
enum PreviewBuilder {
    static let maxHTMLBytes = 16_000_000
    static let quickLookHTMLBytes = 8_000_000
    private static let imageBudgetSingle = 3_000_000
    private static let maxAttributeBytes = 4_096
    private static let truncationNotice = "<p class=\"notice\">Preview truncated — some book content could not be included.</p>"

    struct Rendering {
        let html: String
        let pages: Int
        let words: Int
    }

    static func render(_ book: EPUBBook, textBudget: Int = 4_000_000,
                       htmlBudget: Int = maxHTMLBytes,
                       archiveBudget: EPUBReadBudget = EPUBReadBudget()) -> Rendering {
        var archiveBudget = archiveBudget
        var truncated = false
        var images = ImageBudget()
        // Reserve the fixed parts of the page and room for the reading stats,
        // which are finalized after the cover and chapter illustrations.
        let limit = min(max(htmlBudget, 64_000), maxHTMLBytes)
        let factsBudget = 256
        var remaining = limit - shell(title: book.title, body: "").utf8.count
                      - truncationNotice.utf8.count - factsBudget

        let headerStart = "<header class=\"book-header\">"
        var metadata = "<div class=\"book-meta\">"
        metadata += "<h1 class=\"book-title\">\(escape(book.title))</h1>"
        if !book.authors.isEmpty {
            metadata += "<p class=\"book-author\">\(escape(book.authors.joined(separator: ", ")))</p>"
        }
        var headerEnd = "</div></header>"
        if book.isDRMProtected {
            headerEnd += "<p class=\"notice\">This book is DRM-protected; its text cannot be displayed.</p>"
        }
        var body = headerStart
        remaining -= headerStart.utf8.count + metadata.utf8.count + headerEnd.utf8.count
        if let coverPath = book.coverPath,
           let uri = dataURI(forPath: coverPath, in: book, images: &images,
                             archiveBudget: &archiveBudget, htmlSpace: remaining - 64) {
            let cover = "<img class=\"cover\" src=\"\(uri)\" alt=\"Cover\">"
            body += cover
            remaining -= cover.utf8.count
        }

        var analysis = book.preparePreview(textBudget: textBudget, budget: &archiveBudget)
        let chapters = analysis.chapters
        // A spine path can appear more than once. Cross-document links use
        // its first preview occurrence; fragment-only links use this section.
        var chapterIndices: [String: Int] = [:]
        for (index, chapter) in chapters.enumerated() where chapterIndices[chapter.zipPath] == nil {
            chapterIndices[chapter.zipPath] = index
        }

        // Render once to learn which IDs survived all preview limits. Delay
        // internal hrefs until forward and backward targets are both known.
        var renderedChapters: [RenderedChapter] = []
        var nodesRemaining = 250_000
        for (index, chapter) in chapters.enumerated() {
            let wrapper = sectionStart(index).utf8.count + "</section>".utf8.count
            guard remaining > wrapper, nodesRemaining > 0 else { truncated = true; break }
            let rendered = renderChapter(chapter.bodyHTML, path: chapter.zipPath, index: index,
                                         chapterIndices: chapterIndices, book: book,
                                         images: &images, archiveBudget: &archiveBudget,
                                         bytesRemaining: remaining - wrapper,
                                         nodesRemaining: &nodesRemaining)
            remaining = rendered.bytesRemaining
            renderedChapters.append(rendered)
            if rendered.skippedSubtree { truncated = true }
            if rendered.reachedLimit { truncated = true; break }
        }

        book.collectRemainingStatistics(&analysis, budget: &archiveBudget)
        let pages = analysis.pages
        let words = analysis.words
        let chapterCount = renderedChapters.count
        var facts = ["\(chapterCount) chapter\(chapterCount == 1 ? "" : "s")",
                     "≈ \(pages) page\(pages == 1 ? "" : "s")"]
        if words > 0 { facts.append("\(formatCount(words)) words") }
        if book.isDRMProtected { facts.append("DRM-protected") }
        let factsHTML = "<p class=\"book-facts\">\(facts.joined(separator: " &nbsp;·&nbsp; "))</p>"
        body += metadata
        if factsHTML.utf8.count <= factsBudget {
            body += factsHTML
            remaining -= factsHTML.utf8.count
        }
        body += headerEnd
        remaining += factsBudget

        // Reserve chapter content first so long tables of contents cannot
        // displace the text. Include entries only for rendered sections.
        let titles = chapters.prefix(renderedChapters.count).enumerated().compactMap { index, chapter in
            chapter.title.map { (index, $0) }
        }
        if titles.count > 2, Set(titles.map { $0.1 }).count > 2 {
            let end = "</ol></nav>"
            let start = "<nav class=\"toc\"><h2>Contents</h2><ol>"
            var contents = start
            for (index, title) in titles {
                let entry = "<li><a href=\"#ch\(index)\">\(escape(title))</a></li>"
                guard contents.utf8.count + entry.utf8.count + end.utf8.count <= remaining else {
                    truncated = true
                    break
                }
                contents += entry
            }
            if contents != start { body += contents + end }
        }

        for index in renderedChapters.indices {
            let chapter = renderedChapters[index]
            // Keep the emitted IDs, but release already assembled HTML.
            renderedChapters[index].jumps = []
            renderedChapters[index].tail = ""
            body += sectionStart(index)
            for jump in chapter.jumps {
                body += jump.prefix
                guard renderedChapters.indices.contains(jump.chapter) else { continue }
                if let anchor = jump.anchor, renderedChapters[jump.chapter].anchors.contains(anchor) {
                    body += " href=\"#\(anchor)\""
                } else {
                    body += " href=\"#ch\(jump.chapter)\""
                }
            }
            body += chapter.tail
            body += "</section>"
        }

        if truncated || analysis.truncated || images.limited || archiveBudget.exhausted {
            body += truncationNotice
        }

        return Rendering(html: shell(title: book.title, body: body),
                         pages: pages, words: words)
    }

    private static func sectionStart(_ index: Int) -> String {
        "<section class=\"chapter\" id=\"ch\(index)\">"
    }

    static func errorHTML(fileName: String, message: String) -> String {
        let body = """
        <header class="book-header"><div class="book-meta">
        <h1 class="book-title">\(escape(fileName))</h1>
        <p class="notice">\(escape(message))</p>
        </div></header>
        """
        return shell(title: fileName, body: body)
    }

    // MARK: - Chapter HTML

    private static let textElements: Set<String> = [
        "a", "abbr", "article", "aside", "b", "bdi", "bdo", "blockquote", "br",
        "caption", "cite", "code", "dd", "del", "details", "dfn", "div", "dl", "dt",
        "em", "figcaption", "figure", "h1", "h2", "h3", "h4", "h5", "h6", "hr", "i",
        "kbd", "li", "main", "mark", "ol", "p", "pre", "q", "rp", "rt", "ruby", "s",
        "samp", "section", "small", "span", "strong", "sub", "summary", "sup", "table",
        "tbody", "td", "th", "thead", "tfoot", "tr", "u", "ul", "var", "wbr",
    ]
    private static let voidElements: Set<String> = ["br", "hr", "wbr"]
    private static let omittedSubtrees: Set<String> = [
        "head", "script", "style", "template", "iframe", "object", "embed",
        "audio", "video", "math",
    ]
    private static let imageTypes: [String: UTType] = [
        "image/gif": .gif, "image/jpeg": .jpeg, "image/png": .png, "image/webp": .webP,
    ]

    private enum ChapterLink {
        case external(String)
        case jump(chapter: Int, anchor: String?)
    }

    private struct RenderedChapter {
        struct Jump {
            let prefix: String
            let chapter: Int
            let anchor: String?
        }

        // Each prefix contains the HTML that precedes a deferred href.
        var jumps: [Jump] = []
        var tail = ""
        var anchors: Set<String> = []
        var bytesRemaining: Int
        var reachedLimit = false
        var skippedSubtree = false

        mutating func reserve(_ count: Int) -> Bool {
            guard count <= bytesRemaining else { reachedLimit = true; return false }
            bytesRemaining -= count
            return true
        }

        mutating func append(_ html: String) {
            if reserve(html.utf8.count) { tail += html }
        }

        mutating func appendText(_ text: String) {
            let escaped = PreviewBuilder.escapeTextPrefix(text, to: bytesRemaining)
            append(escaped.html)
            if escaped.truncated { reachedLimit = true }
        }
    }

    /// The output budget applies after escaping, but the cut must stay at a
    /// grapheme boundary in the original text.
    static func escapeTextPrefix(_ text: String, to byteLimit: Int) -> (html: String, truncated: Bool) {
        // Escaping expands each UTF-8 byte into at most six bytes.
        if text.utf8.count <= byteLimit / 6 { return (escape(text), false) }

        var end = text.startIndex
        var remaining = byteLimit
        while end < text.endIndex {
            let next = text.index(after: end)
            var escapedBytes = 0
            for byte in text[end..<next].utf8 {
                switch byte {
                case 0x22: escapedBytes += 6  // &quot;
                case 0x26: escapedBytes += 5  // &amp;
                case 0x3C, 0x3E: escapedBytes += 4  // &lt; or &gt;
                default: escapedBytes += 1
                }
            }
            guard escapedBytes <= remaining else { break }
            remaining -= escapedBytes
            end = next
        }
        return (escape(String(text[..<end])), end != text.endIndex)
    }

    private static func renderChapter(_ html: String, path: String, index: Int,
                                      chapterIndices: [String: Int], book: EPUBBook,
                                      images: inout ImageBudget, archiveBudget: inout EPUBReadBudget,
                                      bytesRemaining: Int, nodesRemaining: inout Int) -> RenderedChapter {
        var output = RenderedChapter(bytesRemaining: bytesRemaining)
        guard !html.isEmpty else { return output }
        let options = HTML_PARSE_NONET.rawValue | HTML_PARSE_NOERROR.rawValue
            | HTML_PARSE_NOWARNING.rawValue
        let document = html.utf8CString.withUnsafeBufferPointer { input in
            htmlReadMemory(input.baseAddress, Int32(input.count - 1), nil, "UTF-8", Int32(options))
        }
        guard let document else { output.appendText(html); return output }
        defer { xmlFreeDoc(document) }

        let directory = path.lastIndex(of: "/").map { String(path[...$0]) } ?? ""
        appendNodes(xmlDocGetRootElement(document), to: &output, depth: 0,
                    nodesRemaining: &nodesRemaining, chapterIndex: index, link: { href in
            chapterLink(href, directory: directory, index: index,
                        chapterIndices: chapterIndices, book: book)
        }, image: { source, htmlSpace in
            chapterImage(source, directory: directory, book: book, images: &images,
                         archiveBudget: &archiveBudget, htmlSpace: htmlSpace)
        })
        return output
    }

    private static func appendNodes(_ first: xmlNodePtr?, to output: inout RenderedChapter, depth: Int,
                                    nodesRemaining: inout Int, chapterIndex: Int,
                                    link: (String) -> ChapterLink?, image: (String, Int) -> String?) {
        guard first != nil else { return }
        guard depth < 128 else { output.skippedSubtree = true; return }
        var next = first
        while let node = next, !output.reachedLimit {
            guard nodesRemaining > 0 else { output.reachedLimit = true; return }
            nodesRemaining -= 1
            next = node.pointee.next

            switch node.pointee.type {
            case XML_TEXT_NODE, XML_CDATA_SECTION_NODE:
                if let content = node.pointee.content { output.appendText(String(cString: content)) }
            case XML_ELEMENT_NODE:
                guard let name = node.pointee.name else { continue }
                let tag = String(cString: name)
                guard !omittedSubtrees.contains(tag) else { continue }

                let authoredAnchor = attribute("id", of: node)
                    ?? (tag == "a" ? attribute("name", of: node) : nil)
                let anchor = authoredAnchor.flatMap { value -> String? in
                    guard !value.isEmpty, value.utf8.count <= maxAttributeBytes else { return nil }
                    let identifier = anchorID(value, chapter: chapterIndex)
                    return output.anchors.contains(identifier) ? nil : identifier
                }
                let allowed = textElements.contains(tag)
                if !allowed, let anchor {
                    // Preserve a target on an image or a flattened element
                    // without restoring the original element or its attributes.
                    output.append("<span id=\"\(anchor)\"></span>")
                    if output.reachedLimit { return }
                    output.anchors.insert(anchor)
                }

                if tag == "img" || tag == "image" || tag == "svg:image" {
                    let source = attribute("src", of: node) ?? attribute("href", of: node)
                        ?? attribute("xlink:href", of: node)
                    let alt = attribute("alt", of: node) ?? ""
                    let safeAlt = escape(alt.utf8.count <= maxAttributeBytes ? alt : "")
                    if let source, let uri = image(source, output.bytesRemaining - safeAlt.utf8.count - 24) {
                        output.append("<img src=\"\(uri)\" alt=\"\(safeAlt)\">")
                    } else {
                        output.appendText(alt)
                    }
                    continue
                }

                let isVoid = voidElements.contains(tag)
                let closing = allowed && !isVoid ? "</\(tag)>" : ""
                if allowed {
                    var opening = "<\(tag)"
                    if let anchor { opening += " id=\"\(anchor)\"" }
                    var jump: (chapter: Int, anchor: String?)?
                    if tag == "a", let href = attribute("href", of: node), let target = link(href) {
                        switch target {
                        case .external(let href):
                            opening += " href=\"\(escape(href))\""
                        case .jump(let chapter, let anchor):
                            jump = (chapter, anchor)
                        }
                    }
                    // The longest possible link includes either the authored
                    // anchor or the fallback section, plus the href markup.
                    let deferred = jump.map { max($0.anchor?.utf8.count ?? 0, "ch\($0.chapter)".utf8.count) + 10 } ?? 0
                    guard output.reserve(opening.utf8.count + 1 + deferred + closing.utf8.count) else { return }
                    output.tail += opening
                    if let anchor { output.anchors.insert(anchor) }
                    if let jump {
                        output.jumps.append(.init(prefix: output.tail, chapter: jump.chapter, anchor: jump.anchor))
                        output.tail = ""
                    }
                    output.tail += ">"
                }
                if isVoid { continue }
                appendNodes(node.pointee.children, to: &output, depth: depth + 1,
                            nodesRemaining: &nodesRemaining, chapterIndex: chapterIndex,
                            link: link, image: image)
                output.tail += closing
            default:
                continue
            }
        }
    }

    private static func attribute(_ name: String, of node: xmlNodePtr) -> String? {
        guard let value = epub_html_attribute(node, name) else { return nil }
        defer { epub_free_xml_string(value) }
        return String(cString: value)
    }

    /// Encode, rather than slugify, so distinct authored IDs stay distinct.
    /// The prefix cannot collide with the generated table of contents IDs.
    private static func anchorID(_ value: String, chapter: Int) -> String {
        let encoded = Data(value.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "ch\(chapter)-a-\(encoded)"
    }

    private static func chapterLink(_ href: String, directory: String, index: Int,
                                    chapterIndices: [String: Int], book: EPUBBook) -> ChapterLink? {
        guard !href.isEmpty, href.utf8.count <= maxAttributeBytes,
              !href.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let url = URLComponents(string: href) else { return nil }
        switch url.scheme?.lowercased() {
        case "http", "https": return url.host?.isEmpty == false ? .external(href) : nil
        case "mailto": return url.path.isEmpty ? nil : .external(href)
        case nil: break
        default: return nil
        }

        guard url.host == nil, url.percentEncodedQuery == nil else { return nil }
        let targetChapter: Int
        if url.percentEncodedPath.isEmpty {
            targetChapter = index
        } else {
            guard let path = book.resolve(href: url.percentEncodedPath, relativeTo: directory),
                  let destination = chapterIndices[path] else { return nil }
            targetChapter = destination
        }
        let anchor = url.fragment.flatMap { $0.isEmpty ? nil : anchorID($0, chapter: targetChapter) }
        return .jump(chapter: targetChapter, anchor: anchor)
    }

    private struct ImageBudget {
        private var bytesRemaining = 8_000_000
        private var pixelsRemaining = 48_000_000
        private var attemptsRemaining = 256
        var limited = false

        mutating func beginImage(htmlSpace: Int) -> Int? {
            // Leave room for the data URI header, then account for base64.
            guard attemptsRemaining > 0, pixelsRemaining > 0, htmlSpace > 64 else {
                limited = true
                return nil
            }
            let limit = min(imageBudgetSingle, bytesRemaining, (htmlSpace - 64) / 4 * 3)
            guard limit > 0 else { limited = true; return nil }
            attemptsRemaining -= 1
            return limit
        }

        mutating func dataURI(_ data: Data, mime: String) -> String? {
            // Inspect the raster format and frame dimensions before passing
            // the compressed resource on to the WebKit image decoder.
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithData(data as CFData, options),
                  let type = CGImageSourceGetType(source),
                  type as String == imageTypes[mime]?.identifier else {
                limited = true
                return nil
            }
            let frames = CGImageSourceGetCount(source)
            guard frames > 0, frames <= 120 else { limited = true; return nil }
            let frameLimit = min(16_000_000, pixelsRemaining) / frames
            var maxWidth = 0
            var maxHeight = 0
            for index in 0..<frames {
                guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, options) as? [CFString: Any],
                      let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...8_192).contains(width),
                      let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...8_192).contains(height) else {
                    limited = true
                    return nil
                }
                maxWidth = max(maxWidth, width)
                maxHeight = max(maxHeight, height)
                guard maxWidth <= frameLimit / maxHeight else { limited = true; return nil }
            }
            bytesRemaining -= data.count
            pixelsRemaining -= maxWidth * maxHeight * frames
            return "data:\(mime);base64,\(data.base64EncodedString())"
        }
    }

    private static func chapterImage(_ source: String, directory: String, book: EPUBBook,
                                     images: inout ImageBudget, archiveBudget: inout EPUBReadBudget,
                                     htmlSpace: Int) -> String? {
        if source.hasPrefix("data:"),
           let comma = source.firstIndex(of: ","),
           source[..<comma].hasSuffix(";base64") {
            let mime = String(source[source.index(source.startIndex, offsetBy: 5)..<comma].dropLast(7))
            let encoded = source[source.index(after: comma)...]
            guard imageTypes[mime] != nil, let limit = images.beginImage(htmlSpace: htmlSpace) else { return nil }
            guard encoded.utf8.count <= ((limit + 2) / 3) * 4,
                  let data = Data(base64Encoded: String(encoded)), data.count <= limit else {
                images.limited = true
                return nil
            }
            return images.dataURI(data, mime: mime)
        }
        guard source.utf8.count <= maxAttributeBytes,
              let resolved = book.resolve(href: source, relativeTo: directory) else { return nil }
        return dataURI(forPath: resolved, in: book, images: &images,
                       archiveBudget: &archiveBudget, htmlSpace: htmlSpace)
    }

    private static func dataURI(forPath path: String, in book: EPUBBook,
                                images: inout ImageBudget, archiveBudget: inout EPUBReadBudget,
                                htmlSpace: Int) -> String? {
        let mime = book.mediaType(forPath: path).lowercased()
        guard imageTypes[mime] != nil, let limit = images.beginImage(htmlSpace: htmlSpace) else { return nil }
        guard let data = book.archive.read(path, limit: limit, budget: &archiveBudget) else {
            images.limited = true
            return nil
        }
        return images.dataURI(data, mime: mime)
    }

    // MARK: - Page shell

    private static func shell(title: String, body: String) -> String {
        """
        <!DOCTYPE html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(escape(title))</title>
        <style>
        :root { color-scheme: light dark; }
        * { box-sizing: border-box; }
        body {
            margin: 0; padding: 0 24px 48px;
            font: 16px/1.6 -apple-system, "New York", Georgia, serif;
            font-family: ui-serif, "New York", Georgia, serif;
            background: #fffdf8; color: #1c1b19;
            max-width: 42em; margin: 0 auto;
            -webkit-text-size-adjust: 100%;
            word-wrap: break-word;
        }
        @media (prefers-color-scheme: dark) {
            body { background: #1d1c1a; color: #d8d5cf; }
        }
        .book-header {
            display: flex; gap: 20px; align-items: flex-end;
            padding: 28px 0 20px;
            border-bottom: 1px solid rgba(128,128,128,.35);
            margin-bottom: 24px;
        }
        .cover {
            max-width: 110px; max-height: 160px;
            border-radius: 4px;
            box-shadow: 0 2px 10px rgba(0,0,0,.3);
            flex-shrink: 0;
        }
        .book-title { font-size: 1.7em; line-height: 1.2; margin: 0 0 6px; }
        .book-author { margin: 0 0 8px; font-style: italic; opacity: .85; }
        .book-facts {
            margin: 0;
            font: 12px/1.4 -apple-system, system-ui, sans-serif;
            text-transform: uppercase; letter-spacing: .06em;
            opacity: .6;
        }
        .notice {
            font-family: -apple-system, system-ui, sans-serif;
            font-size: .9em; opacity: .7;
            border-left: 3px solid rgba(128,128,128,.5);
            padding: 6px 12px; margin: 20px 0;
        }
        .toc { margin: 0 0 28px; font-family: -apple-system, system-ui, sans-serif; font-size: .9em; }
        .toc h2 { font-size: .85em; text-transform: uppercase; letter-spacing: .08em; opacity: .6; margin: 0 0 8px; }
        .toc ol { margin: 0; padding-left: 1.4em; columns: 2; column-gap: 2em; }
        .toc li { margin: 2px 0; break-inside: avoid; }
        .toc a { color: inherit; text-decoration: none; opacity: .85; }
        .toc a:hover { text-decoration: underline; }
        .chapter { margin-bottom: 2.5em; }
        .chapter + .chapter { border-top: 1px solid rgba(128,128,128,.25); padding-top: 2.5em; }
        .chapter img { max-width: 100%; height: auto; }
        .chapter h1, .chapter h2, .chapter h3 { line-height: 1.25; }
        .chapter p { margin: 0 0 0; text-indent: 1.4em; }
        .chapter p:first-of-type, .chapter h1 + p, .chapter h2 + p, .chapter h3 + p { text-indent: 0; }
        .chapter blockquote { margin: 1em 1.5em; opacity: .9; }
        .chapter pre { overflow-x: auto; font-size: .85em; }
        .chapter table { border-collapse: collapse; max-width: 100%; }
        .chapter td, .chapter th { border: 1px solid rgba(128,128,128,.4); padding: 4px 8px; }
        a { color: #b3541e; }
        @media (prefers-color-scheme: dark) { a { color: #e0956b; } }
        </style>
        </head>
        <body>\(body)</body>
        </html>
        """
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func formatCount(_ n: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: n)) ?? String(n)
    }
}
