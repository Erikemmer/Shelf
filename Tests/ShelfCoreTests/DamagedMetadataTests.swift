import Foundation
import GRDB
import Testing

@testable import ShelfCore

/// What a book file or a `metadata.opf` may contain that nobody meant: numbers
/// no field can hold, characters XML forbids, a sidecar that no longer parses.
/// None of it may end the app, and none of it may cost what the file still says.
@Suite("Nonsense in a metadata file")
struct DamagedMetadataTests {

    // MARK: Numbers

    static let nonsense = ["nan", "inf", "-inf", "1e300", "-1e300", "99999999999999999999"]

    private func opf(rating: String = "8", index: String = "2", generation: String = "0") -> Data {
        Data(
            """
            <package version="2.0"><metadata>
              <dc:title>A Book</dc:title>
              <meta name="calibre:series" content="A Series"/>
              <meta name="calibre:series_index" content="\(index)"/>
              <meta name="calibre:rating" content="\(rating)"/>
              <meta name="shelf:cover_generation" content="\(generation)"/>
            </metadata></package>
            """.utf8)
    }

    @Test("a rating no scale holds is read as one that fits, or as none", arguments: nonsense)
    func nonsenseRating(_ text: String) throws {
        let book = try OPFDocument.read(opf(rating: text), fallbackTitle: "x").book
        #expect((0...10).contains(book.rating))
        #expect((0...5).contains(book.stars))
    }

    @Test("half stars and Calibre's decimals still read as they did")
    func ordinaryRatings() throws {
        #expect(try OPFDocument.read(opf(rating: "7"), fallbackTitle: "x").book.rating == 7)
        #expect(try OPFDocument.read(opf(rating: "8.0"), fallbackTitle: "x").book.rating == 8)
        #expect(try OPFDocument.read(opf(rating: "40"), fallbackTitle: "x").book.rating == 10)
        #expect(try OPFDocument.read(opf(rating: "-3"), fallbackTitle: "x").book.rating == 0)
    }

    @Test("a series number that is not one is dropped, and the series is kept", arguments: nonsense)
    func nonsenseSeriesIndex(_ text: String) throws {
        let parsed = try OPFDocument.read(opf(index: text), fallbackTitle: "x").book
        #expect(parsed.series == SeriesRef(name: "A Series", index: nil))
    }

    @Test("a cover generation that cannot be counted on from is read as none")
    func nonsenseGeneration() throws {
        let book = try OPFDocument.read(opf(generation: "9223372036854775807"), fallbackTitle: "x").book
        #expect(book.coverGeneration == 0)
    }

    @Test(
        "every place that prints a series number survives one that is already in the index",
        arguments: [Double.nan, .infinity, -.infinity, 1e300])
    func printingNonsense(_ number: Double) {
        let book = Book(title: "A Book", series: SeriesRef(name: "A Series", index: number))
        #expect(book.series?.display.hasPrefix("A Series #") == true)
        #expect(!OPFDocument.render(book).isEmpty)
        #expect(!BookField.seriesIndex.text(of: book).isEmpty)
        #expect(!ComicFileName.printed(number).isEmpty)
        let entry = LibraryEntry(book: book, number: 1, folder: "A/B (1)", formats: [])
        #expect(!NamePattern.value(of: .index, for: entry).isEmpty)
    }

    @Test("a comic's issue number, from ComicInfo and from the file name")
    func nonsenseComicNumber() throws {
        for text in Self.nonsense {
            let xml = "<ComicInfo><Series>Saga</Series><Number>\(text)</Number></ComicInfo>"
            let result = ComicMetadata.build(Data(xml.utf8), fallbackName: "x", pageCount: 1)
            #expect(result.book.title == "Saga")
            #expect(result.book.series == SeriesRef(name: "Saga", index: nil))
        }
        let digits = String(repeating: "9", count: 60)
        #expect(ComicFileName.book(from: "Saga \(digits)").series?.index == nil)
    }

    @Test("a comic's impossible month and day do not take its year with them")
    func nonsenseComicDate() {
        let xml = """
            <ComicInfo><Title>One</Title><Year>2019</Year>
            <Month>9223372036854775807</Month><Day>-9223372036854775807</Day></ComicInfo>
            """
        let result = ComicMetadata.build(Data(xml.utf8), fallbackName: "x", pageCount: 1)
        #expect(result.book.published == OPFDate.parse("2019-01-01"))
    }

    @Test("numbers in a foreign database: a Kobo's progress and a Calibre column")
    func nonsenseDatabaseNumbers() {
        #expect(KoboReadingState.percent((1e300).databaseValue) == 100)
        #expect(KoboReadingState.percent((-Double.infinity).databaseValue) == 0)
        #expect(KoboReadingState.percent((41.0).databaseValue) == 41)
        #expect(CalibreReader.whole("1e300".databaseValue) == nil)
        #expect(CalibreReader.whole("nan".databaseValue) == nil)
        #expect(CalibreReader.whole("8.0".databaseValue) == 8)
    }

    // MARK: Characters XML forbids

