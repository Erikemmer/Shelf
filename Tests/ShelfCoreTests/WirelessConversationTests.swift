import Foundation
import Testing

@testable import ShelfCore

/// What Shelf may believe about a reader on the other end of a Wi-Fi
/// connection: nothing it has not read back.
@Suite("Talking to KOReader")
struct WirelessConversationTests {

    private struct Shelf {
        var plan: TransferPlan
        var entries: [UUID: LibraryEntry]
    }

    private func conversation(with device: FakeKOReader, timeout: Duration = .seconds(20)) -> WirelessConversation {
        WirelessConversation(transport: device, timeout: timeout)
    }

    /// Books with real files, longer than one chunk so that sending is a loop.
    private func shelf(_ folder: TemporaryFolder, titles: [String], bytes: Int = 150_000) throws -> Shelf {
        var operations: [TransferOperation] = []
        var entries: [UUID: LibraryEntry] = [:]
        for (index, title) in titles.enumerated() {
            let data = Data((0..<bytes).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ index) })
            let source = folder.url.appendingPathComponent("\(title).epub")
            try data.write(to: source)
            let book = Book(title: title, authors: ["An Author"])
            entries[book.id] = LibraryEntry(book: book, number: index + 1, folder: title, formats: [])
            operations.append(
                TransferOperation(
                    bookID: book.id, title: title, author: "An Author", format: .epub, source: source,
                    destinationPath: "\(title).epub", byteSize: Int64(bytes), sourceDigest: "index says so"))
        }
        return Shelf(plan: TransferPlan(operations: operations), entries: entries)
    }

    private func send(
        _ shelf: Shelf, over conversation: WirelessConversation, existing: Set<String> = [],
        replacing: Set<String> = []
    ) async -> WirelessConversation.SendOutcome {
        await conversation.send(
            shelf.plan, entries: shelf.entries, existing: existing, replacing: replacing,
            makeHasher: { PortableSHA256Hasher() })
    }

    // MARK: Handshake

    @Test("the handshake brings back the name, the room and every book")
    func handshake() async throws {
        let device = FakeKOReader(files: ["A.epub": Data([1]), "B/C.epub": Data([2])])
        let greeting = try await conversation(with: device).handshake()
        #expect(greeting.deviceName == "KOReader (KindlePaperWhite5)")
        #expect(greeting.freeBytes == 1_000_000)
        #expect(greeting.records.map(\.lpath) == ["A.epub", "B/C.epub"])
    }

    /// `reserveCapacity(-1)` and `0..<(-1)` both end the process.
    @Test("a book count no reader has is refused", arguments: [-1, 2_000_000_000])
    func implausibleBookCount(count: Int) async {
        let device = FakeKOReader(faults: [.claimsBookCount(count)])
        await #expect(throws: WirelessFailure.implausibleBookCount(count)) {
            _ = try await conversation(with: device).handshake()
        }
        #expect(device.wasClosed)
    }

    @Test("a device that never answers does not hold the connection for ever")
    func silentDevice() async {
        let device = FakeKOReader(faults: [.goesSilent])
        await #expect(throws: WirelessFailure.timedOut) {
            _ = try await conversation(with: device, timeout: .milliseconds(50)).handshake()
        }
        #expect(device.wasClosed)
    }

    @Test("a sleeping device is given up on in the time allowed, not in the usual one")
    func impatientPing() async {
        let device = FakeKOReader(faults: [.goesSilent])
        let started = ContinuousClock.now
        await #expect(throws: WirelessFailure.timedOut) {
            try await conversation(with: device, timeout: .seconds(600)).ping(within: .milliseconds(50))
        }
        #expect(ContinuousClock.now - started < .seconds(60))
    }

    @Test("a device name is one short line, whatever the device sends")
    func deviceNameIsTamed() async throws {
        let device = FakeKOReader(deviceName: String(repeating: "x", count: 5000) + #"\nsecond line"#)
        let name = try await conversation(with: device).handshake().deviceName
        #expect(name.count == WirelessLimits.maxDeviceNameLength)
        #expect(!name.contains("\n"))
    }

    /// Combining marks: one character, however many bytes.
    @Test("a device name is short in bytes too")
    func deviceNameBytes() async throws {
        let device = FakeKOReader(deviceName: "e" + String(repeating: "\u{0301}", count: 100_000))
        let name = try await conversation(with: device).handshake().deviceName
        #expect(name.unicodeScalars.first == "e")
        #expect(name.utf8.count <= WirelessLimits.maxDeviceNameBytes)
    }

    /// Every message is within its limit; it is the sum that filled the memory,
    /// and all of it before anybody had said yes.
    @Test("a book list that is too long ends the connection")
    func listTooLong() async {
        let half = WirelessLimits.maxFrameBytes / 2
        let device = FakeKOReader(faults: [.padsTheList(books: 2 * WirelessLimits.maxListBytes / half, bytes: half)])
        await #expect(throws: WirelessFailure.listTooLong) {
            _ = try await conversation(with: device).handshake()
        }
        #expect(device.wasClosed)
    }

    @Test("a path no file system has is left out of the list")
    func pathTooLong() async throws {
        let long = String(repeating: "a", count: WirelessLimits.maxPathBytes) + ".epub"
        let device = FakeKOReader(files: ["Fine.epub": Data([1]), long: Data([2])])
        #expect(try await conversation(with: device).handshake().records.map(\.lpath) == ["Fine.epub"])
    }

    /// Each answer in time and all of them together not: nobody else could
    /// connect meanwhile.
    @Test("a device that is slow with every answer does not hold up the greeting for ever")
    func slowGreeting() async {
        let device = FakeKOReader(faults: [.takesItsTime(.milliseconds(40))])
        await #expect(throws: WirelessFailure.timedOut) {
            _ = try await conversation(with: device).handshake(within: .milliseconds(100))
        }
        #expect(device.wasClosed)
    }

    // MARK: Sending

    @Test("a book counts as sent once it has been read back and its digest agrees")
    func verifiedSend() async throws {
        let folder = try TemporaryFolder()
        let shelf = try shelf(folder, titles: ["One", "Two"])
        let device = FakeKOReader()
        let outcome = await send(shelf, over: conversation(with: device))

        #expect(outcome.report.sent.map(\.title) == ["One", "Two"])
        #expect(outcome.report.failures.isEmpty)
        #expect(outcome.report.copiedBytes == 300_000)
        #expect(outcome.records.map(\.lpath) == ["One.epub", "Two.epub"])
        let original = try Data(contentsOf: shelf.plan.operations[1].source)
        #expect(device.files["Two.epub"] == original)
        // Twice per book: is the name free, and what arrived.
        #expect(device.requests.filter { $0 == .getBookFileSegment }.count == 4)
        #expect(outcome.records[1].sha256 == PortableSHA256Hasher.digest(of: original))
    }

    @Test(
        "a book that arrived damaged is a failure, and the damaged copy is taken away again",
        arguments: [FakeKOReader.Fault.corruptsFiles, .truncatesFiles(to: 9000), .truncatesFiles(to: 0)])
    func damagedOnArrival(fault: FakeKOReader.Fault) async throws {
        let folder = try TemporaryFolder()
        let shelf = try shelf(folder, titles: ["One"])
        let device = FakeKOReader(faults: [fault])
        let outcome = await send(shelf, over: conversation(with: device))

        #expect(outcome.report.sent.isEmpty)
        #expect(outcome.report.copiedBytes == 0)
        #expect(outcome.report.failures.map(\.message) == [WirelessSendProblem.damagedAndRemoved.rawValue])
        #expect(outcome.records.isEmpty)
        #expect(device.files.isEmpty)
    }

    @Test("a damaged copy that cannot be taken away is said to be still there")
    func damagedCopyStays() async throws {
        let folder = try TemporaryFolder()
        let shelf = try shelf(folder, titles: ["One"])
        let device = FakeKOReader(faults: [.corruptsFiles, .keepsDeletedFiles])
        let outcome = await send(shelf, over: conversation(with: device))
        #expect(outcome.report.failures.map(\.message) == [WirelessSendProblem.damagedAndStillThere.rawValue])
    }

    @Test("a refusal is reported in the device's words and the next book still goes")
    func refusal() async throws {
        let folder = try TemporaryFolder()
        let shelf = try shelf(folder, titles: ["One", "Two"])
        let device = FakeKOReader(faults: [.refusesBooks("No space left on device")])
        let outcome = await send(shelf, over: conversation(with: device))
        #expect(outcome.report.failures.map(\.message) == Array(repeating: "No space left on device", count: 2))
        #expect(!device.wasClosed)
    }

    @Test("a connection lost half way keeps what was verified and names the rest")
    func connectionLost() async throws {
        let folder = try TemporaryFolder()
        let shelf = try shelf(folder, titles: ["One", "Two", "Three"])
        let device = FakeKOReader(faults: [.leavesAfter(books: 2)])
        let outcome = await send(shelf, over: conversation(with: device))
        #expect(outcome.report.sent.map(\.title) == ["One"])
        #expect(outcome.report.failures.map(\.title) == ["Two", "Three"])
        #expect(
            outcome.report.failures.map(\.message) == [
                WirelessSendProblem.connectionLost.rawValue, WirelessSendProblem.notAttempted.rawValue,
            ])
    }

    /// KOReader opens the destination for writing without looking, so whoever
    /// put that file there would lose it.
    @Test("somebody else's file of the same name is not written over")
    func nameTaken() async throws {
        let folder = try TemporaryFolder()
        let shelf = try shelf(folder, titles: ["One"])
        let device = FakeKOReader(files: ["one.epub": Data([9])])
        let refused = await send(shelf, over: conversation(with: device), existing: ["one.epub"])
        #expect(refused.report.failures.map(\.message) == [WirelessSendProblem.nameTaken.rawValue])
        #expect(device.files == ["one.epub": Data([9])])

        let update = await send(
            shelf, over: conversation(with: device), existing: ["One.epub"], replacing: ["One.epub"])
        #expect(update.report.sent.count == 1)
    }

    /// Copied over by cable, so KOReader does not list it, and it writes over
    /// it without asking.
    @Test("a file the device did not mention is not written over")
    func unlistedFile() async throws {
        let folder = try TemporaryFolder()
        let shelf = try shelf(folder, titles: ["One", "Two"])
        let foreign = Data(repeating: 9, count: 200_000)
        let device = FakeKOReader(files: ["One.epub": foreign], faults: [.hidesFiles])
        let talk = conversation(with: device)
        #expect(try await talk.handshake().records.isEmpty)

        let outcome = await send(shelf, over: talk)
        #expect(outcome.report.failures.map(\.message) == [WirelessSendProblem.nameTaken.rawValue])
        #expect(outcome.report.sent.map(\.title) == ["Two"])
        #expect(device.files["One.epub"] == foreign)
    }

    @Test("a book that is there already, byte for byte, counts without being sent again")
    func alreadyThere() async throws {
        let folder = try TemporaryFolder()
        let shelf = try shelf(folder, titles: ["One"])
        let book = try Data(contentsOf: shelf.plan.operations[0].source)
        let device = FakeKOReader(files: ["One.epub": book], faults: [.hidesFiles])
        let outcome = await send(shelf, over: conversation(with: device))
        #expect(outcome.report.sent.map(\.title) == ["One"])
        #expect(outcome.records.map(\.sha256) == [PortableSHA256Hasher.digest(of: book)])
        #expect(!device.requests.contains(.sendBook))
    }

    /// What a lost connection leaves: the first part of this very book. If it
    /// counted as somebody's file, the book could never be sent again.
    @Test("half a copy of the same book is replaced", arguments: [0, 1, 70_000])
    func halfACopy(bytes: Int) async throws {
        let folder = try TemporaryFolder()
        let shelf = try shelf(folder, titles: ["One"])
        let book = try Data(contentsOf: shelf.plan.operations[0].source)
        let device = FakeKOReader(files: ["One.epub": Data(book.prefix(bytes))], faults: [.hidesFiles])
        let outcome = await send(shelf, over: conversation(with: device))
        #expect(outcome.report.sent.map(\.title) == ["One"])
        #expect(device.files["One.epub"] == book)
    }

    @Test("looking at books says what is really in them, and leaves out what is gone")
    func lookingAtBooks() async throws {
        let device = FakeKOReader(files: ["A.epub": Data([1, 2, 3])])
        let talk = conversation(with: device)
        let found = try await talk.contents(of: ["A.epub", "Gone.epub"], makeHasher: { PortableSHA256Hasher() })
        #expect(
            found == ["A.epub": .init(byteSize: 3, sha256: PortableSHA256Hasher.digest(of: Data([1, 2, 3])))])
        #expect(try await talk.freeBytes() == 1_000_000)
    }

    /// Both were reported as sent, and one of them was gone.
    @Test("two books of one plan never land on one file, even when it was to be replaced")
    func oneNameOneBook() async throws {
        let folder = try TemporaryFolder()
        var shelf = try shelf(folder, titles: ["One", "Two"])
        shelf.plan.operations[1].destinationPath = "one.epub"
        let device = FakeKOReader()
        let outcome = await send(
            shelf, over: conversation(with: device), existing: ["One.epub"], replacing: ["One.epub", "one.epub"])
        #expect(outcome.report.sent.map(\.title) == ["One"])
        #expect(outcome.report.failures.map(\.message) == [WirelessSendProblem.nameTaken.rawValue])
        #expect(device.files.keys.sorted() == ["One.epub"])
    }

    /// After a SEND_BOOK of zero bytes KOReader waits for a byte that never
    /// comes and reads the next message as the book.
    @Test("an empty or missing source is refused before the device hears of it")
    func unreadableSource() async throws {
        let folder = try TemporaryFolder()
        let shelf = try shelf(folder, titles: ["Empty", "Gone", "Fine"])
        try Data().write(to: shelf.plan.operations[0].source)
        try FileManager.default.removeItem(at: shelf.plan.operations[1].source)
        let device = FakeKOReader()
        let outcome = await send(shelf, over: conversation(with: device))
        #expect(outcome.report.sent.map(\.title) == ["Fine"])
        #expect(outcome.report.failures.map(\.title) == ["Empty", "Gone"])
        #expect(device.requests.filter { $0 == .sendBook }.count == 1)
    }

    @Test("stopping is honoured between books and says how many are left")
    func cancelled() async throws {
        let folder = try TemporaryFolder()
        let shelf = try shelf(folder, titles: ["One", "Two"])
        let device = FakeKOReader()
        let talk = conversation(with: device)
        let task = Task { () -> WirelessConversation.SendOutcome in
            withUnsafeCurrentTask { $0?.cancel() }
            return await send(shelf, over: talk)
        }
        let outcome = await task.value
        #expect(outcome.report.sent.isEmpty)
        #expect(
            outcome.report.failures.map(\.message)
                == Array(
                    repeating: WirelessSendProblem.stopped.rawValue, count: 2))
        #expect(!device.wasClosed, "stopping between two books costs nobody the connection")
    }

    // MARK: Deleting

    /// KOReader answers N deletions with N + 1 frames. Reading one of them left
    /// the rest in the pipe, and every later answer belonged to the question
    /// before it.
    @Test("after a deletion the next answer belongs to the next question")
    func deletionKeepsStep() async throws {
        let device = FakeKOReader(files: ["A.epub": Data([1]), "B.epub": Data([2]), "C.epub": Data([3])])
        let talk = conversation(with: device)
        let outcome = try await talk.delete(["A.epub", "B.epub"])
        #expect(outcome.deleted == ["A.epub", "B.epub"])
        #expect(outcome.failed.isEmpty)
        #expect(try await talk.freeBytes() == 1_000_000)
        #expect(Array(device.files.keys) == ["C.epub"])
    }

    @Test("a file that is still there was not deleted, whatever the device said")
    func deletionIsChecked() async throws {
        let device = FakeKOReader(files: ["A.epub": Data(repeating: 7, count: 9000)], faults: [.keepsDeletedFiles])
        let talk = conversation(with: device)
        let outcome = try await talk.delete(["A.epub"])
        #expect(outcome.deleted.isEmpty)
        #expect(outcome.failed.keys.sorted() == ["A.epub"])
        #expect(try await talk.freeBytes() == 1_000_000)
    }

    // MARK: Taking turns

    @Test("questions asked at the same time each get their own answer")
    func takingTurns() async throws {
        let device = FakeKOReader(files: ["A.epub": Data(repeating: 7, count: 50_000)])
        let talk = conversation(with: device)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<20 {
                group.addTask { try await talk.ping() }
                group.addTask {
                    let free = try await talk.freeBytes()
                    #expect(free == 1_000_000)
                }
            }
            try await group.waitForAll()
        }
    }
}
