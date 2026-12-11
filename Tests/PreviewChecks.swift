import Foundation

@main
struct PreviewChecks {
    static func main() throws {
        checkChapterPreprocessing()
        let zipURL = URL(fileURLWithPath: CommandLine.arguments[1])
        let directoryURL = URL(fileURLWithPath: CommandLine.arguments[2])
        let archive = ZipArchive(url: zipURL)!
        let mime = Data("application/epub+zip".utf8)
        precondition(archive.read("mimetype", limit: mime.count) == mime)
        precondition(archive.read("mimetype", limit: mime.count - 1) == nil)
        var storedBudget = EPUBReadBudget(reads: 2, bytes: 30 + mime.count)
        precondition(archive.read("mimetype", limit: mime.count, budget: &storedBudget) == mime)
        precondition(archive.read("mimetype", limit: mime.count, budget: &storedBudget) == nil)
        precondition(storedBudget.exhausted)

        let chapterPath = "OEBPS/chapter1.xhtml"
        let entry = archive.entries[chapterPath]!
        precondition(entry.method == 8)
        var deflateBudget = EPUBReadBudget(bytes: 30 + entry.compressedSize + entry.uncompressedSize - 1)
        precondition(archive.read(chapterPath, limit: entry.uncompressedSize, budget: &deflateBudget) == nil)
        precondition(deflateBudget.exhausted)

        let zipBook = try EPUBBook(url: zipURL)
        var oneRead = EPUBReadBudget(reads: 1)
        let oneChapter = zipBook.preparePreview(textBudget: 4_000_000, budget: &oneRead)
        precondition(oneChapter.chapters.count == 1 && oneChapter.truncated)
        let full = PreviewBuilder.render(zipBook)
        let zipHTML = full.html
        precondition(zipHTML.contains("<h1>A Beginning</h1>"))
        precondition(zipHTML.contains("3 chapters &nbsp;"))
        precondition(!zipHTML.contains("Preview truncated"))
        precondition(zipHTML.contains("src=\"data:image/png;base64,"))

        // The merged preview has two chapters with the same authored IDs.
        // Generated targets are unique, and both local and relative links
        // point to the chapter that actually owns the corresponding note.
        precondition(zipHTML.contains(#"id="ch0-a-bm90ZQ">First note"#))
        precondition(zipHTML.contains(#"id="ch1-a-bm90ZQ">Second note"#))
        precondition(zipHTML.contains(#"<p>Duplicate note</p>"#))
        precondition(zipHTML.contains(##"href="#ch1-a-bm90ZQ">Second chapter note"##))
        precondition(zipHTML.contains(##"href="#ch0-a-bm90ZQ">Previous chapter note"##))
        precondition(zipHTML.contains(##"href="#ch1-a-Y2Fmw6k">Next chapter note"##))
        precondition(zipHTML.contains(#"id="ch1-a-Y2Fmw6k">Encoded note"#))
        precondition(zipHTML.contains(##"href="#ch0-a-Y2gx">Book-authored target"##))
        precondition(zipHTML.contains(#"id="ch0-a-Y2gx">Book-authored ID"#))
        precondition(zipHTML.contains(##"href="#ch1">Two"##))
        precondition(zipHTML.contains(#"<a>Unrendered target</a>"#))

        // The same anchor is reachable in the full preview. Leaving the
        // beginning of the chapter visible but cutting off its end must
        // make both forward and same-section links jump to the section.
        precondition(zipHTML.contains(##"href="#ch1-a-bGF0ZS1ub3Rl">Late note in next chapter"##))
        precondition(zipHTML.contains(##"href="#ch1-a-bGF0ZS1ub3Rl">Late note in this chapter"##))
        let firstChapterBytes = oneChapter.chapters[0].bodyHTML.utf8.count

        // Three reads are enough for the visible chapter, cover and figure,
        // but the optional statistics pass must wait for those reads.
        let prioritized = PreviewBuilder.render(zipBook, textBudget: firstChapterBytes,
                                                archiveBudget: EPUBReadBudget(reads: 3))
        precondition(prioritized.html.contains("<img class=\"cover\""))
        precondition(prioritized.html.contains("alt=\"figure\">"))
        precondition(!prioritized.html.contains("<h1>The Middle Part</h1>"))
        precondition(prioritized.words < full.words && prioritized.html.contains("Preview truncated"))

        // If the budget permits, the statistics still describe the whole book.
        let limitedText = PreviewBuilder.render(zipBook, textBudget: firstChapterBytes,
                                               archiveBudget: EPUBReadBudget(reads: 5))
        precondition(limitedText.words == full.words && limitedText.pages == full.pages)
        precondition(limitedText.html.contains("1 chapter &nbsp;"))

        let partialHTML = PreviewBuilder.render(zipBook, textBudget: firstChapterBytes + 540).html
        precondition(partialHTML.contains(#"id="ch1">"#))
        precondition(!partialHTML.contains("Note at the end of chapter two"))
        precondition(partialHTML.contains(##"href="#ch1">Late note in next chapter"##))
        precondition(partialHTML.contains(##"href="#ch1">Late note in this chapter"##))
        precondition(partialHTML.contains(##"href="#ch1-a-Y2Fmw6k">Next chapter note"##))

        let directory = DirectoryContainer(root: directoryURL)!
        precondition(directory.read("mimetype", limit: mime.count) == mime)
        precondition(directory.read("mimetype", limit: mime.count - 1) == nil)
        precondition(!directory.contains("linked-mimetype"))
        precondition(!directory.contains("linked-content/chapter1.xhtml"))
        var oneLookup = EPUBReadBudget(reads: 1)
        precondition(directory.read("missing-note.xhtml", limit: 32, budget: &oneLookup) == nil)
        precondition(directory.read("mimetype", limit: mime.count, budget: &oneLookup) == nil)
        precondition(oneLookup.exhausted)

        let book = try EPUBBook(url: directoryURL)
        precondition(book.resolve(href: "images/figure.png#illustration", relativeTo: "OEBPS/") == "OEBPS/images/figure.png")
        precondition(book.resolve(href: "", relativeTo: "OEBPS/") == nil)
        precondition(book.resolve(href: "#illustration", relativeTo: "OEBPS/") == nil)

        let html = PreviewBuilder.render(book).html
        precondition(html.contains("Content-Security-Policy"))
        precondition(html.contains("The Testing of Books"))
        precondition(html.contains("<h1>A Beginning</h1>"))
        precondition(html.contains("src=\"data:image/png;base64,"))
        precondition(html.contains("href=\"https://example.org\""))
        precondition(!html.contains("<picture"))
        precondition(!html.contains("srcset="))
        precondition(!html.contains("example.invalid"))

        var previewBudget = EPUBReadBudget()
        let bounded = book.preparePreview(textBudget: 128, budget: &previewBudget)
        precondition(bounded.truncated)
        precondition(bounded.chapters.reduce(0) { $0 + $1.bodyHTML.utf8.count } <= 128)

        // The truncated chapter still goes through the normal sanitizer, which
        // closes retained elements and leaves the notice outside the section.
        let boundedHTML = PreviewBuilder.render(book, textBudget: 128).html
        precondition(boundedHTML.contains("</section><p class=\"notice\">Preview truncated"))
        checkPreviewSourceBoundaries()
        checkEscapedTextBoundaries()
        try checkPreviewOutputLimits()
    }

    private static func checkPreviewOutputLimits() throws {
        let atlas = try EPUBBook(url: URL(fileURLWithPath: CommandLine.arguments[3]))
        let original = PreviewBuilder.render(atlas).html
        let limited = PreviewBuilder.render(atlas, htmlBudget: 64_000).html
        precondition(original.contains("Field note 1199"))
        precondition(limited.utf8.count <= 64_000)
        precondition(limited.contains("Field note 0"))
        precondition(!limited.contains("Field note 1199"))
        precondition(limited.contains("</section><p class=\"notice\">Preview truncated"))
        precondition(limited.hasSuffix("</html>"))
        precondition(limited.contains("1 chapter &nbsp;"))
        precondition(!limited.contains("<section class=\"chapter\" id=\"ch1\">"))
        // An omitted deep subtree must not end the chapter or the preview.
        precondition(!original.contains("Deep inset caption"))
        precondition(original.contains("Continue reading beside the illustration"))
        precondition(original.contains("<h1>The Middle Part</h1>"))
        precondition(original.contains("<h1>An End</h1>"))
        // The large raster keeps its text alternative, and small images render.
        precondition(original.contains("<p>Full-size atlas illustration</p>"))
        precondition(!original.contains("alt=\"Full-size atlas illustration\""))
        precondition(original.contains("src=\"data:image/png;base64,"))
    }

    private static func checkEscapedTextBoundaries() {
        let text = "&<>\"e\u{301}👩‍💻"
        let escapedMarkup = "&amp;&lt;&gt;&quot;"
        for bytes in escapedMarkup.utf8.count ... (escapedMarkup.utf8.count + 2) {
            let prefix = PreviewBuilder.escapeTextPrefix(text, to: bytes)
            precondition(prefix.html == escapedMarkup && prefix.truncated)
        }
        let beforeEmoji = escapedMarkup + "e\u{301}"
        for bytes in beforeEmoji.utf8.count ..< (beforeEmoji.utf8.count + "👩‍💻".utf8.count) {
            let prefix = PreviewBuilder.escapeTextPrefix(text, to: bytes)
            precondition(prefix.html == beforeEmoji && prefix.truncated)
        }
        let fullBytes = beforeEmoji.utf8.count + "👩‍💻".utf8.count
        let full = PreviewBuilder.escapeTextPrefix(text, to: fullBytes)
        precondition(full.html == beforeEmoji + "👩‍💻" && !full.truncated)
        let beforeQuote = "&amp;&lt;&gt;"
        let partialQuote = PreviewBuilder.escapeTextPrefix(text, to: beforeQuote.utf8.count + 5)
        precondition(partialQuote.html == beforeQuote && partialQuote.truncated)
    }

    private static func checkChapterPreprocessing() {
        let text = "<p>Café e\u{301} 📖</p>"
        let segment = text + "<ScRiPt type='text/plain'>Notes</sCrIpT><STYLE>p { margin: 0 }</style>"
        precondition(XHTMLBody.extract(from: "<HTML><BODY>" + segment + "</BODY></HTML>") == text)
        precondition(XHTMLBody.extract(from: text + "<style>unfinished") == text)
        precondition(XHTMLBody.extract(from: text) == text)

        // Exercise both passes over many short blocks without a wall-time
        // assertion that would depend on the CI runner.
        let repetitions = 16_384
        let chapter = String(repeating: segment, count: repetitions)
        precondition(XHTMLBody.extract(from: chapter) == String(repeating: text, count: repetitions))
    }

    private static func checkPreviewSourceBoundaries() {
        let sample = "<p>café 🐉 &amp; tea</p>"
        let beforeAccent = "<p>caf".utf8.count
        precondition(PreviewSourcePrefix.truncate(sample, to: beforeAccent + 1) == "<p>caf")
        let beforeDragon = "<p>café ".utf8.count
        for offset in 1...3 {
            precondition(PreviewSourcePrefix.truncate(sample, to: beforeDragon + offset) == "<p>café ")
        }
        let beforeReference = "<p>café 🐉 ".utf8.count
        precondition(PreviewSourcePrefix.truncate(sample, to: beforeReference + 4) == "<p>café 🐉 ")
        precondition(PreviewSourcePrefix.truncate(sample, to: beforeReference + 5) == "<p>café 🐉 &amp;")

        let decomposed = "<p>Ae\u{301} and 👩‍💻</p>"
        precondition(PreviewSourcePrefix.truncate(decomposed, to: "<p>Ae".utf8.count) == "<p>A")
        precondition(PreviewSourcePrefix.truncate(decomposed, to: "<p>Ae\u{301} and 👩".utf8.count) == "<p>Ae\u{301} and ")

        let text = "<p>Hello"
        for token in ["<span title=\"a > b\">", "<!-- a > b -->", "<![CDATA[a > b]]>", "<?example a > b?>"] {
            let html = text + token + "rest</p>"
            let boundary = text.utf8.count + token.utf8.count
            precondition(PreviewSourcePrefix.truncate(html, to: boundary - 1) == text)
            precondition(PreviewSourcePrefix.truncate(html, to: boundary) == text + token)
        }
        precondition(PreviewSourcePrefix.truncate(sample, to: sample.utf8.count - 1) == "<p>café 🐉 &amp; tea")
        precondition(PreviewSourcePrefix.truncate(sample, to: sample.utf8.count) == sample)
        precondition(PreviewSourcePrefix.truncate(sample, to: 0).isEmpty)
    }

}
