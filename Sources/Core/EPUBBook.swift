import Foundation

/// Parsed EPUB: metadata, spine-ordered chapters, and resource access.
final class EPUBBook {
    struct ManifestItem {
        let id: String
        let href: String       // zip path, resolved relative to the OPF
        let mediaType: String
    }

    struct Chapter {
        let zipPath: String
        let title: String?
        let bodyHTML: String
        let textLength: Int
    }

    enum EPUBError: Error, LocalizedError {
        case notAZip, noContainer, noOPF, drmProtected

        var errorDescription: String? {
            switch self {
            case .notAZip: return "Not a valid EPUB (ZIP) file"
            case .noContainer: return "Missing META-INF/container.xml"
            case .noOPF: return "Missing or unreadable OPF package document"
            case .drmProtected: return "This book is DRM-protected"
            }
        }
    }

    let archive: EPUBContainer
    private(set) var title = "Untitled"
    private(set) var authors: [String] = []
    private(set) var language: String?
    private(set) var manifest: [String: ManifestItem] = [:]  // by id
    private(set) var manifestByPath: [String: ManifestItem] = [:]
    private(set) var spinePaths: [String] = []               // zip paths in reading order
    private(set) var coverPath: String?
    private(set) var isDRMProtected = false
    private(set) var navTitles: [String: String] = [:]       // zip path → TOC title

    private static let metadataLimit = 4 << 20
    private static let chapterLimit = 16 << 20
    private var opfDirectory = ""
    private var hasMissingSpineReferences = false

    init(url: URL) throws {
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
        if isDirectory.boolValue {
            guard let directory = DirectoryContainer(root: url) else { throw EPUBError.noContainer }
            archive = directory
        } else if let zip = ZipArchive(url: url) {
            archive = zip
        } else {
            throw EPUBError.notAZip
        }

        if archive.contains("META-INF/encryption.xml") {
            isDRMProtected = true
        }

        var metadataBudget = EPUBReadBudget(reads: 4, bytes: 32 << 20)
        guard let containerData = archive.read("META-INF/container.xml", limit: Self.metadataLimit,
                                               budget: &metadataBudget),
              let rootfile = ContainerXMLParser.rootfilePath(in: containerData),
              let opfPath = resolve(href: rootfile, relativeTo: "") else {
            throw EPUBError.noContainer
        }
        if let slash = opfPath.lastIndex(of: "/") {
            opfDirectory = String(opfPath[..<slash]) + "/"
        }
        guard let opfData = archive.read(opfPath, limit: Self.metadataLimit, budget: &metadataBudget) else {
            throw EPUBError.noOPF
        }

        let opf = OPFParser()
        opf.parse(opfData)
        if let t = opf.title, !t.isEmpty { title = Self.displayText(t, limit: 1_024) }
        authors = opf.creators.prefix(16).map { Self.displayText($0, limit: 256) }
        language = opf.language

        for item in opf.manifestItems {
            guard let resolved = resolve(href: item.href, relativeTo: opfDirectory) else { continue }
            let entry = ManifestItem(id: item.id, href: resolved, mediaType: item.mediaType)
            manifest[item.id] = entry
            manifestByPath[resolved] = entry
        }

        spinePaths = opf.spineIDRefs.compactMap { manifest[$0]?.href }
        hasMissingSpineReferences = spinePaths.count != opf.spineIDRefs.count

        // Cover: EPUB3 "cover-image" property, else EPUB2 <meta name="cover">.
        if let coverID = opf.coverImagePropertyID ?? opf.coverMetaContent,
           let item = manifest[coverID], item.mediaType.hasPrefix("image/") {
            coverPath = item.href
        }

        loadNavTitles(navItemID: opf.navItemID, budget: &metadataBudget)
    }

