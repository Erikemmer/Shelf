import Foundation
import Testing

@testable import ShelfCore

/// A `metadata.opf` can say more than Shelf understands: who translated the
/// book, what it was taken from, a second ISBN. An edit in Shelf changes the
/// field that was edited, and everything else is still there afterwards.
@Suite("What Shelf does not know in a metadata.opf stays")
struct ForeignMetadataTests {

    private static let id = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

    private static let foreign = """
        <?xml version='1.0' encoding='utf-8'?>
        <package xmlns="http://www.idpf.org/2007/opf" unique-identifier="uuid_id" version="2.0">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf" \
        xmlns:dcterms="http://purl.org/dc/terms/">
            <dc:title>Emma</dc:title>
            <dc:title id="sub">A Novel &amp; More</dc:title>
            <dc:creator opf:role="aut" opf:file-as="Austen, Jane">Jane Austen</dc:creator>
            <dc:creator opf:role="ill">Hugh Thomson</dc:creator>
            <dc:contributor opf:role="trl" opf:file-as="Doe, Jo">Jo Doe</dc:contributor>
            <dc:publisher>Murray</dc:publisher>
            <dc:publisher>Roberts</dc:publisher>
            <dc:language>en</dc:language>
            <dc:rights>Public domain</dc:rights>
            <dc:source>Scan of 1816</dc:source>
            <dcterms:audience>Adults</dcterms:audience>
            <dc:identifier id="uuid_id" opf:scheme="uuid">\(id.uuidString)</dc:identifier>
            <dc:identifier opf:scheme="ISBN">9780141439587</dc:identifier>
            <dc:identifier opf:scheme="ISBN">9780199535521</dc:identifier>
            <meta property="role" refines="#sub">subtitle</meta>
            <meta property="role" refines="#gone">aut</meta>
          </metadata>
          <guide/>
        </package>
        """

    private struct Fixture {
        let folder: TemporaryFolder
        let library: Library
        let index: LibraryIndex
        let entry: LibraryEntry
        var opf: URL { library.root.appendingPathComponent("Austen/Emma (1)/metadata.opf") }
        func text() throws -> String { try String(contentsOf: opf, encoding: .utf8) }
        func parsed() throws -> OPFDocument.Parsed {
            try OPFDocument.read(try Data(contentsOf: opf), fallbackTitle: "")
        }
    }

    private static func fixture(_ opf: String = foreign) async throws -> Fixture {
        let folder = try TemporaryFolder()
        let library = Library(root: try folder.folder("library"))
        _ = try folder.write("library/Austen/Emma (1)/metadata.opf", data: Data(opf.utf8))
        let book = try OPFDocument.read(Data(opf.utf8), fallbackTitle: "").book
        let entry = LibraryEntry(book: book, number: 1, folder: "Austen/Emma (1)", formats: [])
        let index = try LibraryIndex(inMemory: "foreign-\(UUID().uuidString)")
        try await index.save(entry)
        return Fixture(folder: folder, library: library, index: index, entry: entry)
    }

    private static func edit(_ fixture: Fixture, _ change: (inout Book) -> Void) async throws -> LibraryEntry {
        try await MetadataEditor(library: fixture.library).apply(
            .make(from: fixture.entry.book, change), to: fixture.entry, in: fixture.index)
    }

    private static let kept = [
        #"<dc:title id="sub">A Novel &amp; More</dc:title>"#,
        #"<dc:creator opf:role="ill">Hugh Thomson</dc:creator>"#,
        #"<dc:contributor opf:file-as="Doe, Jo" opf:role="trl">Jo Doe</dc:contributor>"#,
        "<dc:publisher>Roberts</dc:publisher>",
        "<dc:rights>Public domain</dc:rights>",
        "<dc:source>Scan of 1816</dc:source>",
        #"<dcterms:audience xmlns:dcterms="http://purl.org/dc/terms/">Adults</dcterms:audience>"#,
        #"<dc:identifier opf:scheme="ISBN">9780141439587</dc:identifier>"#,
        ##"<meta property="role" refines="#sub">subtitle</meta>"##,
    ]

    @Test("an edit keeps every statement Shelf has no field for")
    func anEditKeepsThem() async throws {
        let fixture = try await Self.fixture()
        let before = fixture.entry.book
        _ = try await Self.edit(fixture) { $0.rating = 8 }
        let text = try fixture.text()
        for line in Self.kept { #expect(text.contains(line)) }
        // It described an element that is written anew, without that id.
        #expect(!text.contains("#gone"))

        var after = try fixture.parsed().book
        #expect(after.rating == 8)
        after.rating = before.rating
        after.modifiedAt = before.modifiedAt
        after.addedAt = before.addedAt
        // What is kept changes nothing about what Shelf reads.
        #expect(after.identifiers == before.identifiers)
        #expect(after == before)
    }

    @Test("written again, the file is byte for byte the same")
    func theFileIsStable() async throws {
        let fixture = try await Self.fixture()
        _ = try await Self.edit(fixture) { $0.rating = 8 }
        let once = try fixture.text()
        let parsed = try fixture.parsed()
        #expect(OPFDocument.render(parsed) == once)
    }

    @Test("a field that is cleared stays cleared, although the file named a second value")
    func clearedStaysCleared() async throws {
        let fixture = try await Self.fixture()
        let updated = try await Self.edit(fixture) {
            $0.publisher = nil
            $0.identifiers = [:]
        }
        let read = try fixture.parsed().book
        #expect(read.publisher == nil)
        #expect(read.identifiers.isEmpty)
        #expect(read.publisher == updated.book.publisher)
        #expect(try fixture.text().contains("Jo Doe"))
    }

    @Test("a file Shelf wrote itself has nothing extra in it")
    func anOwnFileIsUnchanged() throws {
        let book = Book(
            title: "Emma", authors: ["Jane Austen"], publisher: "Murray", language: "en", tags: ["Novel"],
            identifiers: ["isbn": "9780141439587"])
        let parsed = try OPFDocument.read(Data(OPFDocument.render(book).utf8), fallbackTitle: "")
        #expect(parsed.unmappedElements.isEmpty)
    }

    @Test("adding a format keeps them too, and Calibre's own columns")
    func addingAFormatKeepsThem() async throws {
        let calibre = #"<meta name="calibre:user_metadata:#pages" content="{}"/>"#
        let fixture = try await Self.fixture(
            Self.foreign.replacingOccurrences(of: "  </metadata>", with: "    \(calibre)\n  </metadata>"))
        let source = try fixture.folder.write("in/Emma.pdf", data: Data("%PDF-1.4 x".utf8))
        let candidate = ImportCandidate(
            source: source, byteSize: 10, format: .pdf,
            sha256: try FileDigest.sha256(of: source, makeHasher: PortableSHA256Hasher.factory),
            book: fixture.entry.book)
        let plan = ImportPlanner.plan(
            candidates: [candidate],
            knowledge: ImportKnowledge(
                digests: [:], titleKeys: [DuplicateKey.titleAuthor(for: fixture.entry.book): [fixture.entry.id]],
                formatsByBook: [:], foldersByBook: [fixture.entry.id: fixture.entry.folder]),
            startingNumber: 2)
        #expect(plan.addedFormatCount == 1)
        let entry = fixture.entry
        _ = try await ImportRunner(makeHasher: PortableSHA256Hasher.factory).run(
            .init(library: fixture.library, plan: plan, sourceDescription: "test"), existingEntry: { _ in entry })
        let text = try fixture.text()
        #expect(text.contains(calibre))
        for line in Self.kept { #expect(text.contains(line)) }
    }
}
