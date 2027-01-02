import Foundation
import Testing

@testable import ShelfCore
@testable import ShelfFixtures

/// Recognising protection, and never doing anything else about it.
///
/// Every test here checks two things at once: that the flag is seen, and that
/// the file is otherwise read and kept. Shelf detects DRM so it can tell the
/// user why a book's metadata is thin — not as a step towards anything, and
/// nothing in this repository explains how to remove it (CONCEPT §12, ADR 0012).
@Suite("Recognising DRM")
struct DRMProbeTests {

    private func hasher() -> HasherFactory { PortableSHA256Hasher.factory }

    // MARK: The probe itself

    private func epub(announcing entries: String) throws -> Data {
        let archive = try ZipReader(data: SyntheticEPUB(book: Book(title: "T", authors: ["A"])).data())
        return try EPUBArchiveWriter.archive(
            try EPUBArchiveWriter.entries(rewriting: archive) + [
                .raw(path: EPUBMetadata.encryptionPath, text: "<encryption>\(entries)</encryption>")
            ])
    }

    private func entry(_ algorithm: String) -> String {
        "<EncryptedData><EncryptionMethod Algorithm=\"\(algorithm)\"/></EncryptedData>"
    }

    private static let fonts = ["http://www.idpf.org/2008/embedding", "http://ns.adobe.com/pdf/enc#RC"]

    /// A publisher scrambles an embedded font so nobody lifts it out of the
    /// book. The book itself is open.
    @Test("a scrambled font is not protection", arguments: fonts)
    func scrambledFont(algorithm: String) throws {
        let folder = try TemporaryFolder()
        let url = try folder.write("f.epub", data: try epub(announcing: entry(algorithm)))
        #expect(DRMProbe.drm(of: url, format: .epub) == nil)
        #expect(EPUBMetadata.read(try ZipReader(url: url), fallbackTitle: "f").drm == nil)
        #expect(throws: Never.self) { try EPUBFileReplacement.preflight(url) }
    }

    @Test("anything beside or instead of a font still is", arguments: [true, false])
    func fontAndMore(hasFont: Bool) throws {
        let folder = try TemporaryFolder()
        let text = (hasFont ? entry(Self.fonts[0]) : "") + entry("http://www.w3.org/2001/04/xmlenc#aes128-cbc")
        let url = try folder.write("f.epub", data: try epub(announcing: text))
        #expect(DRMProbe.drm(of: url, format: .epub) == .adobeADEPT)
    }

    @Test(
        "a file that does not say clearly counts as protected",
        arguments: ["", "<EncryptedData/>", "<EncryptedData>", "<EncryptedData><EncryptionMethod/></EncryptedData>"])
    func unclear(text: String) throws {
        let folder = try TemporaryFolder()
        let url = try folder.write("f.epub", data: try epub(announcing: text))
        #expect(DRMProbe.drm(of: url, format: .epub) == .adobeADEPT)
    }

    @Test("an EPUB with META-INF/encryption.xml is Adobe DRM")
    func adobeEPUB() throws {
        let folder = try TemporaryFolder()
        let book = Book(title: "Protected", authors: ["A Publisher"])
        let url = try folder.write("p.epub", data: SyntheticEPUB.withAdobeDRM(book: book).data())

        #expect(DRMProbe.drm(of: url, format: .epub) == .adobeADEPT)
        // And the same file without it is not protected, which is what makes
        // the test above mean something.
        let clean = try folder.write("c.epub", data: SyntheticEPUB(book: book).data())
        #expect(DRMProbe.drm(of: clean, format: .epub) == nil)
    }

    @Test("a MOBI or AZW3 announcing EXTH 209 is Kindle DRM")
    func kindleMobi() throws {
        let folder = try TemporaryFolder()
        let book = Book(title: "Protected", authors: ["A Publisher"])

        for (name, format, isAZW3) in [("p.mobi", BookFileFormat.mobi, false), ("p.azw3", .azw3, true)] {
            let url = try folder.write(
                name, data: SyntheticMobi(book: book, isAZW3: isAZW3, withKindleDRM: true).data())
            #expect(DRMProbe.drm(of: url, format: format) == .kindle)
        }
        let clean = try folder.write("c.mobi", data: SyntheticMobi(book: book).data())
        #expect(DRMProbe.drm(of: clean, format: .mobi) == nil)
    }