    /// Chapter titles from the navigation document: EPUB3 nav, else NCX.
    private func loadNavTitles(navItemID: String?, budget: inout EPUBReadBudget) {
        var entries: [(href: String, title: String)] = []
        var baseDir = ""

        if let navID = navItemID, let item = manifest[navID],
           let data = archive.read(item.href, limit: Self.metadataLimit, budget: &budget) {
            baseDir = directory(of: item.href)
            entries = NavDocParser.entries(in: data)
        } else if let ncx = manifest.values.first(where: { $0.mediaType == "application/x-dtbncx+xml" }),
                  let data = archive.read(ncx.href, limit: Self.metadataLimit, budget: &budget) {
            baseDir = directory(of: ncx.href)
            entries = NCXParser.entries(in: data)
        }

        for (href, title) in entries {
            guard let path = resolve(href: href, relativeTo: baseDir) else { continue }
            if navTitles[path] == nil, !title.isEmpty {
                navTitles[path] = Self.displayText(title, limit: 512)
            }
        }
    }

    private func directory(of path: String) -> String {
        if let slash = path.lastIndex(of: "/") { return String(path[..<slash]) + "/" }
        return ""
    }

    struct Analysis {
        fileprivate(set) var chapters: [Chapter] = []
        fileprivate(set) var truncated: Bool
        fileprivate(set) var words = 0
        fileprivate var chars = 0
        fileprivate var nextChapter = 0
        fileprivate var processedBytes = 0

        // ≈ printed pages: (chars, including spaces) / 1800.
        var pages: Int { max(1, Int((Double(chars) / 1800.0).rounded())) }
    }

    /// Keep only the chapter text needed for display. The renderer can spend
    /// the remaining archive budget on artwork before counting later chapters.
    func preparePreview(textBudget: Int, budget: inout EPUBReadBudget) -> Analysis {
        var analysis = Analysis(truncated: hasMissingSpineReferences)
        var kept = 0
        while kept < textBudget, let chapter = readChapter(for: &analysis, budget: &budget) {
            let title = navTitles[chapter.path]
                ?? XHTMLBody.firstHeading(in: chapter.body)
                ?? XHTMLBody.documentTitle(in: chapter.xhtml)
            let available = textBudget - kept
            let bytes = chapter.body.utf8.count
            let preview = bytes <= available ? chapter.body : PreviewSourcePrefix.truncate(chapter.body, to: available)
            analysis.chapters.append(Chapter(zipPath: chapter.path,
                                             title: title.map { Self.displayText($0, limit: 512) },
                                             bodyHTML: preview, textLength: chapter.textLength))
            kept += min(bytes, available)
            if bytes > available { analysis.truncated = true }
        }
        if analysis.nextChapter < spinePaths.count { analysis.truncated = true }
        return analysis
    }

    /// Resume at the first unread chapter with whatever budget remains.
    func collectRemainingStatistics(_ analysis: inout Analysis, budget: inout EPUBReadBudget) {
        while readChapter(for: &analysis, budget: &budget) != nil {}
    }

    private func readChapter(for analysis: inout Analysis, budget: inout EPUBReadBudget)
        -> (path: String, xhtml: String, body: String, textLength: Int)? {
        let processingCap = 96 << 20
        while analysis.nextChapter < spinePaths.count {
            let remaining = processingCap - analysis.processedBytes
            guard remaining > 0, !budget.exhausted else { return nil }

            let path = spinePaths[analysis.nextChapter]
            analysis.nextChapter += 1
            guard let data = archive.read(path, limit: min(remaining, Self.chapterLimit), budget: &budget),
                  let xhtml = String(data: data, encoding: .utf8)
                      ?? String(data: data, encoding: .isoLatin1) else {
                analysis.truncated = true
                continue
            }
            analysis.processedBytes += data.count
            let body = XHTMLBody.extract(from: xhtml)
            let stats = XHTMLBody.textStats(of: body)
            analysis.chars += stats.chars + stats.words
            analysis.words += stats.words
            return (path, xhtml, body, stats.chars)
        }
        return nil
    }

    private static func displayText(_ text: String, limit: Int) -> String {
        let bytes = text.utf8
        guard bytes.count > limit else { return text }
        var end = bytes.index(bytes.startIndex, offsetBy: limit)
        while bytes[end] & 0xC0 == 0x80 { bytes.formIndex(before: &end) }
        return String(decoding: bytes[..<end], as: UTF8.self) + "…"
    }

