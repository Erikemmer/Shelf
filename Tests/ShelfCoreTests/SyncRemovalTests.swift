import Foundation
import Testing

@testable import ShelfCore

/// What a sync may take off a device (ADR 0014, addendum of 28 December 2026).
@Suite("A sync deletes only what was named and ticked")
struct SyncRemovalTests {
    private let known = UUID()

    private func reader(_ name: String = "Kindle", volumeID: String? = nil) throws -> ConnectedDevice {
        guard let volumeID else {
            let url = try #require(URL(string: "koreader://koreader-1"))
            return ConnectedDevice(volume: MountedVolume(url: url, name: name), profile: .koreaderWireless)
        }
        return ConnectedDevice(
            volume: MountedVolume(url: URL(fileURLWithPath: "/Volumes/\(name)"), name: name, volumeID: volumeID),
            profile: try #require(DeviceProfiles.profile(id: "kobo")))
    }

    private func plan(
        on device: ConnectedDevice, lastSyncedWith key: String? = nil, removing: Bool = true
    )
        -> DeviceSyncPlan
    {
        var saved = SavedDevice(name: "Mine", removeUnselectedOnSync: removing)
        saved.deviceKey = key
        return DeviceSyncPlanner.plan(
            savedDevice: saved, entries: [], libraryRoot: URL(fileURLWithPath: "/library"), connectedDevice: device,
            filesOnDevice: [
                DeviceFile(path: "Emma.epub", format: .epub, byteSize: 1, bookID: known),
                DeviceFile(path: "Manual.pdf", format: .pdf, byteSize: 1),
            ], manifest: DeviceManifest(deviceID: ""))
    }

    @Test("a file Shelf cannot place is listed on its own and never deleted")
    func unknownFiles() throws {
        let plan = try plan(on: reader())
        #expect(plan.removals.map(\.path) == ["Emma.epub"])
        #expect(plan.unknownFiles.map(\.path) == ["Manual.pdf"])
        #expect(try self.plan(on: reader(), removing: false).unknownFiles.isEmpty)
    }

    @Test("without the tick everything else is done and nothing is deleted")
    func withoutTheTick() throws {
        let plan = try plan(on: reader())
        #expect(!plan.hasNothingToDo)
        #expect(plan.withoutRemovals.removals.isEmpty)
        #expect(plan.withoutRemovals.hasNothingToDo)
        #expect(plan.withoutRemovals.device == plan.device)
        #expect(plan.withoutRemovals.uploads == plan.uploads)
    }

    @Test("a selection that belongs to one reader deletes nothing on another")
    func otherReader() throws {
        let mine = try reader("KOBOeReader", volumeID: "A")
        let other = try reader("KOBOeReader", volumeID: "B")
        #expect(try !plan(on: mine, lastSyncedWith: mine.syncKey).isOtherDevice)
        #expect(try plan(on: mine, lastSyncedWith: mine.syncKey).removals.count == 1)
        let elsewhere = try plan(on: other, lastSyncedWith: mine.syncKey)
        #expect(elsewhere.isOtherDevice)
        #expect(elsewhere.removals.isEmpty)
        #expect(try reader("Kindle").syncKey != reader("Tolino").syncKey)
    }

    @Test("a library written before this has no device yet, and keeps the one it gets")
    func stored() throws {
        let old = Data(#"{"id":"\#(UUID().uuidString)","name":"Kindle"}"#.utf8)
        var saved = try JSONDecoder().decode(SavedDevice.self, from: old)
        #expect(saved.deviceKey == nil)
        saved.deviceKey = "x"
        #expect(try JSONDecoder().decode(SavedDevice.self, from: JSONEncoder().encode(saved)) == saved)
    }
}
