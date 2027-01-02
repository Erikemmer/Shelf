import Foundation
import Testing

@testable import ShelfCore

/// A plan for a whole library must fit into memory: it says what will be done,
/// and does not carry the finished books around.
@Suite("A plan to write into EPUBs holds no book")
struct EPUBWriteMemoryTests {
    private static func fixture(_ temporary: TemporaryFolder) throws -> (Library, LibraryEntry, URL) {
        let library = Library(root: try temporary.folder("library"))
        let file = try temporary.write(
            "library/Author/Book (1)/book.epub",
            data: EPUBWriteTests.bookWithCover(title: "Old", author: "Author", coverBytes: EPUBWriteTests.jpegA))
        let id = UUID()
        let format = BookFormat(
            bookID: id, format: .epub, fileName: "book.epub", byteSize: 1, sha256: "old", modifiedAt: Date())
        let entry = LibraryEntry(
            book: Book(id: id, title: "New", authors: ["Author"]), number: 1, folder: "Author/Book (1)",
            formats: [format])
        return (library, entry, file)
    }

    /// Every `Data` anywhere inside `value`.
    private static func data(in value: Any) -> [Data] {
        if let data = value as? Data { return [data] }
        return Mirror(reflecting: value).children.flatMap { Self.data(in: $0.value) }
    }

    @Test("only covers are held, however large the book is")
    func planHoldsNoBook() throws {
        let temporary = try TemporaryFolder()
        let (library, entry, file) = try Self.fixture(temporary)
        _ = try temporary.write("library/Author/Book (1)/cover.jpg", data: EPUBWriteTests.jpegB)

        let plan = EPUBWrite.plan(for: [entry], library: library)
        let book = try #require(plan.books.first)
        #expect(book.hasChange && book.cover.changed)
        #expect(Set(Self.data(in: plan)) == [EPUBWriteTests.jpegA, EPUBWriteTests.jpegB])
        #expect(try Data(contentsOf: file).count > 0)
    }

    @Test("what was shown is what is written, although the cover beside the book has changed since")
    func planIsWhatIsWritten() async throws {
        let temporary = try TemporaryFolder()
        let (library, entry, file) = try Self.fixture(temporary)
        let cover = try temporary.write("library/Author/Book (1)/cover.jpg", data: EPUBWriteTests.jpegB)
        let plan = EPUBWrite.plan(for: [entry], library: library)
        try EPUBWriteTests.jpegA.write(to: cover)

        let index = try LibraryIndex(inMemory: "write-memory-\(UUID().uuidString)")
        try await index.save(entry)
        let report = await EPUBWrite.run(
            plan.books, entries: [entry.id: entry], library: library, index: index, disposal: .none)
        #expect(report.succeeded == 1)
        let read = EPUBMetadata.read(try ZipReader(url: file), fallbackTitle: "")
        #expect(read.book.title == "New")
        #expect(read.cover == EPUBWriteTests.jpegB)
    }
}
