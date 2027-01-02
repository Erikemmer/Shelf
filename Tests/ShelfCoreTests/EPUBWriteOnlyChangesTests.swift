import Foundation
import Testing

@testable import ShelfCore

/// The sheet names what will change, and that is all that does.
@Suite("Writing into an EPUB leaves the fields it does not name")
struct EPUBWriteOnlyChangesTests {
    private static let metadata = """
        <dc:creator opf:file-as="Austen, Jane">Jane Austen</dc:creator>
            <dc:creator opf:file-as="Own, Way">Second Author</dc:creator>
            <dc:publisher>House  &#38; Sons</dc:publisher><dc:language>en</dc:language><dc:date>1813</dc:date>
        """

    /// The package file before and after writing `change` into the book.
    private static func write(_ change: (inout Book) -> Void) async throws -> (before: String, after: String) {
        let temporary = try TemporaryFolder()
        let library = Library(root: try temporary.folder("library"))
        let archive = try EPUBCoverPatchTests.archive(extraMetadata: metadata)
        let file = try temporary.write(
            "library/A/B (1)/book.epub",
            data: try EPUBArchiveWriter.archive(try EPUBArchiveWriter.entries(rewriting: archive)))
        var book = EPUBMetadata.read(archive, fallbackTitle: "").book
        change(&book)
        let format = BookFormat(
            bookID: book.id, format: .epub, fileName: "book.epub", byteSize: 1, sha256: "", modifiedAt: Date())
        let entry = LibraryEntry(book: book, number: 1, folder: "A/B (1)", formats: [format])
        let index = try LibraryIndex(inMemory: "only-changes-\(UUID().uuidString)")
        try await index.save(entry)

        let plan = EPUBWrite.plan(for: [entry], library: library)
        let report = await EPUBWrite.run(
            plan.books, entries: [entry.id: entry], library: library, index: index, disposal: .none)
        #expect(report.succeeded == 1, "\(report.failures)")
        return (
            try archive.text(at: "OEBPS/content.opf"), try ZipReader(url: file).text(at: "OEBPS/content.opf")
        )
    }

    @Test("a new title changes the title, and the rest is the same byte for byte")
    func onlyTheTitle() async throws {
        let (before, after) = try await Self.write { $0.title = "New" }
        #expect(after == before.replacingOccurrences(of: ">A Book<", with: ">New<"))
    }

    @Test("a new author brings the sort form along, and the other author keeps theirs")
    func authorAndSortForm() async throws {
        let (before, after) = try await Self.write { $0.authors[0] = "Anne Brontë" }
        let expected = before.replacingOccurrences(
            of: "opf:file-as=\"Austen, Jane\">Jane Austen<", with: "opf:file-as=\"Brontë, Anne\">Anne Brontë<")
        #expect(after == expected)
    }
}
