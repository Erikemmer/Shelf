import Foundation
import Testing

@testable import ShelfCore

/// What a card really holds beside books: folders with a book's name, links,
/// and what macOS and a failed copy leave behind.
@Suite("Devices: only real files, and nothing left behind")
struct USBDetailsTests {

    private func kobo(_ volume: URL) throws -> ConnectedDevice {
        ConnectedDevice(
            volume: MountedVolume(url: volume, name: "KOBOeReader"),
            profile: try #require(DeviceProfiles.profile(id: "kobo")))
    }

    private func file(_ path: String) -> DeviceFile { DeviceFile(path: path, format: .epub, byteSize: 1) }

    private func operation(_ title: String, from source: URL, to path: String? = nil) -> TransferOperation {
        TransferOperation(
            bookID: UUID(), title: title, author: "", format: .epub, source: source,
            destinationPath: path ?? "\(title).epub", byteSize: 3, sourceDigest: "")
    }

    private func send(
        _ operations: [TransferOperation], to device: ConnectedDevice,
        makeHasher: @escaping HasherFactory = PortableSHA256Hasher.factory,
        progress: @escaping @Sendable (TransferRunner.Progress) -> Void = { _ in }
    ) async throws -> TransferReport {
        try await TransferRunner(makeHasher: makeHasher).run(
            .init(device: device, plan: TransferPlan(operations: operations), manifest: DeviceManifest(deviceID: "")),
            progress: progress
        ).report
    }

    // MARK: Folders and links

    @Test("a folder and a link are not books, whatever they are called")
    func onlyFilesAreListed() throws {
        let temporary = try TemporaryFolder()
        let volume = try temporary.folder("volume")
        try temporary.write("volume/Emma.epub", text: "a book")
        try temporary.write("volume/Folder.epub/Inside.epub", text: "a book too")
        let elsewhere = try temporary.write("elsewhere.epub", text: "not on the card")
        try FileManager.default.createSymbolicLink(
            at: volume.appendingPathComponent("Link.epub"), withDestinationURL: elsewhere)
        #expect(try DeviceContents.list(on: kobo(volume)).map(\.path) == ["Emma.epub", "Folder.epub/Inside.epub"])
    }

    /// `removeItem` takes a folder with everything in it, and the question had
    /// named one file.
    @Test("a folder with a book's name is not deleted")
    func folderIsNotDeleted() throws {
        let temporary = try TemporaryFolder()
        let volume = try temporary.folder("volume")
        try temporary.write("volume/Folder.epub/Notes.txt", text: "mine")
        var manifest = DeviceManifest(deviceID: "")
        let outcome = DeviceDeletion.delete([file("Folder.epub")], fromVolume: volume, manifest: &manifest)
        #expect(outcome.failed == ["Folder.epub": DeviceDeletion.Refusal.notAFile.rawValue])
        #expect(temporary.exists("volume/Folder.epub/Notes.txt"))
    }

    @Test("a linked folder does not lead a deletion or a copy off the device")
    func linkedFolder() async throws {
        let temporary = try TemporaryFolder()
        let volume = try temporary.folder("volume")
        let outside = try temporary.folder("outside")
        try temporary.write("outside/Emma.epub", text: "abc")
        try FileManager.default.createSymbolicLink(
            at: volume.appendingPathComponent("books"), withDestinationURL: outside)

        var manifest = DeviceManifest(deviceID: "")
        let outcome = DeviceDeletion.delete([file("books/Emma.epub")], fromVolume: volume, manifest: &manifest)
        #expect(outcome.failed == ["books/Emma.epub": DeviceDeletion.Refusal.outsideTheDevice.rawValue])
        #expect(temporary.exists("outside/Emma.epub"))

        let copied = try temporary.write("Dune.epub", text: "abc")
        let report = try await send([operation("Dune", from: copied, to: "books/new/Dune.epub")], to: kobo(volume))
        #expect(report.failures.map(\.message) == [DeviceDeletion.Refusal.outsideTheDevice.rawValue])
        #expect(!temporary.exists("outside/new"))
    }

    /// The volume itself may be reached through a link: `/var` is one.
    @Test("a device that is itself reached through a link still works")
    func linkedVolume() async throws {
        let temporary = try TemporaryFolder()
        let volume = try temporary.folder("volume")
        let link = temporary.url.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: volume)
        let source = try temporary.write("Emma.epub", text: "abc")
        let report = try await send([operation("Emma", from: source, to: "new/Emma.epub")], to: kobo(link))
        #expect(report.failures.isEmpty)
        var manifest = DeviceManifest(deviceID: "")
        let outcome = DeviceDeletion.delete([file("new/Emma.epub")], fromVolume: link, manifest: &manifest)
        #expect(outcome.deleted == ["new/Emma.epub"])
    }

