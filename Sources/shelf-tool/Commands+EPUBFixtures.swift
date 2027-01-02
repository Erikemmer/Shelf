import Foundation
import ShelfCore
import ShelfFixtures

/// Libraries for the "Write into the Book File" proofs.
extension Commands {

    // MARK: epub-write-fixture

    /// Builds the small library `Scripts/write-into-book-shot.sh` screenshots
    /// "Write into the Book File" against: three ordinary EPUBs, one
    /// protected by Adobe DRM (refused before anything is written), and one
    /// with no `<dc:title>` element at all — the one real case
    /// `EPUBOPFPatch` never invents a title for, and the reason the sheet's
    /// "cannot be written" marker exists. One ordinary book is then edited
    /// in Shelf — publisher, language, published date, description — so it
    /// carries fields the book's own file does not yet, which is what the
    /// sheet's old→new list has something to show. Synthetic only
    /// (`CLAUDE.md`); nothing here is a borrowed book.
    static func epubWriteFixture(_ arguments: [String]) async throws {
        guard let folder = arguments.first else {
            print("usage: shelf-tool epub-write-fixture <library folder>")
            exit(2)
        }
        let libraryURL = URL(fileURLWithPath: (folder as NSString).expandingTildeInPath, isDirectory: true)
        let source = libraryURL.deletingLastPathComponent()
            .appendingPathComponent("epub-write-fixture-source", isDirectory: true)
        try? FileManager.default.removeItem(at: source)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)

        // Plain, short, hand-picked books — a screenshot needs titles a
        // reader can take in at a glance, not `SyntheticBooks`' own
        // edge-case ones (a title long enough to trip a file-name limit is
        // exactly what that generator is for).
        let ordinary = [
            Book(title: "The Glass Almanac", authors: ["Rosa Feldmann"]),
            Book(title: "Cinders and Salt", authors: ["Tomas Okafor"]),
            Book(title: "The Quiet Harbour", authors: ["Ingrid Solberg"]),
        ]
        var editedTitle = ""
        for book in ordinary {
            let epub = SyntheticEPUB(book: book).data()
            try epub.write(to: source.appendingPathComponent("\(book.title).epub"))
            if editedTitle.isEmpty { editedTitle = book.title }
        }

        let drmBook = Book(title: "A Protected Book", authors: ["Someone Protected"])
        try SyntheticEPUB.withAdobeDRM(book: drmBook).data()
            .write(to: source.appendingPathComponent("A Protected Book.epub"))

        try Self.noTitleEPUB(author: "A Nameless Author")
            .write(to: source.appendingPathComponent("Nameless.epub"))

        try await Self.importFolder([source.path, libraryURL.path])
        try? FileManager.default.removeItem(at: source)

        let (library, index) = try Self.openLibrary(libraryURL.path)
        let entry = try await Self.findBook(editedTitle, in: index)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let published = calendar.date(from: DateComponents(year: 2024, month: 3, day: 7))
        let change = MetadataChange.make(from: entry.book) {
            $0.publisher = "Erik & Erik Press"
            $0.language = "en"
            $0.published = published
            $0.description = "Added in Shelf, not yet in the book's own file."
        }
        let updated = try await MetadataEditor(library: library).apply(change, to: entry, in: index)

        // "The Quiet Harbour" is the book the DRM screenshot pairs with "A
        // Protected Book" — it needs one real difference of its own, or a
        // mixed selection has nothing left to write at all once a plan with
        // no actual change is correctly left alone (Sprint 10, Schritt E2
        // fix): a DRM refusal beside a book that would not change either is
        // not a mixed selection any screenshot can show as one.
        let harbourEntry = try await Self.findBook("The Quiet Harbour", in: index)
        let harbourChange = MetadataChange.make(from: harbourEntry.book) {
            $0.publisher = "Harbour House"
        }
        let updatedHarbour = try await MetadataEditor(library: library)
            .apply(harbourChange, to: harbourEntry, in: index)

