import Foundation
import Testing

@testable import ShelfCore

/// What "Write into the Book File" may not get wrong: the characters of an older
/// file, the page a book calls its cover, a picture that is only named like one,
/// and – when something is wrong all the same – saying that it was written.
@Suite("Writing into an EPUB changes what was planned and nothing else")
struct EPUBWriteSafetyTests {

    // MARK: Encodings

    private static let umlauts = """
        <?xml version="1.0" encoding="ENCODING"?>
        <package xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf" \
        version="2.0" unique-identifier="id">
          <metadata>
            <dc:identifier id="id">urn:uuid:11111111-1111-1111-1111-111111111111</dc:identifier>
            <dc:title>Old</dc:title>
            <dc:creator opf:role="aut">Author</dc:creator>
            <dc:publisher>Käse &amp; Söhne</dc:publisher>
          </metadata>
          <manifest><item id="text" href="über.xhtml" media-type="application/xhtml+xml"/></manifest>
          <spine><itemref idref="text"/></spine>
        </package>
        """

    /// Foundation on Linux has no Windows code pages. A book in one is refused
    /// there, which is safe; Shelf itself only ever runs on a Mac.
    private static let olderEncodings: [(String, String.Encoding)] = {
        var known: [(String, String.Encoding)] = [("ISO-8859-1", .isoLatin1), ("UTF-16", .utf16)]
        #if canImport(Darwin)
            known.append(("windows-1252", .windowsCP1252))
        #endif
        return known
    }()

    private static func epub(opf: Data) throws -> Data {
        try EPUBArchiveWriter.archive([
            .raw(path: "mimetype", text: "application/epub+zip"),
            .raw(path: "META-INF/container.xml", text: EPUBCoverPatchTests.container),
            .raw(path: "OEBPS/content.opf", data: opf),
            .raw(path: "OEBPS/text.xhtml", text: "<html><body><p>Some text.</p></body></html>"),
        ])
    }

    @Test(
        "an older encoding is read as what it is, and written as UTF-8 that says so",
        arguments: Self.olderEncodings)
    func olderEncodingSurvives(_ name: String, _ encoding: String.Encoding) throws {
        let opf = try #require(Self.umlauts.replacingOccurrences(of: "ENCODING", with: name).data(using: encoding))
        let archive = try ZipReader(data: try Self.epub(opf: opf))
        let patched = try EPUBOPFPatch.entries(patching: .init(title: "Größe"), in: archive)
        let after = try ZipReader(data: try EPUBArchiveWriter.archive(patched.entries))

        let root = try XMLTree.parse(try after.data(at: "OEBPS/content.opf"))
        #expect(root.firstText(named: "title") == "Größe")
        #expect(root.firstText(named: "publisher") == "Käse & Söhne")
        #expect(root.descendants(named: "item").first?.attribute("href") == "über.xhtml")
    }

    @Test("a plain-letters file that declares an older encoding takes an umlaut")
    func asciiWithOlderDeclaration() throws {
        let opf = Self.umlauts.replacingOccurrences(of: "ENCODING", with: "ISO-8859-1")
            .replacingOccurrences(of: "ä", with: "a").replacingOccurrences(of: "ö", with: "o")
            .replacingOccurrences(of: "ü", with: "u")
        let archive = try ZipReader(data: try Self.epub(opf: Data(opf.utf8)))
        let patched = try EPUBOPFPatch.entries(patching: .init(title: "Größe"), in: archive)
        let after = try ZipReader(data: try EPUBArchiveWriter.archive(patched.entries))
        #expect(EPUBMetadata.read(after, fallbackTitle: "").book.title == "Größe")
    }

