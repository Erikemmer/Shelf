import Foundation
import Testing

@testable import ShelfCore

/// The right file, on the right device, under a name of its own — and never a
/// file of a library.
@Suite("Devices: the right file on the right device")
struct DeviceSafetyTests {

    // MARK: Fixtures

    private func entry(_ title: String, _ formats: [BookFileFormat], id: UUID = UUID()) -> LibraryEntry {
        LibraryEntry(
            book: Book(id: id, title: title, authors: ["An Author"]), number: 1, folder: "An Author/\(title) (1)",
            formats: formats.map {
                BookFormat(
                    bookID: id, format: $0, fileName: "\(title).\($0.fileExtension)", byteSize: 1_000,
                    sha256: "\(id)-\($0.rawValue)")
            })
    }

    private func reader(
        _ path: String = "koreader://koreader-1", name: String = "KOReader", volumeID: String? = nil,
        profile: DeviceProfile = .koreaderWireless
    ) throws -> ConnectedDevice {
        let url = path.contains("://") ? try #require(URL(string: path)) : URL(fileURLWithPath: path)
        return ConnectedDevice(volume: MountedVolume(url: url, name: name, volumeID: volumeID), profile: profile)
    }

    private func syncPlan(
        _ entries: [LibraryEntry], files: [DeviceFile], removing: Bool = false
    ) throws -> DeviceSyncPlan {
        DeviceSyncPlanner.plan(
            savedDevice: SavedDevice(
                name: "Kindle", bookIDs: entries.map(\.id), removeUnselectedOnSync: removing),
            entries: entries, libraryRoot: URL(fileURLWithPath: "/library"), connectedDevice: try reader(),
            filesOnDevice: files, manifest: DeviceManifest(deviceID: "koreader"))
    }

    // MARK: The device that was asked about

    /// Both readers call the file the same, so the paths fitted the wrong one.
    @Test("a deletion is for the device in the question, and for no other")
    func deletionTarget() throws {
        let asked = try reader("koreader://koreader-1", name: "Kindle")
        let other = try reader("koreader://koreader-2", name: "Kindle")
        let confirmation = DeviceDeletion.Confirmation(deviceName: asked.name, files: [], device: asked.identity)
        #expect(confirmation.device?.device(among: [other, asked]) == asked)
        #expect(confirmation.device?.device(among: [other]) == nil)
        #expect(DeviceDeletion.Confirmation(deviceName: "x", files: []).device == nil)
    }

    @Test("another card at the same path is another device")
    func sameMountPoint() throws {
        let first = try reader("/Volumes/KOBOeReader", volumeID: "A")
        let second = try reader("/Volumes/KOBOeReader", volumeID: "B")
        #expect(first.id == second.id)
        #expect(first.identity.device(among: [second]) == nil)
    }