    @Test("a comic carries no scheme Shelf recognises")
    func noSchemeForComics() throws {
        let folder = try TemporaryFolder()
        let cbz = try folder.write("a.cbz", data: SyntheticComic().data())
        #expect(DRMProbe.drm(of: cbz, format: .cbz) == nil)
    }

    // MARK: KFX – the container's own marker, nothing decoded (ADR 0011, addendum)

    /// A `DRMION` container announces protection at the very first bytes.
    @Test("a KFX starting with a DRMION container is Kindle DRM")
    func kfxDRMION() throws {
        let folder = try TemporaryFolder()
        let url = try folder.write("a.kfx", data: Data("DRMION".utf8) + Data([0, 0, 0, 0]))
        #expect(DRMProbe.drm(of: url, format: .kfx) == .kfx)
        #expect(DRMProbe.examined(of: url, format: .kfx))
    }

    /// A plain `CONT` container has no ZIP entries to hold a voucher in –
    /// clean, and confidently so, unlike the "everything else" case below.
    @Test("a KFX starting with a plain CONT container is clean and examined")
    func kfxCONT() throws {
        let folder = try TemporaryFolder()
        let url = try folder.write("a.kfx", data: Data("CONT".utf8) + Data([0, 0, 0, 0]))
        #expect(DRMProbe.drm(of: url, format: .kfx) == nil)
        #expect(DRMProbe.examined(of: url, format: .kfx))
    }

    /// A KFX-ZIP holding a `.voucher` entry announces protection through its
    /// archive listing rather than through raw magic bytes.
    @Test("a KFX-ZIP holding a .voucher entry is Kindle DRM")
    func kfxZipWithVoucher() throws {
        let folder = try TemporaryFolder()
        let zip = ZipWriter().archive([
            .init(path: "book.kdf", text: "not read"),
            .init(path: "book.voucher", text: "not read either"),
        ])
        let url = try folder.write("a.kfx", data: zip)
        #expect(DRMProbe.drm(of: url, format: .kfx) == .kfx)
        #expect(DRMProbe.examined(of: url, format: .kfx))
    }

    /// A KFX-ZIP with no voucher is not *proof* of clean the way a `CONT`
    /// container is – only the absence of the one signal this project reads –
    /// so it stays unguessed rather than badged clean.
    @Test("a KFX-ZIP with no voucher is not checked, not called clean")
    func kfxZipWithoutVoucher() throws {
        let folder = try TemporaryFolder()
        let zip = ZipWriter().archive([.init(path: "book.kdf", text: "not read")])
        let url = try folder.write("a.kfx", data: zip)
        #expect(DRMProbe.drm(of: url, format: .kfx) == nil)
        #expect(!DRMProbe.examined(of: url, format: .kfx))
    }

    /// Bytes that match none of the three known markers – the honest default.
    @Test("a KFX with unrecognised bytes is not checked")
    func kfxUnrecognised() throws {
        let folder = try TemporaryFolder()
        let url = try folder.write("a.kfx", data: Data("not a kfx container at all".utf8))
        #expect(DRMProbe.drm(of: url, format: .kfx) == nil)
        #expect(!DRMProbe.examined(of: url, format: .kfx))
    }

    /// A missing file is unreadable, not "not checked" in some new way – the
    /// same "erring towards not protected" rule as every other format, stated
    /// for `examined(of:format:)` too.
    @Test("a missing KFX is not checked, the same as an unreadable one")
    func kfxMissing() {
        let missing = URL(fileURLWithPath: "/nowhere/at/all.kfx")
        #expect(DRMProbe.drm(of: missing, format: .kfx) == nil)
        #expect(!DRMProbe.examined(of: missing, format: .kfx))
    }