    /// Resolve an (optionally percent-encoded) href against a base directory
    /// inside the zip, collapsing "./" and "../" components.
    func resolve(href: String, relativeTo base: String) -> String? {
        let path = String(href.prefix { $0 != "#" })
        let decoded = path.removingPercentEncoding ?? path
        guard !decoded.isEmpty, !decoded.hasPrefix("/"), !decoded.contains("\\"),
              !decoded.utf8.contains(0), !decoded.prefix(while: { $0 != "/" }).contains(":") else {
            return nil
        }
        var components = base.split(separator: "/").map(String.init)
        for part in decoded.split(separator: "/") {
            switch part {
            case ".": continue
            case "..":
                guard !components.isEmpty else { return nil }
                components.removeLast()
            default: components.append(String(part))
            }
        }
        return components.isEmpty ? nil : components.joined(separator: "/")
    }

    func mediaType(forPath path: String) -> String {
        if let item = manifestByPath[path] { return item.mediaType }
        switch (path as NSString).pathExtension.lowercased() {
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "gif": return "image/gif"
        case "svg": return "image/svg+xml"
        case "webp": return "image/webp"
        default: return "application/octet-stream"
        }
    }
}

// MARK: - container.xml

private enum ContainerXMLParser {
    final class Delegate: NSObject, XMLParserDelegate {
        var path: String?
        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String]) {
            if path == nil, name == "rootfile" || name.hasSuffix(":rootfile") {
                if attributes["media-type"] == nil || attributes["media-type"] == "application/oebps-package+xml" {
                    path = attributes["full-path"]
                }
            }
        }
    }

    static func rootfilePath(in data: Data) -> String? {
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false  // no XXE, no network
        let delegate = Delegate()
        parser.delegate = delegate
        parser.parse()
        return delegate.path
    }
}

// MARK: - OPF package document

final class OPFParser: NSObject, XMLParserDelegate {
    struct RawItem { let id: String; let href: String; let mediaType: String }

    var title: String?
    var creators: [String] = []
    var language: String?
    var manifestItems: [RawItem] = []
    var spineIDRefs: [String] = []
    var coverMetaContent: String?        // EPUB2 <meta name="cover" content="id"/>
    var coverImagePropertyID: String?    // EPUB3 manifest item with properties="cover-image"
    var navItemID: String?               // EPUB3 manifest item with properties="nav"

    private var text = ""
    private var capturing = false
    private var currentElement = ""

    func parse(_ data: Data) {
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false  // no XXE, no network
        parser.delegate = self
        parser.parse()
    }

