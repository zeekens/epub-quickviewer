import Foundation
import CPreviewSupport

/// Builds a single self-contained HTML page for an EPUB: metadata header,
/// cover, and the full spine content with images inlined as data URIs.
enum PreviewBuilder {
    static let imageBudgetTotal = 24_000_000   // bytes of raw image data, whole book
    static let imageBudgetSingle = 3_000_000   // skip individual images larger than this

    struct Rendering {
        let html: String
        let pages: Int
        let words: Int
    }

    static func render(_ book: EPUBBook, textBudget: Int = 4_000_000) -> Rendering {
        let analysis = book.analyze(textBudget: textBudget)
        let chapters = analysis.chapters
        let truncated = analysis.truncated
        let pages = analysis.pages
        let words = analysis.words

        var imageBudget = imageBudgetTotal
        var body = ""

        // Header ---------------------------------------------------------
        body += "<header class=\"book-header\">"
        if let coverPath = book.coverPath,
           let uri = dataURI(forPath: coverPath, in: book, budget: &imageBudget) {
            body += "<img class=\"cover\" src=\"\(uri)\" alt=\"Cover\">"
        }
        body += "<div class=\"book-meta\">"
        body += "<h1 class=\"book-title\">\(escape(book.title))</h1>"
        if !book.authors.isEmpty {
            body += "<p class=\"book-author\">\(escape(book.authors.joined(separator: ", ")))</p>"
        }
        var facts = ["\(chapters.count) chapter\(chapters.count == 1 ? "" : "s")",
                     "≈ \(pages) page\(pages == 1 ? "" : "s")"]
        if words > 0 { facts.append("\(formatCount(words)) words") }
        if book.isDRMProtected { facts.append("DRM-protected") }
        body += "<p class=\"book-facts\">\(facts.joined(separator: " &nbsp;·&nbsp; "))</p>"
        body += "</div></header>"

        if book.isDRMProtected {
            body += "<p class=\"notice\">This book is DRM-protected; its text cannot be displayed.</p>"
        }

        // Chapter list (anchors) ------------------------------------------
        let titledChapters = chapters.enumerated().filter { $0.element.title != nil }
        let uniqueTitles = Set(titledChapters.map { $0.element.title! })
        if titledChapters.count > 2, uniqueTitles.count > 2 {
            body += "<nav class=\"toc\"><h2>Contents</h2><ol>"
            for (index, chapter) in titledChapters {
                body += "<li><a href=\"#ch\(index)\">\(escape(chapter.title!))</a></li>"
            }
            body += "</ol></nav>"
        }

        // A spine path can appear more than once. Cross-document links use
        // its first preview occurrence; fragment-only links use this section.
        var chapterIndices: [String: Int] = [:]
        for (index, chapter) in chapters.enumerated() where chapterIndices[chapter.zipPath] == nil {
            chapterIndices[chapter.zipPath] = index
        }

        // Render once to learn which IDs survived all preview limits. Delay
        // internal hrefs until forward and backward targets are both known.
        var renderedChapters: [RenderedChapter] = []
        renderedChapters.reserveCapacity(chapters.count)
        for (index, chapter) in chapters.enumerated() {
            renderedChapters.append(renderChapter(chapter.bodyHTML, path: chapter.zipPath,
                                                  index: index, chapterIndices: chapterIndices,
                                                  book: book, imageBudget: &imageBudget))
        }
        for index in renderedChapters.indices {
            let chapter = renderedChapters[index]
            // Keep the emitted IDs, but release already assembled HTML.
            renderedChapters[index].jumps = []
            renderedChapters[index].tail = ""
            body += "<section class=\"chapter\" id=\"ch\(index)\">"
            for jump in chapter.jumps {
                body += jump.prefix
                if let anchor = jump.anchor, renderedChapters[jump.chapter].anchors.contains(anchor) {
                    body += " href=\"#\(anchor)\""
                } else {
                    body += " href=\"#ch\(jump.chapter)\""
                }
            }
            body += chapter.tail
            body += "</section>"
        }

        if truncated {
            body += "<p class=\"notice\">Preview truncated — the full book is longer.</p>"
        }

        return Rendering(html: shell(title: book.title, body: body),
                         pages: pages, words: words)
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
    private static let imageTypes: Set<String> = ["image/gif", "image/jpeg", "image/png", "image/webp"]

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
    }