    @Test("an ordinary PDF is not called protected")
    func plainPDF() throws {
        let folder = try TemporaryFolder()
        let url = try folder.write("a.pdf", data: SyntheticPDF(book: Book(title: "Emma", authors: ["A"])).data())
        #expect(DRMProbe.drm(of: url, format: .pdf) == nil)
    }

    /// The heuristic, stated: an encrypted PDF names `/Encrypt` in its trailer,
    /// and the trailer is at the end of the file.
    @Test("a PDF naming /Encrypt in its trailer is protected")
    func encryptedPDF() throws {
        let folder = try TemporaryFolder()
        var pdf = SyntheticPDF(book: Book(title: "Emma", authors: ["A"])).data()
        pdf.append(Data("\ntrailer\n<< /Encrypt 9 0 R >>\n%%EOF\n".utf8))
        let url = try folder.write("e.pdf", data: pdf)
        #expect(DRMProbe.drm(of: url, format: .pdf) == .unknown)
    }

    /// Erring towards "not protected" on purpose: a badge that is missing is a
    /// smaller wrong than a badge on a file that reads perfectly well.
    @Test("a file that cannot be read is unreadable, not protected")
    func unreadableIsNotProtected() {
        let missing = URL(fileURLWithPath: "/nowhere/at/all.epub")
        for format in BookFileFormat.allCases {
            #expect(DRMProbe.drm(of: missing, format: format) == nil, "\(format.label) called a missing file protected")
        }
    }

    // MARK: One badge for a book whose files disagree

    /// A protected book bought twice really is an EPUB with Adobe's DRM and an
    /// AZW3 with Kindle's. The grid has room for one badge, and naming either
    /// one of them would be wrong about the other file.
    @Test("a book protected two different ways is badged simply 'DRM'")
    func mixedProtection() {
        let id = UUID()
        func format(_ kind: BookFileFormat, _ drm: DRMKind?) -> BookFormat {
            BookFormat(bookID: id, format: kind, fileName: "x.\(kind.rawValue)", byteSize: 1, sha256: "d", drm: drm)
        }
        var entry = LibraryEntry(book: Book(id: id, title: "Protected", authors: ["A"]), number: 1, folder: "A/B")

        entry.formats = [format(.epub, .adobeADEPT), format(.azw3, .kindle)]
        #expect(entry.drm == .unknown)
        #expect(entry.drm?.label == "DRM")

        // One kind, however many files carry it, keeps its own name.
        entry.formats = [format(.mobi, .kindle), format(.azw3, .kindle)]
        #expect(entry.drm == .kindle)

        // A protected file next to an unprotected one is still that protection.
        entry.formats = [format(.epub, .adobeADEPT), format(.pdf, nil)]
        #expect(entry.drm == .adobeADEPT)

        entry.formats = [format(.epub, nil), format(.pdf, nil)]
        #expect(entry.drm == nil)
    }

    /// Sprint 17, Teil A: found live in a real import — 36 KFX files, none of
    /// them ever opened for DRM, sitting under a headline that just said
    /// "DRM: 0". A book's own `drm == nil` cannot be trusted on its own; this
    /// is the flag that says whether every file backing it up.
    @Test("a book is 'fully examined' only when every one of its files is")
    func drmWasFullyExamined() {
        let id = UUID()
        func format(_ kind: BookFileFormat, _ drm: DRMKind?) -> BookFormat {
            BookFormat(bookID: id, format: kind, fileName: "x.\(kind.rawValue)", byteSize: 1, sha256: "d", drm: drm)
        }
        var entry = LibraryEntry(book: Book(id: id, title: "Solo", authors: ["A"]), number: 1, folder: "A/B")

        // Every file examinable, none of them clean: fully examined either way.
        entry.formats = [format(.epub, nil)]
        #expect(entry.drmWasFullyExamined)

        // A KFX-only book: the one case that made this necessary.
        entry.formats = [format(.kfx, nil)]
        #expect(entry.drm == nil, "DRMProbe never opens a KFX, so this is unchanged")
        #expect(!entry.drmWasFullyExamined)

        // A clean EPUB beside a KFX sibling – exactly the case that would
        // otherwise leave no badge on a book nobody fully checked.
        entry.formats = [format(.epub, nil), format(.kfx, nil)]
        #expect(entry.drm == nil)
        #expect(!entry.drmWasFullyExamined)

        // Real DRM found on the examinable file still wins the badge, and
        // is still not the whole truth about the book's other file.
        entry.formats = [format(.epub, .adobeADEPT), format(.kfx, nil)]
        #expect(entry.drm == .adobeADEPT)
        #expect(!entry.drmWasFullyExamined)
    }