    private func localName(_ name: String) -> String {
        if let colon = name.lastIndex(of: ":") { return String(name[name.index(after: colon)...]) }
        return name
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes attrs: [String: String]) {
        let element = localName(name).lowercased()
        currentElement = element
        switch element {
        case "title" where title == nil, "creator":
            capturing = true
            text = ""
        case "language" where language == nil:
            capturing = true
            text = ""
        case "item":
            if let id = attrs["id"], let href = attrs["href"] {
                manifestItems.append(RawItem(id: id, href: href,
                                             mediaType: attrs["media-type"] ?? ""))
                let properties = attrs["properties"]?.split(separator: " ") ?? []
                if properties.contains("cover-image") { coverImagePropertyID = id }
                if properties.contains("nav") { navItemID = id }
            }
        case "itemref":
            if let idref = attrs["idref"], attrs["linear"]?.lowercased() != "no" {
                spineIDRefs.append(idref)
            }
        case "meta":
            if attrs["name"] == "cover", let content = attrs["content"] {
                coverMetaContent = content
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if capturing { text += string }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?,
                qualifiedName: String?) {
        guard capturing else { return }
        let element = localName(name).lowercased()
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch element {
        case "title": if title == nil, !value.isEmpty { title = value }
        case "creator": if !value.isEmpty { creators.append(value) }
        case "language": if language == nil, !value.isEmpty { language = value }
        default: break
        }
        capturing = false
    }
}

// MARK: - Navigation documents (chapter titles)

/// EPUB3 navigation document: anchors inside the first <nav> whose
/// epub:type includes "toc" (or the first <nav> at all as fallback).
enum NavDocParser {
    final class Delegate: NSObject, XMLParserDelegate {
        var entries: [(String, String)] = []
        private var navDepth = 0
        private var inTocNav = false
        private var sawExplicitToc = false
        private var currentHref: String?
        private var currentText = ""

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes attrs: [String: String]) {
            let element = localName(name)
            if element == "nav" {
                navDepth += 1
                let type = attrs["epub:type"] ?? attrs["type"] ?? ""
                if type.contains("toc") {
                    inTocNav = true
                    sawExplicitToc = true
                    entries.removeAll()
                } else if !sawExplicitToc {
                    inTocNav = true  // fallback: first nav counts until a real toc appears
                }
            } else if element == "a", inTocNav, currentHref == nil {
                currentHref = attrs["href"]
                currentText = ""
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if currentHref != nil { currentText += string }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?,
                    qualifiedName: String?) {
            let element = localName(name)
            if element == "a", let href = currentHref {
                let title = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !title.isEmpty { entries.append((href, title)) }
                currentHref = nil
            } else if element == "nav" {
                navDepth -= 1
                if navDepth == 0 { inTocNav = false }
            }
        }

        private func localName(_ name: String) -> String {
            if let colon = name.lastIndex(of: ":") { return String(name[name.index(after: colon)...]).lowercased() }
            return name.lowercased()
        }
    }

    static func entries(in data: Data) -> [(href: String, title: String)] {
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false  // no XXE, no network
        let delegate = Delegate()
        parser.delegate = delegate
        parser.parse()
        return delegate.entries.map { (href: $0.0, title: $0.1) }
    }
}

/// EPUB2 NCX: <navPoint><navLabel><text>…</text></navLabel><content src="…"/>
enum NCXParser {
    final class Delegate: NSObject, XMLParserDelegate {
        var entries: [(String, String)] = []
        private var inNavLabelText = false
        private var pendingLabel = ""
        private var labelStack: [String] = []

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes attrs: [String: String]) {
            switch localName(name) {
            case "navpoint":
                labelStack.append("")
            case "text":
                inNavLabelText = true
                pendingLabel = ""
            case "content":
                if let src = attrs["src"], let label = labelStack.last, !label.isEmpty {
                    entries.append((src, label))
                }
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if inNavLabelText { pendingLabel += string }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?,
                    qualifiedName: String?) {
            switch localName(name) {
            case "text":
                inNavLabelText = false
                if !labelStack.isEmpty, labelStack[labelStack.count - 1].isEmpty {
                    labelStack[labelStack.count - 1] =
                        pendingLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            case "navpoint":
                if !labelStack.isEmpty { labelStack.removeLast() }
            default:
                break
            }
        }

        private func localName(_ name: String) -> String {
            if let colon = name.lastIndex(of: ":") { return String(name[name.index(after: colon)...]).lowercased() }
            return name.lowercased()
        }
    }

    static func entries(in data: Data) -> [(href: String, title: String)] {
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false  // no XXE, no network
        let delegate = Delegate()
        parser.delegate = delegate
        parser.parse()
        return delegate.entries.map { (href: $0.0, title: $0.1) }
    }
}

// MARK: - XHTML utilities

enum XHTMLBody {
    /// Inner HTML of the <body> element (or the whole string if none),
    /// with script and style blocks removed. Preview rendering separately
    /// sanitizes the retained markup.
    static func extract(from xhtml: String) -> String {
        var content = xhtml
        if let open = range(of: "<body", in: content, from: content.startIndex),
           let openEnd = content.range(of: ">", range: open.upperBound ..< content.endIndex),
           let close = range(of: "</body", in: content, from: openEnd.upperBound) {
            content = String(content[openEnd.upperBound ..< close.lowerBound])
        }
        content = stripBlocks(named: "script", from: content)
        content = stripBlocks(named: "style", from: content)
        return content
    }

    static func documentTitle(in xhtml: String) -> String? {
        guard let open = range(of: "<title", in: xhtml, from: xhtml.startIndex),
              let openEnd = xhtml.range(of: ">", range: open.upperBound ..< xhtml.endIndex),
              let close = range(of: "</title", in: xhtml, from: openEnd.upperBound) else { return nil }
        let value = decodeEntities(String(xhtml[openEnd.upperBound ..< close.lowerBound]))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    static func firstHeading(in body: String) -> String? {
        for tag in ["h1", "h2", "h3"] {
            guard let open = range(of: "<\(tag)", in: body, from: body.startIndex),
                  let openEnd = body.range(of: ">", range: open.upperBound ..< body.endIndex),
                  let close = range(of: "</\(tag)", in: body, from: openEnd.upperBound) else { continue }
            let raw = String(body[openEnd.upperBound ..< close.lowerBound])
            let value = decodeEntities(stripTags(raw)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { return value }
        }
        return nil
    }

    /// Fast text statistics over raw HTML: counts Unicode scalars outside
    /// tags (excluding whitespace) and whitespace-separated words, working
    /// directly on UTF-8 bytes.
    static func textStats(of html: String) -> (chars: Int, words: Int) {
        var chars = 0
        var words = 0
        var inTag = false
        var inWord = false
        for byte in html.utf8 {
            switch byte {
            case UInt8(ascii: "<"):
                inTag = true
                if inWord { words += 1; inWord = false }
            case UInt8(ascii: ">"):
                inTag = false
            case 0x20, 0x09, 0x0A, 0x0D:
                if !inTag, inWord { words += 1; inWord = false }
            default:
                if !inTag {
                    // Skip UTF-8 continuation bytes so multi-byte characters
                    // count once.
                    if byte & 0xC0 != 0x80 { chars += 1 }
                    inWord = true
                }
            }
        }
        if inWord { words += 1 }
        return (chars, words)
    }

    static func stripTags(_ html: String) -> String {
        var out = ""
        out.reserveCapacity(html.count)
        var inTag = false
        for ch in html {
            if ch == "<" { inTag = true }
            else if ch == ">" { inTag = false; out.append(" ") }
            else if !inTag { out.append(ch) }
        }
        return out
    }

    static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        return s.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: "\u{00A0}")
    }

    private static func range(of needle: String, in haystack: String,
                              from start: String.Index) -> Range<String.Index>? {
        haystack.range(of: needle, options: .caseInsensitive, range: start ..< haystack.endIndex)
    }

    /// Scan immutable UTF-8 bytes and copy each retained span once. Repeated
    /// searches from the beginning and in-place deletions turn many small
    /// blocks into quadratic work.
    private static func stripBlocks(named tag: String, from html: String) -> String {
        let bytes = html.utf8
        let opening = Array("<\(tag)".utf8)
        let closing = Array("</\(tag)>".utf8)
        var output: [UInt8] = []
        var cursor = bytes.startIndex
        var keptFrom = cursor

        // The markers are ASCII. Fold only ASCII uppercase so other UTF-8
        // bytes are copied verbatim and cannot become markup.
        func match(_ marker: [UInt8], at index: String.Index) -> String.Index? {
            var next = index
            for expected in marker {
                guard next != bytes.endIndex else { return nil }
                let actual = bytes[next]
                let folded = (0x41 ... 0x5A).contains(actual) ? actual + 0x20 : actual
                guard folded == expected else { return nil }
                bytes.formIndex(after: &next)
            }
            return next
        }

        while cursor != bytes.endIndex {
            guard bytes[cursor] == 0x3C, let afterOpening = match(opening, at: cursor) else {
                bytes.formIndex(after: &cursor)
                continue
            }
            output.append(contentsOf: bytes[keptFrom ..< cursor])
            cursor = afterOpening
            // Preserve the behavior of discarding the remainder after an
            // unterminated block; do not treat its contents as visible text.
            while cursor != bytes.endIndex {
                if bytes[cursor] == 0x3C, let afterClosing = match(closing, at: cursor) {
                    cursor = afterClosing
                    break
                }
                bytes.formIndex(after: &cursor)
            }
            keptFrom = cursor
        }
        guard keptFrom != bytes.startIndex else { return html }
        output.append(contentsOf: bytes[keptFrom ..< bytes.endIndex])
        return String(decoding: output, as: UTF8.self)
    }
}

// MARK: - Preview source budget

/// Bounds the parser's input without passing libxml a partial Character,
/// markup token, or character reference. The sanitizer closes open elements
/// when it serializes the retained nodes.
enum PreviewSourcePrefix {
    static func truncate(_ html: String, to byteLimit: Int) -> String {
        guard byteLimit > 0 else { return "" }
        guard byteLimit < Int.max else { return html }

        // Include one byte of lookahead to recognize a split UTF-8 scalar.
        let bytes = Array(html.utf8.prefix(byteLimit + 1))
        guard bytes.count > byteLimit else { return html }
        var stop = byteLimit
        while stop > 0 && bytes[stop] & 0xC0 == 0x80 { stop -= 1 }
        let sourceEnd = html.utf8.index(html.utf8.startIndex, offsetBy: stop)
        if sourceEnd.samePosition(in: html) == nil {
            // A scalar boundary can still split an accent or joined emoji.
            // In that case the prefix's last Character is incomplete.
            let prefix = String(decoding: bytes[..<stop], as: UTF8.self)
            stop = prefix.dropLast().utf8.count
        }

        var cursor = 0
        while cursor < stop {
            let beginning = cursor
            switch bytes[cursor] {
            case UInt8(ascii: "<"):
                guard let end = markupEnd(in: bytes, at: cursor, before: stop) else {
                    return String(decoding: bytes[..<beginning], as: UTF8.self)
                }
                cursor = end
            case UInt8(ascii: "&"):
                cursor += 1
                while cursor < stop && isReferenceByte(bytes[cursor]) { cursor += 1 }
                if cursor == stop {
                    // The spelling of a reference may change when it is cut
                    // short. Don't let a partial reference reach the parser.
                    return String(decoding: bytes[..<beginning], as: UTF8.self)
                }
                if bytes[cursor] == UInt8(ascii: ";") { cursor += 1 }
            default:
                cursor += 1
            }
        }
        return String(decoding: bytes[..<stop], as: UTF8.self)
    }

    private static let specials = [
        ("<!--".utf8, "-->".utf8),
        ("<![CDATA[".utf8, "]]>".utf8),
        ("<?".utf8, "?>".utf8),
    ]

    private static func markupEnd(in bytes: [UInt8], at start: Int, before stop: Int) -> Int? {
        let markup = bytes[start..<stop]
        for (opening, closing) in specials where markup.starts(with: opening) {
            var end = start + opening.count
            while end + closing.count <= stop {
                if bytes[end..<stop].starts(with: closing) { return end + closing.count }
                end += 1
            }
            return nil
        }

        // An angle bracket inside a quoted attribute is not a tag boundary.
        // A declaration can also contain a bracketed internal subset.
        let declaration = markup.starts(with: "<!".utf8)
        var quote: UInt8?
        var brackets = 0
        for index in (start + 1)..<stop {
            let byte = bytes[index]
            if let activeQuote = quote {
                if byte == activeQuote { quote = nil }
            } else {
                switch byte {
                case UInt8(ascii: "'"), UInt8(ascii: "\""): quote = byte
                case UInt8(ascii: "[") where declaration: brackets += 1
                case UInt8(ascii: "]") where brackets > 0: brackets -= 1
                case UInt8(ascii: ">") where brackets == 0: return index + 1
                default: break
                }
            }
        }
        return nil
    }

    private static func isReferenceByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "#"), UInt8(ascii: "0")...UInt8(ascii: "9"),
             UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"):
            return true
        default:
            return false
        }
    }
}