    @Test("a plan made for one device is not run on another")
    func planKnowsItsDevice() async throws {
        let temporary = try TemporaryFolder()
        let kobo = try #require(DeviceProfiles.profile(id: "kobo"))
        let first = try reader(temporary.folder("first").path, profile: kobo)
        let second = try reader(temporary.folder("second").path, profile: kobo)
        let plan = TransferPlanner.plan(
            candidates: [TransferCandidate(entry: entry("Dune", [.epub]), folder: temporary.url)], device: first,
            fileExists: { _ in true })
        await #expect(throws: TransferRunner.Failure.otherDevice) {
            _ = try await TransferRunner(makeHasher: PortableSHA256Hasher.factory)
                .run(.init(device: second, plan: plan, manifest: DeviceManifest(deviceID: "kobo")))
        }
        #expect(try syncPlan([], files: []).device == reader().identity)
    }

    // MARK: One format never replaces another

    /// Held as EPUB and PDF here and as PDF there: the sync wrote the EPUB's
    /// bytes into the PDF.
    @Test("an update never writes one format into a file of another", arguments: [BookFileFormat.pdf, .azw3])
    func updateKeepsTheFormat(onDevice: BookFileFormat) throws {
        let book = entry("Dune", [.epub, onDevice])
        let file = DeviceFile(
            path: "An Author - Dune.\(onDevice.fileExtension)", format: onDevice, byteSize: 7, bookID: book.id)
        let plan = try syncPlan([book], files: [file])
        #expect(plan.uploads.isEmpty)
        #expect(plan.unchangedCount == 1)
    }

    /// A format this device cannot open is not the book being there.
    @Test("a book that is there only in a format the device cannot read is sent")
    func unreadableFormatDoesNotCount() throws {
        let book = entry("Dune", [.epub, .kfx])
        let file = DeviceFile(path: "An Author - Dune.kfx", format: .kfx, byteSize: 7, bookID: book.id)
        let plan = try syncPlan([book], files: [file])
        #expect(plan.newUploads.map(\.operation.destinationPath) == ["An Author - Dune.epub"])
        #expect(plan.updateUploads.isEmpty)
    }

    @Test("a file whose extension Shelf does not know is not taken for an EPUB")
    func unknownExtension() {
        let book = entry("Dune", [.epub])
        let files = WirelessDeviceMatching.matchedFiles(
            from: [
                WirelessBookRecord(priKey: 1, lpath: "Dune.fb2", uuid: book.id),
                WirelessBookRecord(priKey: 2, lpath: "Dune.epub", uuid: book.id),
            ], to: [book])
        #expect(files.map(\.path) == ["Dune.epub"])
    }

    // MARK: Not known is not the same

    private func manifest(_ records: [WirelessBookRecord], _ entries: [LibraryEntry]) -> DeviceManifest {
        WirelessDeviceMatching.manifest(
            for: WirelessDeviceMatching.matchedFiles(from: records, to: entries), records: records, entries: entries)
    }

    private func wirelessPlan(
        _ book: LibraryEntry, _ record: WirelessBookRecord, synced: [UUID: String] = [:]
    ) throws -> DeviceSyncPlan {
        DeviceSyncPlanner.plan(
            savedDevice: SavedDevice(name: "Kindle", bookIDs: [book.id], syncedDigests: synced), entries: [book],
            libraryRoot: URL(fileURLWithPath: "/library"), connectedDevice: try reader(),
            filesOnDevice: WirelessDeviceMatching.matchedFiles(from: [record], to: [book]),
            manifest: manifest([record], [book]))
    }

    /// Shelf filled in the library's own digest for a file it had only heard
    /// the name of, and then found the two alike.
    @Test("a wireless book nobody has looked into is not called unchanged")
    func unknownIsNotUnchanged() throws {
        let book = entry("Dune", [.epub])
        var record = WirelessBookRecord(priKey: 1, lpath: "Dune.epub", uuid: book.id)
        let unknown = try wirelessPlan(book, record)
        #expect(unknown.unchangedCount == 0)
        #expect(unknown.uploads.isEmpty, "not known to be different either")
        #expect(unknown.unchecked.map(\.path) == ["Dune.epub"])
        #expect(!unknown.isUpToDate)

        record.sha256 = book.formats[0].sha256
        #expect(try wirelessPlan(book, record).unchangedCount == 1)
        record.sha256 = "something else"
        #expect(try wirelessPlan(book, record).updateUploads.count == 1)
    }

    /// The device was looked into a minute ago; the note is from last week.
    @Test("what was read off the device beats what was remembered")
    func evidenceBeatsMemory() throws {
        let book = entry("Dune", [.epub])
        var record = WirelessBookRecord(priKey: 1, lpath: "Dune.epub", uuid: book.id)
        record.sha256 = book.formats[0].sha256
        #expect(try wirelessPlan(book, record, synced: [book.id: "old"]).unchangedCount == 1)
        record.sha256 = "old"
        let plan = try wirelessPlan(book, record, synced: [book.id: book.formats[0].sha256])
        #expect(plan.updateUploads.count == 1)
    }

    @Test("two digests nobody knows are not the same digest")
    func emptyDigests() throws {
        var book = entry("Dune", [.epub])
        let record = WirelessBookRecord(priKey: 1, lpath: "Dune.epub", uuid: book.id)
        book.formats[0].sha256 = ""
        let plan = TransferPlanner.plan(
            candidates: [TransferCandidate(entry: book, folder: URL(fileURLWithPath: "/x"))], device: try reader(),
            manifest: manifest([record], [book]), fileExists: { _ in true })
        #expect(plan.operations.count == 1)
        #expect(manifest([record], [book]).digests.isEmpty)
        #expect(try wirelessPlan(book, record, synced: [book.id: "x"]).unchecked.count == 1)
    }

    // MARK: Two books, two names

    @Test("two books that would be called the same get two names in a sync")
    func syncNamesAreUnique() throws {
        let plan = try syncPlan([entry("Dune", [.epub]), entry("Dune", [.epub])], files: [])
        #expect(
            plan.newUploads.map(\.operation.destinationPath) == [
                "An Author - Dune.epub", "An Author - Dune (2).epub",
            ])
    }

    /// The other edition is on the device already, under the name this one
    /// would get.
    @Test("a new book does not take the name of another book that is on the device")
    func syncAvoidsOtherBooks() throws {
        let first = entry("Dune", [.epub])
        let second = entry("Dune", [.epub])
        let file = DeviceFile(path: "an author - dune.epub", format: .epub, byteSize: 1_000, bookID: first.id)
        let plan = try syncPlan([second, first], files: [file])
        #expect(plan.newUploads.map(\.operation.destinationPath) == ["An Author - Dune (2).epub"])
        #expect(plan.unchecked == [file])
    }

    // MARK: What the manifest says, and what is there

    @Test("a book deleted on the reader can be sent again")
    func deletedOnTheReader() throws {
        let temporary = try TemporaryFolder()
        let volume = try temporary.folder("volume")
        let kobo = try reader(volume.path, profile: try #require(DeviceProfiles.profile(id: "kobo")))
        let book = entry("Dune", [.epub])
        let format = book.formats[0]
        var manifest = DeviceManifest(deviceID: "kobo")
        manifest.record(
            .init(
                path: "An Author - Dune.epub", bookID: book.id, title: "Dune", author: "An Author", format: .epub,
                byteSize: format.byteSize, sha256: format.sha256))

        func plan() -> TransferPlan {
            TransferPlanner.plan(
                candidates: [TransferCandidate(entry: book, folder: temporary.url)], device: kobo,
                manifest: manifest, fileExists: { _ in true },
                onDevice: .onVolume(volume, makeHasher: PortableSHA256Hasher.factory))
        }
        #expect(plan().operations.map(\.destinationPath) == ["An Author - Dune.epub"])

        let onCard = volume.appendingPathComponent("An Author - Dune.epub")
        try Data(repeating: 7, count: 1_000).write(to: onCard)
        #expect(plan().skipped.map(\.reason) == [.alreadyOnDevice])

        // Cut short by the card: that is not the book any more.
        try Data(repeating: 7, count: 10).write(to: onCard)
        #expect(plan().operations.count == 1)
    }

    // MARK: A library is not a reader's folder

    private func volumeWithLibrary(_ temporary: TemporaryFolder, marker: String) throws -> ConnectedDevice {
        let volume = try temporary.folder("volume")
        try temporary.write("volume/Lib/\(marker)", text: "{}")
        try temporary.write("volume/Lib/An Author/Dune (1)/Dune - An Author.epub", text: "the only copy")
        try temporary.write("volume/On The Reader.epub", text: "a copy")
        return try reader(volume.path, profile: try #require(DeviceProfiles.profile(id: "kobo")))
    }

    @Test(
        "books of a library on the volume are never listed, so never offered for deletion",
        arguments: [".shelf/library.json", "metadata.db"])
    func libraryIsNotListed(marker: String) throws {
        let temporary = try TemporaryFolder()
        let device = try volumeWithLibrary(temporary, marker: marker)
        #expect(DeviceContents.list(on: device).map(\.path) == ["On The Reader.epub"])
        #expect(temporary.exists("volume/Lib/\(marker)"))
    }

    @Test("the disk a library is on cannot be called a reader")
    func libraryDisk() throws {
        let temporary = try TemporaryFolder()
        let volume = try temporary.folder("volume")
        let library = try temporary.folder("volume/Books/Library")
        let stick = try temporary.folder("stick")
        #expect(DeviceDetection.isLibraryDisk(volume, openLibrary: library))
        #expect(!DeviceDetection.isLibraryDisk(stick, openLibrary: library))
        #expect(!DeviceDetection.isLibraryDisk(stick, openLibrary: nil))
        try temporary.write("stick/.shelf/library.json", text: "{}")
        #expect(DeviceDetection.isLibraryDisk(stick, openLibrary: nil))
    }

    @Test("a file inside a library is not deleted, whoever asks", arguments: [".shelf/library.json", "metadata.db"])
    func libraryIsNotDeleted(marker: String) throws {
        let temporary = try TemporaryFolder()
        let device = try volumeWithLibrary(temporary, marker: marker)
        let path = "Lib/An Author/Dune (1)/Dune - An Author.epub"
        var manifest = DeviceManifest(deviceID: "kobo")
        let outcome = DeviceDeletion.delete(
            [DeviceFile(path: path, format: .epub, byteSize: 1)], fromVolume: device.volume.url, manifest: &manifest)
        #expect(outcome.deleted.isEmpty)
        #expect(outcome.failed[path] != nil)
        #expect(temporary.exists("volume/\(path)"))
    }
}