    @Test(
        "an encoding Shelf does not know, or one the bytes do not keep to, is refused",
        arguments: ["KOI8-R", "UTF-8"])
    func uncertainEncodingIsRefused(_ name: String) throws {
        let opf = try #require(Self.umlauts.replacingOccurrences(of: "ENCODING", with: name).data(using: .isoLatin1))
        let archive = try ZipReader(data: try Self.epub(opf: opf))
        #expect(throws: XMLText.Failure.self) {
            try EPUBOPFPatch.entries(patching: .init(title: "New"), in: archive)
        }
        #expect(throws: XMLText.Failure.self) {
            try EPUBCoverPatch.entries(patchingCover: EPUBWriteTests.jpegB, in: archive)
        }
    }

    // MARK: What counts as the cover

    private static let page = "<html><body><img src=\"front.jpg\"/></body></html>"

    /// An EPUB 2 whose cover declaration names a page, beside a real image.
    private static func bookNamingAPage() throws -> ZipReader {
        try EPUBCoverPatchTests.archive(
            extraMetadata: #"<meta name="cover" content="cover-page"/>"#,
            manifestExtra: #"<item id="cover-page" href="cover.xhtml" media-type="application/xhtml+xml"/>"#
                + #"<item id="cover-img" href="front.jpg" media-type="image/jpeg"/>"#,
            coverPath: "OEBPS/cover.xhtml", coverBytes: Data(page.utf8), extraCoverPath: "OEBPS/front.jpg")
    }

    @Test("a page named as the cover is passed over for the real image")
    func aPageIsNotACover() throws {
        let read = EPUBMetadata.read(try Self.bookNamingAPage(), fallbackTitle: "")
        #expect(read.coverName == "front.jpg")
    }

    @Test("a new cover leaves that page alone and becomes the one the book names")
    func aPageIsNotOverwritten() throws {
        let archive = try Self.bookNamingAPage()
        let result = try EPUBCoverPatch.entries(patchingCover: EPUBWriteTests.jpegB, in: archive)
        let after = try ZipReader(data: try EPUBArchiveWriter.archive(result.entries))
        #expect(try after.data(at: "OEBPS/cover.xhtml") == Data(Self.page.utf8))
        #expect(EPUBMetadata.read(after, fallbackTitle: "").cover == EPUBWriteTests.jpegB)
        // Re-pointed, not doubled: a reader takes the first one it finds.
        let root = try XMLTree.parse(try after.data(at: "OEBPS/content.opf"))
        #expect(root.descendants(named: "meta").filter { $0.attribute("name") == "cover" }.count == 1)
    }

    @Test("a page declared with an image's type is refused rather than overwritten")
    func aPageInDisguiseIsRefused() throws {
        let archive = try EPUBCoverPatchTests.archive(
            extraMetadata: #"<meta name="cover" content="c"/>"#,
            manifestExtra: #"<item id="c" href="cover.jpg" media-type="image/jpeg"/>"#,
            coverPath: "OEBPS/cover.jpg", coverBytes: Data(Self.page.utf8))
        #expect(throws: EPUBCoverPatch.Failure.self) {
            try EPUBCoverPatch.entries(patchingCover: EPUBWriteTests.jpegB, in: archive)
        }
    }

    @Test("a picture that merely has “cover” in its name is not replaced")
    func aGuessedCoverIsNotReplaced() throws {
        let archive = try EPUBCoverPatchTests.archive(
            manifestExtra: #"<item id="map" href="discovery-map.png" media-type="image/png"/>"#,
            coverPath: "OEBPS/discovery-map.png", coverBytes: EPUBCoverPatchTests.pngBytes)
        let result = try EPUBCoverPatch.entries(patchingCover: EPUBWriteTests.jpegB, in: archive)
        let after = try ZipReader(data: try EPUBArchiveWriter.archive(result.entries))
        #expect(!result.replacedExisting)
        #expect(try after.data(at: "OEBPS/discovery-map.png") == EPUBCoverPatchTests.pngBytes)
        #expect(EPUBMetadata.read(after, fallbackTitle: "").cover == EPUBWriteTests.jpegB)
    }

    @Test("the cover a book already shows is nothing to write, declared or not")
    func aGuessedCoverThatIsTheSame() throws {
        let archive = try EPUBCoverPatchTests.archive(
            manifestExtra: #"<item id="i" href="cover.png" media-type="image/png"/>"#,
            coverPath: "OEBPS/cover.png", coverBytes: EPUBCoverPatchTests.pngBytes)
        #expect(try !EPUBCoverPatch.entries(patchingCover: EPUBCoverPatchTests.pngBytes, in: archive).changed)
    }

    // MARK: The check after writing

    @Test("a result whose OPF cannot be read is refused, and the original stays")
    func unreadableResultIsRefused() throws {
        let folder = try TemporaryFolder()
        let original = try EPUBWriteTests.bookWithNoTitleAndNoAuthor()
        let url = try folder.write("book.epub", data: original)
        let broken = try Self.epub(opf: Data("<package><metadata>".utf8))
        #expect(throws: EPUBFileReplacement.Refusal.self) {
            try EPUBFileReplacement.replace(with: broken, at: url, bookID: UUID(), disposal: .none)
        }
        #expect(try Data(contentsOf: url) == original)
        #expect(folder.names(in: "") == ["book.epub"])
    }

    /// The archive of `original` with `title` patched in, and whatever `change`
    /// then does to it.
    private static func rewritten(
        _ original: Data, title: String, _ change: (inout [ZipArchiveWriter.Entry]) -> Void = { _ in }
    ) throws -> Data {
        var entries = try EPUBOPFPatch.entries(patching: .init(title: title), in: ZipReader(data: original)).entries
        change(&entries)
        return try EPUBArchiveWriter.archive(entries)
    }

    /// What goes wrong between the plan and the file, one thing at a time.
    enum Mishap: CaseIterable, Sendable {
        case none, titleNotWritten, pageChanged, pageMissing, partAdded, coverChanged
    }

    private static func content(_ original: Data, _ mishap: Mishap) throws -> Data {
        func replacing(_ suffix: String, with data: Data) throws -> Data {
            try rewritten(original, title: "New Title") { entries in
                for index in entries.indices where entries[index].path.hasSuffix(suffix) {
                    entries[index] = .raw(path: entries[index].path, data: data)
                }
            }
        }
        switch mishap {
        case .none: return try rewritten(original, title: "New Title")
        case .titleNotWritten: return try rewritten(original, title: "Old")
        case .pageChanged: return try replacing(".xhtml", with: Data("<html/>".utf8))
        case .coverChanged: return try replacing("cover.jpg", with: EPUBWriteTests.jpegB)
        case .pageMissing:
            return try rewritten(original, title: "New Title") { $0.removeAll { $0.path.hasSuffix(".xhtml") } }
        case .partAdded:
            return try rewritten(original, title: "New Title") { $0.append(.raw(path: "extra.txt", text: "x")) }
        }
    }

    @Test("what was planned goes in; anything else is refused and leaves the original", arguments: Mishap.allCases)
    func theResultIsHeldAgainstThePlan(_ mishap: Mishap) throws {
        let original = EPUBWriteTests.bookWithCover(title: "Old", author: "Author", coverBytes: EPUBWriteTests.jpegA)
        let folder = try TemporaryFolder()
        let url = try folder.write("book.epub", data: original)
        // Spaces, and a character XML cannot carry, are not a difference.
        let planned = EPUBFileReplacement.Expectation(
            fields: .init(title: "New  Title\u{1}", authors: ["Author"]), unwritten: [], cover: nil)
        let content = try Self.content(original, mishap)
        let written = try? EPUBFileReplacement.replace(
            with: content, at: url, bookID: UUID(), expecting: planned, disposal: .none)
        #expect((written != nil) == (mishap == .none))
        #expect(try Data(contentsOf: url) == (mishap == .none ? content : original))
    }

    @Test("a planned cover has to be the one that is there afterwards", arguments: [true, false])
    func thePlannedCoverIsChecked(_ isRight: Bool) throws {
        let original = EPUBWriteTests.bookWithCover(title: "Old", author: "Author", coverBytes: EPUBWriteTests.jpegA)
        let content = try EPUBArchiveWriter.archive(
            try EPUBCoverPatch.entries(patchingCover: EPUBWriteTests.jpegB, in: ZipReader(data: original)).entries)
        let folder = try TemporaryFolder()
        let url = try folder.write("book.epub", data: original)
        let planned = EPUBFileReplacement.Expectation(
            fields: .init(), unwritten: [], cover: isRight ? EPUBWriteTests.jpegB : EPUBCoverPatchTests.pngBytes)
        let written = try? EPUBFileReplacement.replace(
            with: content, at: url, bookID: UUID(), expecting: planned, disposal: .none)
        #expect((written != nil) == isRight)
    }
}
