import Foundation

@main
struct PreviewChecks {
    static func main() throws {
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
}