    #if canImport(Darwin)
        /// Foundation drops "/private" from a path that exists and keeps it on
        /// one that does not yet, so a new file looked like one outside.
        @Test("a device below /private takes new files")
        func privatePath() async throws {
            let temporary = try TemporaryFolder()
            let path = try temporary.folder("volume").resolvingSymlinksInPath().path
            let volume = URL(fileURLWithPath: path.hasPrefix("/private") ? path : "/private" + path)
            try #require(FileManager.default.fileExists(atPath: volume.path))
            let source = try temporary.write("Emma.epub", text: "abc")
            let report = try await send([operation("Emma", from: source)], to: kobo(volume))
            #expect(report.failures.isEmpty)
        }
    #endif

    // MARK: Leftovers

    /// It used to stay until the end of the run and take the room of the books
    /// that came after it.
    @Test("half a file is gone before the next book begins")
    func partialIsRemovedAtOnce() async throws {
        let temporary = try TemporaryFolder()
        let volume = try temporary.folder("volume")
        // Copied and verified, and then the name is too long to move it to.
        let tooLong = String(repeating: "x", count: 300) + ".epub"
        let fine = try temporary.write("Fine.epub", text: "abc")
        let seen = Seen()
        let report = try await send(
            [operation("Broken", from: fine, to: tooLong), operation("Fine", from: fine)], to: kobo(volume),
            progress: { progress in
                guard progress.filesDone == 1 else { return }
                seen.names = (try? FileManager.default.contentsOfDirectory(atPath: volume.path)) ?? ["?"]
            })
        #expect(report.failures.map(\.title) == ["Broken"])
        #expect(seen.names.filter { $0.hasSuffix(".part") || $0 == "?" } == [])
        #expect(temporary.exists("volume/Fine.epub"))
    }

    /// On FAT macOS writes a second file beside each new one, and some readers
    /// show it as a book that does not open.
    @Test("macOS's own second file beside a sent book is taken away, somebody else's is not")
    func companionFiles() async throws {
        let temporary = try TemporaryFolder()
        let volume = try temporary.folder("volume")
        let appleDouble = Data([0x00, 0x05, 0x16, 0x07, 0x00, 0x02, 0x00, 0x00])
        let source = try temporary.write("source.epub", text: "abc")
        try temporary.write("volume/._Old.epub", data: appleDouble)
        // Stands in for the kernel, which writes them while the copy runs.
        func sending(_ title: String, companion: Data) async throws {
            let hasher: HasherFactory = {
                try? companion.write(to: volume.appendingPathComponent("._\(title).epub"))
                return PortableSHA256Hasher()
            }
            let report = try await send([operation(title, from: source)], to: kobo(volume), makeHasher: hasher)
            #expect(report.failures.isEmpty)
        }
        try await sending("New", companion: appleDouble)
        try await sending("Old", companion: appleDouble)
        try await sending("Other", companion: Data("mine".utf8))
        #expect(!temporary.exists("volume/._New.epub"))
        #expect(temporary.exists("volume/._Old.epub"), "it was there before")
        #expect(temporary.exists("volume/._Other.epub"), "it is not one of macOS's")
    }

    private final class Seen: @unchecked Sendable { var names: [String] = [] }
}
