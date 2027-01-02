import Foundation
import Testing

@testable import ShelfCore

@Suite("Who may connect over Wi-Fi")
struct WirelessAdmissionTests {

    @Test("nothing listens until somebody turns it on")
    func offByDefault() {
        #expect(!WirelessAdmission.isEnabled(stored: nil))
        #expect(WirelessAdmission.isEnabled(stored: true))
        #expect(!WirelessAdmission.isEnabled(stored: false))
    }

    @Test("a second device never pushes the first one out")
    func oneAtATime() {
        func answer(_ connected: Bool, _ transferring: Bool, _ greeting: Bool) -> WirelessAdmission.Answer {
            WirelessAdmission.answer(
                isConnected: connected, isTransferring: transferring, isGreetingAnother: greeting)
        }
        #expect(answer(false, false, false) == .greet)
        #expect(answer(true, false, false) == .checkCurrentFirst)
        #expect(answer(true, true, false) == .refuse)
        #expect(answer(false, false, true) == .refuse)
    }

    @Test("a yes is for that device at that address")
    func allowing() {
        var admission = WirelessAdmission()
        let kindle = WirelessAdmission.Guest(name: "Kindle", address: "10.0.0.5")
        #expect(admission.standing(of: kindle) == .unknown)
        admission.allow(kindle)
        #expect(admission.standing(of: kindle) == .allowed)
        #expect(admission.standing(of: .init(name: "Kindle", address: "10.0.0.6")) == .unknown)
    }

    @Test("a device that was refused is not asked about again")
    func refusing() {
        var admission = WirelessAdmission()
        let stranger = WirelessAdmission.Guest(name: "Kindle", address: "10.0.0.9")
        admission.refuse(stranger)
        #expect(admission.standing(of: stranger) == .refused)
    }
}

@Suite("What a sync says it did")
struct DeviceSyncResultTests {

    private func upload(_ title: String, isUpdate: Bool = false) -> DeviceSyncPlan.Upload {
        DeviceSyncPlan.Upload(
            operation: TransferOperation(
                bookID: UUID(), title: title, author: "", format: .epub, source: URL(fileURLWithPath: "/x"),
                destinationPath: "\(title).epub", byteSize: 1, sourceDigest: "digest of \(title)"),
            isUpdate: isUpdate)
    }

    private func plan(_ uploads: [DeviceSyncPlan.Upload], removals: [DeviceFile] = []) -> DeviceSyncPlan {
        DeviceSyncPlan(
            savedDeviceName: "Kindle", targetDeviceName: "KOReader", uploads: uploads, unchangedCount: 0,
            removals: removals, unsendable: [])
    }

    /// It used to subtract every failure from the number of *new* books and
    /// call every update done.
    @Test("a failed update is not counted as updated, and not taken off the new books")
    func failedUpdate() {
        let new = upload("New")
        let update = upload("Update", isUpdate: true)
        let failure = TransferReport.Failure(title: "Update", path: "Update.epub", message: "damaged")
        let result = DeviceSyncResult(
            plan: plan([new, update]), sentPaths: ["New.epub"], failures: [failure], deletion: .init())
        #expect(result.sent == 1)
        #expect(result.updated == 0)
        #expect(result.failures == [failure])
        #expect(result.syncedDigests == [new.operation.bookID: "digest of New"])
    }

    @Test("a book nobody got round to is not remembered as synced")
    func neverAttempted() {
        let result = DeviceSyncResult(
            plan: plan([upload("One")]), sentPaths: [], failures: [], deletion: .init())
        #expect(result.syncedDigests.isEmpty)
        #expect(result.sent == 0)
    }

    @Test("only a file that is really gone counts as removed")
    func removals() {
        let kept = UUID()
        let gone = UUID()
        let files = [("Kept.epub", kept), ("Gone.epub", gone)].map {
            DeviceFile(path: $0.0, format: .epub, byteSize: 1, modifiedAt: Date(), bookID: $0.1, matchedBy: .manifest)
        }
        let result = DeviceSyncResult(
            plan: plan([], removals: files), sentPaths: [], failures: [],
            deletion: .init(deleted: ["Gone.epub"], failed: ["Kept.epub": "the device still has it"]))
        #expect(result.removed == 1)
        #expect(result.removedBookIDs == [gone])
        #expect(result.failures.map(\.path) == ["Kept.epub"])
    }
}
