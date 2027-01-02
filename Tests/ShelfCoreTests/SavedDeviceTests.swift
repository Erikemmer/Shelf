import Foundation
import ShelfCore
import Testing

@Suite("SavedDevice & Sidebar Customisation")
struct SavedDeviceTests {

    @Test("LibraryDescriptor round-trips savedDevices and hiddenSidebarSections")
    func descriptorRoundTrip() throws {
        let bookA = UUID()
        let bookB = UUID()
        let saved = SavedDevice(name: "Kindle", bookIDs: [bookA, bookB], removeUnselectedOnSync: true)
        let view = LibraryViewSettings(hiddenSidebarSections: ["Tags", "Publishers"])
        let desc = LibraryDescriptor(name: "eBooks", view: view, savedDevices: [saved])

        let data = try LibraryDescriptor.encoder.encode(desc)
        let decoded = try LibraryDescriptor.decoder.decode(LibraryDescriptor.self, from: data)

        #expect(decoded.view.hiddenSidebarSections == ["Tags", "Publishers"])
        #expect(decoded.savedDevices == [saved])
    }

    @Test("DeviceSyncPlanner detects new, updated, unchanged, and removable books")
    func syncPlanDiff() {
        let idNew = UUID()
        let idUpdated = UUID()
        let idSame = UUID()
        let idExtraOnDevice = UUID()

        func makeEntry(_ id: UUID, title: String, size: Int64, hash: String) -> LibraryEntry {
            LibraryEntry(
                book: Book(id: id, title: title, authors: ["J.K. Rowling"]),
                number: 1,
                folder: "Rowling, J.K/\(title) (1)",
                formats: [
                    BookFormat(
                        bookID: id,
                        format: .epub,
                        fileName: "\(title).epub",
                        byteSize: size,
                        sha256: hash)
                ])
        }

        let entries = [
            makeEntry(idNew, title: "Book 1", size: 1000, hash: "h1"),
            makeEntry(idUpdated, title: "Book 2", size: 2500, hash: "h2-new"),
            makeEntry(idSame, title: "Book 3", size: 3000, hash: "h3"),
            makeEntry(idExtraOnDevice, title: "Book 4", size: 4000, hash: "h4"),
        ]

        let filesOnDevice = [
            DeviceFile(path: "Book 2.epub", format: .epub, byteSize: 2000, modifiedAt: Date(), bookID: idUpdated),
            DeviceFile(path: "Book 3.epub", format: .epub, byteSize: 3000, modifiedAt: Date(), bookID: idSame),
            DeviceFile(path: "Book 4.epub", format: .epub, byteSize: 4000, modifiedAt: Date(), bookID: idExtraOnDevice),
        ]

        let device = ConnectedDevice(
            volume: MountedVolume(
                url: URL(string: "koreader://test")!,
                name: "KOReader",
                freeBytes: 1_000_000_000,
                totalBytes: nil,
                isRemovable: true,
                fileSystem: nil),
            profile: .koreaderWireless,
            wasChosenByHand: false)

        let manifest = DeviceManifest(deviceID: device.profile.id)
        let root = URL(fileURLWithPath: "/tmp/lib")

        // 1. Deletion disabled (default)
        let savedKeep = SavedDevice(
            name: "Kindle",
            bookIDs: [idNew, idUpdated, idSame],
            removeUnselectedOnSync: false,
            // Without it nobody knows whether Book 3 is the same (ADR 0024).
            syncedDigests: [idSame: "h3"])
        let planKeep = DeviceSyncPlanner.plan(
            savedDevice: savedKeep,
            entries: entries,
            libraryRoot: root,
            connectedDevice: device,
            filesOnDevice: filesOnDevice,
            manifest: manifest)

        #expect(planKeep.newUploads.count == 1)
        #expect(planKeep.newUploads.first?.operation.bookID == idNew)
        #expect(planKeep.updateUploads.count == 1)
        #expect(planKeep.updateUploads.first?.operation.bookID == idUpdated)
        #expect(planKeep.unchangedCount == 1)
        #expect(planKeep.removals.isEmpty)

        // 2. Deletion enabled
        var savedDelete = savedKeep
        savedDelete.removeUnselectedOnSync = true
        let planDelete = DeviceSyncPlanner.plan(
            savedDevice: savedDelete,
            entries: entries,
            libraryRoot: root,
            connectedDevice: device,
            filesOnDevice: filesOnDevice,
            manifest: manifest)

        #expect(planDelete.removals.count == 1)
        #expect(planDelete.removals.first?.bookID == idExtraOnDevice)
    }

    @Test("DeviceSyncPlanner detects wireless update via savedDevice.syncedDigests even when device byteSize is 0")
    func syncPlanWirelessDigestUpdate() {
        let bookID = UUID()
        let entry = LibraryEntry(
            book: Book(id: bookID, title: "Updated Book", authors: ["Author"]),
            number: 1,
            folder: "Author/Updated Book (1)",
            formats: [
                BookFormat(
                    bookID: bookID, format: .epub, fileName: "Updated Book.epub", byteSize: 5000, sha256: "new-hash")
            ])
        // KOReader wireless handshake reports byteSize = 0
        let onDevice = [
            DeviceFile(path: "Updated Book.epub", format: .epub, byteSize: 0, modifiedAt: Date(), bookID: bookID)
        ]
        let device = ConnectedDevice(
            volume: MountedVolume(
                url: URL(string: "koreader://test")!,
                name: "KOReader",
                freeBytes: 1_000_000_000,
                totalBytes: nil,
                isRemovable: true,
                fileSystem: nil),
            profile: .koreaderWireless,
            wasChosenByHand: false)
        let saved = SavedDevice(
            name: "Kindle",
            bookIDs: [bookID],
            removeUnselectedOnSync: false,
            syncedDigests: [bookID: "old-hash"])

        let plan = DeviceSyncPlanner.plan(
            savedDevice: saved,
            entries: [entry],
            libraryRoot: URL(fileURLWithPath: "/tmp/lib"),
            connectedDevice: device,
            filesOnDevice: onDevice,
            manifest: DeviceManifest(deviceID: device.profile.id))

        #expect(plan.updateUploads.count == 1)
        #expect(plan.unchangedCount == 0)
    }

    @Test("LibraryFilter matches savedDeviceBookIDs")
    func filterBySavedDevice() {
        let idA = UUID()
        let idB = UUID()
        let entryA = LibraryEntry(book: Book(id: idA, title: "A"), number: 1, folder: "A")
        let entryB = LibraryEntry(book: Book(id: idB, title: "B"), number: 2, folder: "B")

        let filter = LibraryFilter(savedDeviceID: UUID(), savedDeviceName: "Kindle")
        #expect(filter.isNarrowed)
        #expect(filter.title == "Kindle")
        #expect(filter.matches(entryA, savedDeviceBookIDs: [idA]))
        #expect(!filter.matches(entryB, savedDeviceBookIDs: [idA]))
    }
}
