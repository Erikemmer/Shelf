import Foundation
import Testing

@testable import ShelfCore

/// A field that is empty in Shelf takes nothing out of a book (ADR 0021).
@Suite("An empty field leaves the book's own value")
struct EPUBWriteKeptFieldsTests {
    private static let metadata = """
        <dc:creator>Author</dc:creator><dc:publisher>Old House</dc:publisher>
        <dc:language>en</dc:language><dc:date>1813</dc:date><dc:description>About it.</dc:description>
        """

    private static func plan(_ book: Book, in temporary: TemporaryFolder) throws -> EPUBWrite.BookPlan {
        let library = Library(root: try temporary.folder("library"))
        let archive = try EPUBCoverPatchTests.archive(extraMetadata: metadata)
        _ = try temporary.write(
            "library/A/B (1)/book.epub",
            data: try EPUBArchiveWriter.archive(try EPUBArchiveWriter.entries(rewriting: archive)))
        let format = BookFormat(
            bookID: book.id, format: .epub, fileName: "book.epub", byteSize: 1, sha256: "", modifiedAt: Date())
        let entry = LibraryEntry(book: book, number: 1, folder: "A/B (1)", formats: [format])
        return try EPUBWrite.plan(for: entry, library: library).get()
    }

    @Test("fields emptied in Shelf are no change, so there is nothing to write", arguments: [nil, ""])
    func emptiedFieldsStay(_ empty: String?) throws {
        let book = Book(title: "A Book", authors: ["Author"], publisher: empty, language: empty, description: empty)
        let plan = try Self.plan(book, in: try TemporaryFolder())
        #expect(!plan.hasChange)
        let kept = plan.changes.filter(\.isKept).map(\.field)
        #expect(kept == [.publisher, .published, .language, .description])
    }

    @Test("beside a real change they keep the file's value", arguments: [nil, ""])
    func emptiedFieldsStayBesideAChange(_ empty: String?) throws {
        let archive = try EPUBCoverPatchTests.archive(extraMetadata: Self.metadata)
        let fields = EPUBOPFPatch.Fields(title: "New", language: empty, publisher: empty, description: empty)
        let patched = try EPUBOPFPatch.entries(patching: fields, in: archive)
        let after = EPUBMetadata.read(
            try ZipReader(data: try EPUBArchiveWriter.archive(patched.entries)), fallbackTitle: "")
        #expect(after.book.title == "New")
        #expect(after.book.publisher == "Old House")
        #expect(after.book.language == "en")
        #expect(after.book.description == "About it.")
    }
}
