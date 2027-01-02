import Foundation
import Testing

@testable import ShelfCore

#if canImport(Darwin)
    import Darwin
#endif

/// Small things a book file has besides its text, each lost or missed once.
@Suite("Small points in the file formats")
struct FormatDetailsTests {
    // MARK: Writing into an EPUB

    @Test("a cover the book names and does not contain is added under that name")
    func missingCoverIsAdded() throws {
        let archive = try EPUBCoverPatchTests.archive(
            extraMetadata: #"<meta name="cover" content="c"/>"#,
            manifestExtra: #"<item id="c" href="images/front.jpg" media-type="image/jpeg"/>"#)
        let result = try EPUBCoverPatch.entries(patchingCover: EPUBWriteTests.jpegB, in: archive)
        #expect(result.changed && !result.replacedExisting)
        let after = try ZipReader(data: try EPUBArchiveWriter.archive(result.entries))
        #expect(try after.data(at: "OEBPS/images/front.jpg") == EPUBWriteTests.jpegB)
        #expect(EPUBMetadata.read(after, fallbackTitle: "").cover == EPUBWriteTests.jpegB)
        #expect(after.entries.count == archive.entries.count + 1)
    }

    @Test("the file keeps its rights and its Finder tags")
    func attributesAreCarried() throws {
        let temporary = try TemporaryFolder()
        let file = try temporary.write("book.epub", data: EPUBWriteTests.book(title: "Old", author: "Author"))
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path)
        #if canImport(Darwin)
            let tag = "com.apple.metadata:_kMDItemUserTags"
            #expect(setxattr(file.path, tag, "red", 3, 0, 0) == 0)
        #endif

        try EPUBFileReplacement.replace(
            with: EPUBWriteTests.book(title: "New", author: "Author"), at: file, bookID: UUID(), disposal: .none)
        let rights = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        #expect(rights?.intValue == 0o640)
        #if canImport(Darwin)
            #expect(getxattr(file.path, tag, nil, 0, 0, 0) == 3)
        #endif
    }

    @Test("a signed book says so before it is written", arguments: [true, false])
    func signatureIsNamed(_ signed: Bool) throws {
        let temporary = try TemporaryFolder()
        let library = Library(root: try temporary.folder("library"))
        var entries = try EPUBArchiveWriter.entries(
            rewriting: ZipReader(data: EPUBWriteTests.book(title: "Old", author: "Author")))
        if signed { entries.append(.raw(path: "META-INF/signatures.xml", text: "<signatures/>")) }
        _ = try temporary.write("library/A/B (1)/book.epub", data: try EPUBArchiveWriter.archive(entries))
        let id = UUID()
        let format = BookFormat(
            bookID: id, format: .epub, fileName: "book.epub", byteSize: 1, sha256: "", modifiedAt: Date())
        let entry = LibraryEntry(
            book: Book(id: id, title: "New", authors: ["Author"]), number: 1, folder: "A/B (1)", formats: [format])
        let plan = try EPUBWrite.plan(for: entry, library: library).get()
        #expect(plan.isSigned == signed)
    }

    // MARK: PDF

    /// A PDF whose last `startxref` points back over more than the tail.
    private static func pdf(section: String) -> Data {
        var data = Data("%PDF-1.7\n".utf8)
        let offset = data.count
        data.append(Data(section.utf8))
        data.append(Data(repeating: 0x20, count: 100_000))
        data.append(Data("\nstartxref\n\(offset)\n%%EOF\n".utf8))
        return data
    }

    @Test(
        "the entry is found where startxref points, and only in the dictionary there",
        arguments: [
            ("xref\n0 1\n0000000000 65535 f \ntrailer\n<< /Size 9 /Encrypt 5 0 R >>\nstartxref\n0\n%%EOF\n", true),
            ("7 0 obj\n<< /Type /XRef /Encrypt 5 0 R /Length 9 >>\nstream\n", true),
            ("7 0 obj\n<< /Type /XRef /Length 9 >>\nstream\n(all about /Encrypt)", false),
        ])
    func encryptAtTheStart(_ section: String, _ isProtected: Bool) throws {
        let temporary = try TemporaryFolder()
        let file = try temporary.write("a.pdf", data: Self.pdf(section: section))
        #expect((DRMProbe.drm(of: file, format: .pdf) != nil) == isProtected)
    }

    // MARK: Covers

    @Test("a picture is drawn up to a limit, whatever its shape")
    func hugePicturesAreNotDrawn() {
        #expect(CoverImageRule.mayDraw(width: 4_960, height: 7_016))
        #expect(CoverImageRule.mayDraw(width: 0, height: 0))
        #expect(!CoverImageRule.mayDraw(width: 30_000, height: 30_000))
        #expect(!CoverImageRule.mayDraw(width: .max, height: 2))
    }
}