    private static func renderChapter(_ html: String, path: String, index: Int,
                                      chapterIndices: [String: Int], book: EPUBBook,
                                      imageBudget: inout Int) -> RenderedChapter {
        guard !html.isEmpty else { return RenderedChapter() }
        let options = HTML_PARSE_NONET.rawValue | HTML_PARSE_NOERROR.rawValue
            | HTML_PARSE_NOWARNING.rawValue
        let document = html.utf8CString.withUnsafeBufferPointer { input in
            htmlReadMemory(input.baseAddress, Int32(input.count - 1), nil, "UTF-8", Int32(options))
        }
        guard let document else { return RenderedChapter(tail: escape(html)) }
        defer { xmlFreeDoc(document) }

        let directory = path.lastIndex(of: "/").map { String(path[...$0]) } ?? ""
        var output = RenderedChapter()
        var nodesRemaining = 100_000
        appendNodes(xmlDocGetRootElement(document), to: &output, depth: 0,
                    nodesRemaining: &nodesRemaining, chapterIndex: index, link: { href in
            chapterLink(href, directory: directory, index: index,
                        chapterIndices: chapterIndices, book: book)
        }, image: { source in
            chapterImage(source, directory: directory, book: book, budget: &imageBudget)
        })
        return output
    }

    private static func appendNodes(_ first: xmlNodePtr?, to output: inout RenderedChapter, depth: Int,
                                    nodesRemaining: inout Int, chapterIndex: Int,
                                    link: (String) -> ChapterLink?, image: (String) -> String?) {
        guard depth < 128 else { return }
        var next = first
        while let node = next, nodesRemaining > 0 {
            nodesRemaining -= 1
            next = node.pointee.next

            switch node.pointee.type {
            case XML_TEXT_NODE, XML_CDATA_SECTION_NODE:
                if let content = node.pointee.content { output.tail += escape(String(cString: content)) }
            case XML_ELEMENT_NODE:
                guard let name = node.pointee.name else { continue }
                let tag = String(cString: name)
                guard !omittedSubtrees.contains(tag) else { continue }

                let authoredAnchor = attribute("id", of: node)
                    ?? (tag == "a" ? attribute("name", of: node) : nil)
                let anchor = authoredAnchor.flatMap { value -> String? in
                    guard !value.isEmpty else { return nil }
                    let identifier = anchorID(value, chapter: chapterIndex)
                    return output.anchors.insert(identifier).inserted ? identifier : nil
                }
                let allowed = textElements.contains(tag)
                if !allowed, let anchor {
                    // Preserve a target on an image or a flattened element
                    // without restoring the original element or its attributes.
                    output.tail += "<span id=\"\(anchor)\"></span>"
                }

                if tag == "img" || tag == "image" || tag == "svg:image" {
                    let source = attribute("src", of: node) ?? attribute("href", of: node)
                        ?? attribute("xlink:href", of: node)
                    let alt = attribute("alt", of: node) ?? ""
                    if let source, let uri = image(source) {
                        output.tail += "<img src=\"\(uri)\" alt=\"\(escape(alt))\">"
                    } else {
                        output.tail += escape(alt)
                    }
                    continue
                }

                if allowed {
                    output.tail += "<\(tag)"
                    if let anchor { output.tail += " id=\"\(anchor)\"" }
                    if tag == "a", let href = attribute("href", of: node), let target = link(href) {
                        switch target {
                        case .external(let href):
                            output.tail += " href=\"\(escape(href))\""
                        case .jump(let chapter, let anchor):
                            output.jumps.append(.init(prefix: output.tail, chapter: chapter, anchor: anchor))
                            output.tail = ""
                        }
                    }
                    output.tail += ">"
                }
                if voidElements.contains(tag) { continue }
                appendNodes(node.pointee.children, to: &output, depth: depth + 1,
                            nodesRemaining: &nodesRemaining, chapterIndex: chapterIndex,
                            link: link, image: image)
                if allowed { output.tail += "</\(tag)>" }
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
        guard !href.isEmpty,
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

    private static func chapterImage(_ source: String, directory: String, book: EPUBBook,
                                     budget: inout Int) -> String? {
        let limit = min(budget, imageBudgetSingle)
        guard limit > 0 else { return nil }
        if source.hasPrefix("data:"),
           let comma = source.firstIndex(of: ","),
           source[..<comma].hasSuffix(";base64") {
            let mime = String(source[source.index(source.startIndex, offsetBy: 5)..<comma].dropLast(7))
            let encoded = source[source.index(after: comma)...]
            guard imageTypes.contains(mime), encoded.utf8.count <= ((limit + 2) / 3) * 4,
                  let data = Data(base64Encoded: String(encoded)), data.count <= limit else { return nil }
            budget -= data.count
            return "data:\(mime);base64,\(data.base64EncodedString())"
        }
        guard let resolved = book.resolve(href: source, relativeTo: directory) else { return nil }
        return dataURI(forPath: resolved, in: book, budget: &budget)
    }

    private static func dataURI(forPath path: String, in book: EPUBBook,
                                budget: inout Int) -> String? {
        let mime = book.mediaType(forPath: path).lowercased()
        let limit = min(budget, imageBudgetSingle)
        guard imageTypes.contains(mime), limit > 0,
              let data = book.archive.read(path, limit: limit) else { return nil }
        budget -= data.count
        return "data:\(mime);base64,\(data.base64EncodedString())"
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
