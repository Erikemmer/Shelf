import Foundation
import Testing

@testable import ShelfCore
@testable import ShelfFixtures

/// A book a crash left without its cover gets it back when the walk over the
/// book folders that already happens at open time passes it
/// (`CoverReplacement.scan`, ADR 0020 addendum).
///
/// The disposal is injected, as in `CoverReplacementTests`: there is no real
/// Trash on Linux, and `trashItem` fails inside the test runner anyway.
@Suite("Recovering stranded covers while the library is walked")
struct CoverRecoveryTests {

    private static func jpeg(_ filler: UInt8 = 0x11) -> Data {
        Data([0xFF, 0xD8, 0xFF] + Array(repeating: filler, count: 29))
    }

    private final class Bin: @unchecked Sendable {
        let folder: URL
        private(set) var taken: [String] = []
        init(in parent: URL) throws {
            folder = parent.appendingPathComponent("bin", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        var disposal: FolderDisposal {
            FolderDisposal { [self] url in
                let target = folder.appendingPathComponent(url.lastPathComponent)
                try FileManager.default.moveItem(at: url, to: target)
                taken.append(url.lastPathComponent)
                return target
            }
        }
    }

    /// A library root with one book folder and its entry.
    private func book(
        _ temporary: TemporaryFolder, _ relative: String = "Austen, Jane/Emma (1)",
        generation: Int = 1
    ) throws -> (root: URL, folder: URL, entry: LibraryEntry) {
        let root = try temporary.folder("Lib")
        let folder = root.appendingPathComponent(relative, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var book = Book(title: "Emma", authors: ["Jane Austen"])
        book.coverGeneration = generation
        return (root, folder, LibraryEntry(book: book, number: 1, folder: relative))
    }

    private func strand(_ name: String = "cover.jpg", in folder: URL, holder: String = "deadbeef") throws -> URL {
        let url = folder.appendingPathComponent("\(CoverReplacement.asidePrefix)\(holder)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        try Self.jpeg(0xAB).write(to: url.appendingPathComponent(name))
        return url
    }

    @Test("a folder a crash left without a cover has it back, and the grid will show it")
    func crashStateIsRestored() throws {
        let temporary = try TemporaryFolder()
        let (root, folder, entry) = try book(temporary)
        let holder = try strand(in: folder)
        let bin = try Bin(in: temporary.url)

        let scan = CoverReplacement.scan(root: root, entries: [entry], disposal: bin.disposal)

        #expect(scan.withCover == [entry.id])
        #expect(scan.restored == [entry.id])
        #expect(scan.leftBehind.isEmpty)
        #expect(try Data(contentsOf: folder.appendingPathComponent("cover.jpg")) == Self.jpeg(0xAB))
        #expect(!FileManager.default.fileExists(atPath: holder.path))
        #expect(bin.taken.isEmpty, "a restored picture is renamed, never trashed")
        // The OPF already carries the generation the crashed swap wrote, so the
        // cache key is unchanged and has never held a picture for it: the next
        // read misses and decodes the file that is actually there.
        #expect(CoverFile.booksWithACover(in: root, entries: [entry]) == [entry.id])
    }

    @Test("a folder with a cover and a holder is not looked at by the walk")
    func coveredFolderIsLeftAlone() throws {
        let temporary = try TemporaryFolder()
        let (root, folder, entry) = try book(temporary)
        try Self.jpeg(0x01).write(to: folder.appendingPathComponent("cover.jpg"))
        let holder = try strand("cover.png", in: folder)
        let bin = try Bin(in: temporary.url)

        let scan = CoverReplacement.scan(root: root, entries: [entry], disposal: bin.disposal)

        #expect(scan.withCover == [entry.id])
        #expect(scan.restored.isEmpty)
        #expect(FileManager.default.fileExists(atPath: holder.appendingPathComponent("cover.png").path))
        #expect(bin.taken.isEmpty)
    }

    @Test("with a cover present, recoverAsides offers each stranded picture to the Trash again")
    func coveredStateIsReoffered() throws {
        let temporary = try TemporaryFolder()
        let (_, folder, _) = try book(temporary)
        try Self.jpeg(0x01).write(to: folder.appendingPathComponent("cover.jpg"))
        let holder = try strand("cover.png", in: folder)
        let bin = try Bin(in: temporary.url)

        let remaining = CoverReplacement.recoverAsides(in: folder, disposal: bin.disposal)

        #expect(remaining.isEmpty)
        #expect(bin.taken == ["cover.png"])
        #expect(!FileManager.default.fileExists(atPath: holder.path))
        #expect(try Data(contentsOf: folder.appendingPathComponent("cover.jpg")) == Self.jpeg(0x01))
    }

    @Test("every picture in the holder goes back under its own name")
    func everyPictureGoesBack() throws {
        let temporary = try TemporaryFolder()
        let (root, folder, entry) = try book(temporary)
        let holder = try strand("cover.jpg", in: folder)
        try Self.jpeg(0xCD).write(to: holder.appendingPathComponent("cover.png"))

        let scan = CoverReplacement.scan(root: root, entries: [entry], disposal: .none)

        #expect(scan.restored == [entry.id])
        #expect(CoverFile.urls(in: folder).count == 2)
        #expect(scan.leftBehind.isEmpty)
    }

    /// Skipped as root (the Linux CI container): root ignores the permissions
    /// this failure is made with, so the picture would simply move back.
    @Test(
        "a picture that cannot be moved back stays in its holder and is reported",
        .enabled(if: geteuid() != 0, "root ignores the 0555 this test relies on"))
    func unmovablePictureIsReported() throws {
        let temporary = try TemporaryFolder()
        let (root, folder, entry) = try book(temporary)
        let holder = try strand("cover.jpg", in: folder)
        // A holder nobody may write to cannot give a file up.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: holder.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: holder.path)
        }

        let scan = CoverReplacement.scan(root: root, entries: [entry], disposal: .none)

        #expect(scan.withCover.isEmpty)
        #expect(scan.restored.isEmpty)
        #expect(scan.leftBehind[entry.folder]?.count == 1)
        #expect(FileManager.default.fileExists(atPath: holder.appendingPathComponent("cover.jpg").path))
    }

    @Test("with a cover present and the Trash still refusing, everything stays and is reported")
    func refusingTrashKeepsEverything() throws {
        let temporary = try TemporaryFolder()
        let (_, folder, _) = try book(temporary)
        try Self.jpeg(0x01).write(to: folder.appendingPathComponent("cover.jpg"))
        let holder = try strand("cover.png", in: folder)

        let remaining = CoverReplacement.recoverAsides(in: folder, disposal: .none)

        #expect(remaining.count == 1 && remaining[0].hasSuffix("/cover.png"))
        #expect(FileManager.default.fileExists(atPath: holder.appendingPathComponent("cover.png").path))
    }

    @Test("a folder with no leftovers is not touched, with or without a cover")
    func cleanFoldersAreUntouched() throws {
        let temporary = try TemporaryFolder()
        let (root, folder, entry) = try book(temporary)
        let before = try FileManager.default.contentsOfDirectory(atPath: folder.path)

        let none = CoverReplacement.scan(root: root, entries: [entry], disposal: .none)
        #expect(none.withCover.isEmpty && none.restored.isEmpty && none.leftBehind.isEmpty)

        try Self.jpeg().write(to: folder.appendingPathComponent("cover.jpg"))
        let some = CoverReplacement.scan(root: root, entries: [entry], disposal: .none)
        #expect(some.withCover == [entry.id] && some.restored.isEmpty)
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
                == (before + ["cover.jpg"]).sorted())
    }

    @Test("scan answers what booksWithACover answers when there is nothing to recover")
    func sameAnswerAsBefore() throws {
        let temporary = try TemporaryFolder()
        let (root, folder, entry) = try book(temporary)
        try Self.jpeg().write(to: folder.appendingPathComponent("cover.jpg"))
        let other = LibraryEntry(
            book: Book(title: "Persuasion", authors: ["Jane Austen"]), number: 2,
            folder: "Austen, Jane/Persuasion (2)")
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(other.folder), withIntermediateDirectories: true)
        let entries = [entry, other]
        #expect(
            CoverReplacement.scan(root: root, entries: entries, disposal: .none).withCover
                == CoverFile.booksWithACover(in: root, entries: entries))
    }
}