    /// The whole point of the addendum: once a KFX's own container has been
    /// classified, the book it belongs to can be "fully examined" too – a
    /// `drmExamined` explicitly passed as `true` is what a real rebuild now
    /// does for a `CONT`/`DRMION`/voucher-classified file (Sprint 18, Teil B4).
    @Test("a classified KFX makes its book fully examined too")
    func kfxOwnExaminationCountsToo() {
        let id = UUID()
        var entry = LibraryEntry(book: Book(id: id, title: "Solo", authors: ["A"]), number: 1, folder: "A/B")

        entry.formats = [
            BookFormat(
                bookID: id, format: .kfx, fileName: "x.kfx", byteSize: 1, sha256: "d", drm: nil,
                drmExamined: true)
        ]
        #expect(entry.drm == nil)
        #expect(entry.drmWasFullyExamined)

        entry.formats = [
            BookFormat(
                bookID: id, format: .kfx, fileName: "x.kfx", byteSize: 1, sha256: "d", drm: .kfx,
                drmExamined: true)
        ]
        #expect(entry.drm == .kfx)
        #expect(entry.drmWasFullyExamined)
    }

    // MARK: The defect the proof run found

    /// **The regression this file exists for.** The importer detected DRM and
    /// stored it; `Rebuild Index from Folders` set it back to nothing. Nine
    /// protected files in the measuring library, nine badges, and after a
    /// rebuild zero — with nothing failing and nothing logged.
    ///
    /// The index is a cache and may be thrown away at any time (ADR 0001), so
    /// anything it holds has to be re-derivable from the folder. This one was
    /// not.
    @Test("DRM survives throwing the index away and rebuilding from the folders")
    func drmSurvivesARebuild() async throws {
        let temporary = try TemporaryFolder()
        let (library, _) = try Library.create(at: try temporary.folder("Lib"))

        // Three protected files of the three kinds that can carry the
        // announcement, and one clean book so the test can tell "everything is
        // badged" from "the right things are badged".
        var candidates: [ImportCandidate] = []
        let protectedBook = Book(title: "Protected", authors: ["A Publisher"])
        let files: [(String, BookFileFormat, Data)] = [
            ("p.epub", .epub, SyntheticEPUB.withAdobeDRM(book: protectedBook).data()),
            ("p.mobi", .mobi, SyntheticMobi(book: protectedBook, withKindleDRM: true).data()),
            ("p.azw3", .azw3, SyntheticMobi(book: protectedBook, isAZW3: true, withKindleDRM: true).data()),
            ("clean.epub", .epub, SyntheticEPUB(book: Book(title: "Clean", authors: ["Somebody"])).data()),
        ]
        for (name, format, data) in files {
            let url = try temporary.write("source/\(name)", data: data)
            let read = BookFileReader.read(url: url, format: format)
            candidates.append(
                ImportCandidate(
                    source: url, byteSize: Int64(data.count), format: format,
                    sha256: try FileDigest.sha256(of: url, makeHasher: hasher()),
                    book: read.book, cover: read.cover.map { _ in .bookFile }, drm: read.drm))
        }

        let plan = ImportPlanner.plan(candidates: candidates)
        let outcome = try await ImportRunner(makeHasher: hasher())
            .run(.init(library: library, plan: plan, sourceDescription: "test"))

        let importedDRM = outcome.entries.flatMap { $0.formats }.compactMap(\.drm)
        #expect(importedDRM.count == 3)
        #expect(Set(importedDRM) == [.adobeADEPT, .kindle])

        // And now the part that was broken: throw it all away and read the
        // folders again.
        let rebuilt = try IndexRebuilder(makeHasher: hasher()).rebuild(library)
        let rebuiltDRM = rebuilt.entries.flatMap { $0.formats }.compactMap(\.drm)

        #expect(rebuiltDRM.count == 3, "a rebuild lost the DRM badges")
        #expect(Set(rebuiltDRM) == [.adobeADEPT, .kindle])
        // The clean book is still clean: the fix must not badge everything.
        #expect(rebuilt.entries.flatMap { $0.formats }.count == 4)
    }