        let noTitleEntry = try await Self.findBook("Nameless", in: index)
        print("epub-write-fixture: \(libraryURL.path)")
        print("  edited book, publisher/language/date/description now differ: “\(updated.book.title)”")
        print("  edited book, publisher now differs: “\(updatedHarbour.book.title)”")
        print("  DRM book, refused before anything is written: “A Protected Book”")
        print("  no-title book, title cannot be written: “\(noTitleEntry.book.title)”")
    }

    /// A small library for Sprint 11's own cover screenshots
    /// (`Scripts/write-into-book-cover-shot.sh`) — the three cover states
    /// "Write into the Book File" has to show: a cover Shelf would replace,
    /// a book with none of its own that Shelf could add one to, and a
    /// cover that already matches.
    static func epubCoverWriteFixture(_ arguments: [String]) async throws {
        guard arguments.count >= 4 else {
            print(
                "usage: shelf-tool epub-cover-write-fixture <library folder> <old.jpg> <new.jpg> <added.jpg>")
            exit(2)
        }
        let libraryURL = URL(fileURLWithPath: (arguments[0] as NSString).expandingTildeInPath, isDirectory: true)
        let coverOld = try Data(contentsOf: URL(fileURLWithPath: (arguments[1] as NSString).expandingTildeInPath))
        let coverNew = try Data(contentsOf: URL(fileURLWithPath: (arguments[2] as NSString).expandingTildeInPath))
        let coverAdded = try Data(
            contentsOf: URL(fileURLWithPath: (arguments[3] as NSString).expandingTildeInPath))

        let source = libraryURL.deletingLastPathComponent()
            .appendingPathComponent("epub-cover-write-fixture-source", isDirectory: true)
        try? FileManager.default.removeItem(at: source)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)

        let almanac = Book(title: "The Glass Almanac", authors: ["Rosa Feldmann"])
        try SyntheticEPUB(book: almanac, cover: coverOld).data()
            .write(to: source.appendingPathComponent("The Glass Almanac.epub"))

        // No cover at all in this one's own file.
        let cinders = Book(title: "Cinders and Salt", authors: ["Tomas Okafor"])
        try SyntheticEPUB(book: cinders).data()
            .write(to: source.appendingPathComponent("Cinders and Salt.epub"))

        let harbour = Book(title: "The Quiet Harbour", authors: ["Ingrid Solberg"])
        try SyntheticEPUB(book: harbour, cover: coverOld).data()
            .write(to: source.appendingPathComponent("The Quiet Harbour.epub"))

        try await Self.importFolder([source.path, libraryURL.path])
        try? FileManager.default.removeItem(at: source)

        let (library, index) = try Self.openLibrary(libraryURL.path)

        // "The Glass Almanac": a publisher edit, and its own cover.<ext> is
        // swapped for a different image after import — exactly what
        // `Replace Cover…` (ADR 0020) would leave behind, never written
        // into the book's own file until this command exists to ask for
        // it. The sheet's cover row and its publisher row show old → new
        // side by side, in the one sheet.
        let almanacEntry = try await Self.findBook("The Glass Almanac", in: index)
        let almanacChange = MetadataChange.make(from: almanacEntry.book) {
            $0.publisher = "Erik & Erik Press"
        }
        _ = try await MetadataEditor(library: library).apply(almanacChange, to: almanacEntry, in: index)
        let almanacFolder = library.root.appendingPathComponent(almanacEntry.folder, isDirectory: true)
        for existing in CoverFile.urls(in: almanacFolder) {
            try? FileManager.default.removeItem(at: existing)
        }
        try coverNew.write(to: almanacFolder.appendingPathComponent(CoverFile.name(for: coverNew)))

        // "Cinders and Salt": no cover in the book, but Shelf has one to
        // offer — added beside it exactly as `Download Cover…` would leave
        // one, never written into the book itself (Sprint 9's own rule).
        let cindersEntry = try await Self.findBook("Cinders and Salt", in: index)
        let cindersFolder = library.root.appendingPathComponent(cindersEntry.folder, isDirectory: true)
        try coverAdded.write(to: cindersFolder.appendingPathComponent(CoverFile.name(for: coverAdded)))

        // "The Quiet Harbour": untouched since import — its own cover.<ext>
        // is exactly what import extracted from the book, so the sheet's
        // cover row reads "already the same", and nothing else about this
        // book changed either.

        print("epub-cover-write-fixture: \(libraryURL.path)")
        print("  cover changed, alongside a field: “The Glass Almanac”")
        print("  no cover in the book, Shelf has one to offer: “Cinders and Salt”")
        print("  cover already the same, nothing else changed: “The Quiet Harbour”")
    }

    /// A minimal, valid EPUB with a `dc:creator` but no `dc:title` at all —
    /// built with `EPUBArchiveWriter` itself, not a second implementation.
    /// `SyntheticEPUB` always writes a title, on purpose (every fixture
    /// elsewhere needs one), so this one case is built by hand.
    private static func noTitleEPUB(author: String) throws -> Data {
        let opf = """
            <?xml version='1.0' encoding='utf-8'?>
            <package xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf" \
            version="2.0" unique-identifier="id">
              <metadata>
                <dc:identifier id="id">urn:uuid:\(UUID().uuidString)</dc:identifier>
                <dc:creator opf:role="aut">\(author)</dc:creator>
              </metadata>
              <manifest>
                <item id="text" href="text.xhtml" media-type="application/xhtml+xml"/>
              </manifest>
              <spine><itemref idref="text"/></spine>
            </package>
            """
        let entries: [ZipArchiveWriter.Entry] = [
            .raw(path: "mimetype", text: "application/epub+zip"),
            .raw(
                path: "META-INF/container.xml",
                text: """
                    <?xml version="1.0" encoding="UTF-8"?>
                    <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                      <rootfiles>
                        <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
                      </rootfiles>
                    </container>
                    """),
            .raw(path: "OEBPS/content.opf", text: opf),
            .raw(path: "OEBPS/text.xhtml", text: "<html><body><p>A nameless book.</p></body></html>"),
        ]
        return try EPUBArchiveWriter.archive(entries)
    }

    static func verifyExactlyOneEntryDiffers(
        original: ZipReader, patched: ZipReader
    ) throws -> (
        ok: Bool, differing: [String], opfBefore: Int, opfAfter: Int
    ) {
        guard original.entries.map(\.path) == patched.entries.map(\.path) else {
            return (false, ["(entry list differs)"], 0, 0)
        }
        var differing: [String] = []
        var opfBefore = 0
        var opfAfter = 0
        for entry in original.files {
            guard let patchedEntry = patched.entry(at: entry.path) else { continue }
            let originalPayload = try original.compressedData(for: entry)
            let patchedPayload = try patched.compressedData(for: patchedEntry)
            let same =
                entry.method == patchedEntry.method && entry.crc32 == patchedEntry.crc32
                && entry.uncompressedSize == patchedEntry.uncompressedSize && originalPayload == patchedPayload
            if !same {
                differing.append(entry.path)
                opfBefore = originalPayload.count
                opfAfter = patchedPayload.count
            }
        }
        return (differing.count == 1, differing, opfBefore, opfAfter)
    }
}