    @Test("no character makes the file unreadable, in an element or in an attribute")
    func forbiddenCharacters() throws {
        let scalars = (UInt32(0)...31).map { $0 } + [0x7F, 0x85, 0xFFFD, 0xFFFE, 0xFFFF]
        for value in scalars {
            let scalar = try #require(Unicode.Scalar(value))
            let text = "Before\(Character(scalar))After"
            let book = Book(
                title: text, titleSort: text, authors: [text], series: SeriesRef(name: text, index: 1), rating: 6,
                description: text, tags: [text], shelves: [text])
            let parsed = try OPFDocument.read(Data(OPFDocument.render(book).utf8), fallbackTitle: "x").book
            #expect(parsed.id == book.id, "U+\(String(value, radix: 16))")
            #expect(parsed.rating == 6)
            let forbidden = (value < 32 && ![9, 10, 13].contains(value)) || value >= 0xFFFE
            #expect(parsed.title == (forbidden ? "BeforeAfter" : text), "U+\(String(value, radix: 16))")
            #expect(parsed.titleSort == (forbidden ? "BeforeAfter" : text), "U+\(String(value, radix: 16))")
        }
    }

    // MARK: A damaged sidecar

    private struct Fixture {
        let folder: TemporaryFolder
        let index: LibraryIndex
        let entry: LibraryEntry
        var editor: MetadataEditor { MetadataEditor(root: folder.url) }
        var opf: URL { folder.url.appendingPathComponent("Author/Book (1)/metadata.opf") }
        var keptAside: [String] {
            folder.names(in: "Author/Book (1)").filter { $0.hasPrefix("metadata.opf.damaged-") }.sorted()
        }
    }

    private func library(sidecar: String?) async throws -> Fixture {
        let folder = try TemporaryFolder()
        _ = try folder.folder("Author/Book (1)")
        if let sidecar { _ = try folder.write("Author/Book (1)/metadata.opf", text: sidecar) }
        let index = try LibraryIndex(inMemory: "damaged-\(UUID().uuidString)")
        let entry = LibraryEntry(
            book: Book(title: "Book", authors: ["Author"]), number: 1, folder: "Author/Book (1)", formats: [])
        try await index.save(entry)
        return Fixture(folder: folder, index: index, entry: entry)
    }

    private static let damaged = """
        <package><metadata><dc:title>Salt & Bone</dc:title>
        <dc:publisher>A House</dc:publisher>
        <meta name="calibre:user_metadata:#mine" content="precious"/></metadata></package>
        """

    @Test("a sidecar that no longer parses is kept beside the new one, byte for byte")
    func damagedSidecarIsKept() async throws {
        let library = try await library(sidecar: Self.damaged)
        let change = MetadataChange.make(from: library.entry.book) { $0.stars = 4 }
        try await library.editor.apply(change, to: library.entry, in: library.index)

        #expect(library.keptAside.count == 1)
        let name = try #require(library.keptAside.first)
        let kept = library.opf.deletingLastPathComponent().appendingPathComponent(name)
        #expect(try String(contentsOf: kept, encoding: .utf8) == Self.damaged)
        #expect(try OPFDocument.read(Data(contentsOf: library.opf), fallbackTitle: "x").book.stars == 4)

        // The next edit finds a readable file and keeps nothing more.
        let again = MetadataChange.make(from: change.after) { $0.stars = 5 }
        try await library.editor.apply(again, to: library.entry, in: library.index)
        #expect(library.keptAside == [name])
    }

    @Test("a second damaged file on the same day does not replace the first one kept")
    func secondDamagedSidecar() async throws {
        let library = try await library(sidecar: Self.damaged)
        try OPFDocument.write(library.entry.book, to: library.opf.deletingLastPathComponent())
        try Data("not xml either".utf8).write(to: library.opf)
        try OPFDocument.write(library.entry.book, to: library.opf.deletingLastPathComponent())
        #expect(library.keptAside.count == 2)
    }

    @Test("a missing sidecar is simply written, with nothing kept aside")
    func missingSidecar() async throws {
        let library = try await library(sidecar: nil)
        let change = MetadataChange.make(from: library.entry.book) { $0.stars = 4 }
        try await library.editor.apply(change, to: library.entry, in: library.index)
        #expect(library.keptAside.isEmpty)
        #expect(FileManager.default.fileExists(atPath: library.opf.path))
    }

    @Test("a sidecar that is there but cannot be opened refuses the edit; file and index stay")
    func unopenableSidecar() async throws {
        let library = try await library(sidecar: Self.damaged)
        let path = library.opf.path
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path) }
        // Root reads through the permission bits, so there is nothing to prove.
        guard !FileManager.default.isReadableFile(atPath: path) else { return }

        let change = MetadataChange.make(from: library.entry.book) { $0.stars = 4 }
        await #expect(throws: OPFDocument.Failure.self) {
            try await library.editor.apply(change, to: library.entry, in: library.index)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        #expect(try String(contentsOf: library.opf, encoding: .utf8) == Self.damaged)
        #expect(try await library.index.entries(ids: [library.entry.id]).first?.book.stars == 0)
    }

    // MARK: Nesting

    @Test("XML nested far deeper than any book is not readable, rather than fatal")
    func deepNesting() throws {
        func nested(_ depth: Int) -> String {
            String(repeating: "<a>", count: depth) + String(repeating: "</a>", count: depth)
        }
        #expect(throws: XMLTree.Failure.self) { try XMLTree.parse(nested(5_000)) }
        #expect(throws: XMLTree.Failure.self) { try XMLTree.parse(nested(201)) }
        #expect(throws: Never.self) { try XMLTree.parse(nested(200)) }
    }
}
