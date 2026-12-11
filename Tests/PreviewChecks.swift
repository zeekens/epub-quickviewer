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

        let zipBook = try EPUBBook(url: zipURL)
        let zipHTML = PreviewBuilder.render(zipBook).html
        precondition(zipHTML.contains("<h1>A Beginning</h1>"))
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

        let directory = DirectoryContainer(root: directoryURL)!
        precondition(directory.read("mimetype", limit: mime.count) == mime)
        precondition(directory.read("mimetype", limit: mime.count - 1) == nil)
        precondition(!directory.contains("linked-mimetype"))
        precondition(!directory.contains("linked-content/chapter1.xhtml"))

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

        let bounded = book.analyze(textBudget: 128)
        precondition(bounded.truncated)
        precondition(bounded.chapters.reduce(0) { $0 + $1.bodyHTML.utf8.count } <= 128)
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

}