    /// A rebuild is the one production path that ever asks `DRMProbe` about a
    /// KFX (Sprint 18, Teil B4) — proof that the classification and the
    /// per-file `drmExamined` flag both really reach `LibraryEntry`, not just
    /// `DRMProbe` in isolation.
    @Test("a rebuild classifies KFX files by their own container, three ways")
    func kfxClassificationSurvivesARebuild() throws {
        let folder = try TemporaryFolder()
        let (library, _) = try Library.create(at: try folder.folder("Lib"))
        try folder.write("Lib/A/Protected (1)/Protected - A.kfx", data: Data("DRMION".utf8) + Data([0, 0]))
        try folder.write("Lib/A/Clean (2)/Clean - A.kfx", data: Data("CONT".utf8) + Data([0, 0]))
        try folder.write("Lib/A/Unknown (3)/Unknown - A.kfx", data: Data("whatever".utf8))

        let result = try IndexRebuilder(makeHasher: hasher()).rebuild(library)
        let byTitle = Dictionary(uniqueKeysWithValues: result.entries.map { ($0.book.title, $0) })

        let protectedFormat = try #require(byTitle["Protected"]?.formats.first)
        #expect(protectedFormat.drm == .kfx)
        #expect(protectedFormat.drmExamined)

        let cleanFormat = try #require(byTitle["Clean"]?.formats.first)
        #expect(cleanFormat.drm == nil)
        #expect(cleanFormat.drmExamined)

        let unknownFormat = try #require(byTitle["Unknown"]?.formats.first)
        #expect(unknownFormat.drm == nil)
        #expect(!unknownFormat.drmExamined)
    }

    /// The badge is a fact about the bytes, not a note somebody once made — so
    /// a file that stops being protected stops being badged.
    @Test("a file whose protection is gone stops being badged on the next rebuild")
    func badgeFollowsTheBytes() async throws {
        let temporary = try TemporaryFolder()
        let (library, _) = try Library.create(at: try temporary.folder("Lib"))
        let book = Book(title: "Protected", authors: ["A Publisher"])
        let data = SyntheticEPUB.withAdobeDRM(book: book).data()
        let url = try temporary.write("source/p.epub", data: data)
        let read = BookFileReader.read(url: url, format: .epub)

        let plan = ImportPlanner.plan(candidates: [
            ImportCandidate(
                source: url, byteSize: Int64(data.count), format: .epub,
                sha256: try FileDigest.sha256(of: url, makeHasher: hasher()),
                book: read.book, cover: read.cover.map { _ in .bookFile }, drm: read.drm)
        ])
        let outcome = try await ImportRunner(makeHasher: hasher())
            .run(.init(library: library, plan: plan, sourceDescription: "test"))
        #expect(outcome.entries.first?.formats.first?.drm == .adobeADEPT)

        // Replace the file in the library with the same book, unprotected.
        // (Shelf itself never writes a book file — this is the test standing in
        // for whatever the user did outside it.)
        let entry = try #require(outcome.entries.first)
        let inLibrary = library.root
            .appendingPathComponent(entry.folder)
            .appendingPathComponent(try #require(entry.formats.first).fileName)
        try SyntheticEPUB(book: book).data().write(to: inLibrary)

        let rebuilt = try IndexRebuilder(makeHasher: hasher()).rebuild(library)
        #expect(rebuilt.entries.first?.formats.first?.drm == nil)
    }
}
