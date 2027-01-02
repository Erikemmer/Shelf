import Foundation

@testable import ShelfCore

/// KOReader's side of the Calibre wireless protocol, as `wireless.lua` and
/// `metadata.lua` behave on the wire — with the faults a real reader has.
///
/// Written from KOReader's source (read on 27 December 2026), including the
/// parts that look wrong: it says nothing after a book's bytes, it answers a
/// deletion with one frame more than there are books, and it reports a book as
/// deleted whether or not the file went.
final class FakeKOReader: WirelessTransport, @unchecked Sendable {

    enum Fault: Equatable {
        /// The card is full or failing: only the first bytes of a book arrive.
        case truncatesFiles(to: Int)
        /// Same length, other content.
        case corruptsFiles
        /// Answers SEND_BOOK with ERROR.
        case refusesBooks(String)
        /// Says a book is deleted and leaves the file where it is.
        case keepsDeletedFiles
        /// Never answers again.
        case goesSilent
        /// Hangs up after this many books have arrived.
        case leavesAfter(books: Int)
        /// Claims this many books and lists none.
        case claimsBookCount(Int)
        /// Lists this many books, each with this much around it.
        case padsTheList(books: Int, bytes: Int)
        /// Lists only what a server sent, as KOReader does: it reads its own
        /// list and not the card, so a file copied over by cable is missing.
        case hidesFiles
        /// Answers every question, and takes its time over each.
        case takesItsTime(Duration)
    }

    private struct Incoming {
        var lpath: String
        var remaining: Int
        var data = Data()
    }

    private let lock = NSLock()
    private var inbox = Data()
    private var outbox: [Data] = []
    private var waiter: CheckedContinuation<Data, any Error>?
    private var incoming: Incoming?
    private var isClosed = false
    private var storedFiles: [String: Data]
    private var received: [WirelessOpcode] = []
    private var booksReceived = 0

    let faults: [Fault]
    let deviceName: String

    init(files: [String: Data] = [:], faults: [Fault] = [], deviceName: String = "KOReader (KindlePaperWhite5)") {
        self.storedFiles = files
        self.faults = faults
        self.deviceName = deviceName
    }

    var files: [String: Data] { lock.withLock { storedFiles } }
    var requests: [WirelessOpcode] { lock.withLock { received } }
    var wasClosed: Bool { lock.withLock { isClosed } }

    // MARK: WirelessTransport

    func send(_ data: Data) async throws {
        try lock.withLock {
            guard !isClosed else { throw WirelessFailure.closed }
            inbox.append(data)
            try work()
        }
    }

    func receive() async throws -> Data {
        for case .takesItsTime(let pause) in faults { try await Task.sleep(for: pause) }
        return try await withCheckedThrowingContinuation { continuation in
            lock.withLock {
                if !outbox.isEmpty {
                    continuation.resume(returning: outbox.removeFirst())
                } else if isClosed {
                    continuation.resume(throwing: WirelessFailure.closed)
                } else {
                    waiter = continuation
                }
            }
        }
    }

    func close() { lock.withLock { hangUp() } }

    // MARK: The device

    private func hangUp() {
        isClosed = true
        waiter?.resume(throwing: WirelessFailure.closed)
        waiter = nil
    }

    private func say(_ data: Data) {
        if let waiting = waiter {
            waiter = nil
            waiting.resume(returning: data)
        } else {
            outbox.append(data)
        }
    }

    private func reply(_ opcode: WirelessOpcode, _ json: String = "{}") {
        say(WirelessFraming.encode(opcode: opcode, payloadData: Data(json.utf8)))
    }

    private func work() throws {
        while !inbox.isEmpty, !isClosed {
            if incoming != nil {
                takeBookBytes()
            } else {
                guard let frame = try WirelessFraming.decodeNext(from: &inbox) else { return }
                received.append(frame.opcode)
                if faults.contains(.goesSilent) { continue }
                let argument = try JSONSerialization.jsonObject(with: frame.payloadData) as? [String: Any] ?? [:]
                answer(frame.opcode, argument)
            }
        }
    }

    private func takeBookBytes() {
        guard var book = incoming else { return }
        let part = inbox.prefix(book.remaining)
        book.data.append(part)
        book.remaining -= part.count
        inbox.removeFirst(part.count)
        incoming = book
        guard book.remaining == 0 else { return }
        incoming = nil
        booksReceived += 1
        storedFiles[book.lpath] = afterFaults(book.data)
        if faults.contains(.leavesAfter(books: booksReceived)) { hangUp() }
    }

    private func afterFaults(_ data: Data) -> Data {
        var data = data
        for fault in faults {
            if case .truncatesFiles(let count) = fault { data = Data(data.prefix(count)) }
            if fault == .corruptsFiles { data[data.startIndex] ^= 0xFF }
        }
        return data
    }

    private func answer(_ opcode: WirelessOpcode, _ argument: [String: Any]) {
        switch opcode {
        case .getInitializationInfo:
            reply(.ok, #"{"appName":"KOReader","deviceName":"\#(deviceName)","versionOK":true}"#)
        case .getDeviceInformation:
            reply(.ok, #"{"device_info":{"device_store_uuid":"store-1","device_name":"KOReader"}}"#)
        case .freeSpace: reply(.ok, #"{"free_space_on_device":1000000}"#)
        case .getBookCount: listBooks()
        case .sendBook: acceptBook(argument)
        case .getBookFileSegment: sendBack(argument["lpath"] as? String ?? "")
        case .deleteBook: delete(argument["lpaths"] as? [String] ?? [])
        case .noop, .setLibraryInfo: reply(.ok)
        default: break  // KOReader has no handler: silence.
        }
    }

    private func listBooks() {
        for case .claimsBookCount(let count) in faults {
            return reply(.ok, #"{"willStream":true,"willScan":true,"count":\#(count)}"#)
        }
        if faults.contains(.hidesFiles) { return reply(.ok, #"{"willStream":true,"willScan":true,"count":0}"#) }
        for case .padsTheList(let books, let bytes) in faults {
            reply(.ok, #"{"willStream":true,"willScan":true,"count":\#(books)}"#)
            let padding = String(repeating: "x", count: bytes)
            for index in 0..<books {
                reply(.ok, #"{"priKey":\#(index),"lpath":"\#(index).epub","padding":"\#(padding)"}"#)
            }
            return
        }
        reply(.ok, #"{"willStream":true,"willScan":true,"count":\#(storedFiles.count)}"#)
        for (index, path) in storedFiles.keys.sorted().enumerated() {
            reply(.ok, #"{"priKey":\#(index + 1),"uuid":"none","lpath":"\#(path)"}"#)
        }
    }

    private func acceptBook(_ argument: [String: Any]) {
        for case .refusesBooks(let message) in faults {
            return reply(.error, #"{"message":"\#(message)"}"#)
        }
        incoming = Incoming(
            lpath: argument["lpath"] as? String ?? "", remaining: argument["length"] as? Int ?? 0)
        reply(.ok)
    }

    private func sendBack(_ path: String) {
        guard let data = storedFiles[path] else { return reply(.noop) }
        reply(.ok, #"{"fileLength":\#(data.count)}"#)
        for start in stride(from: 0, to: data.count, by: 4096) {
            say(Data(data.dropFirst(start).prefix(4096)))
        }
    }

    private func delete(_ paths: [String]) {
        reply(.ok)
        for path in paths {
            if !faults.contains(.keepsDeletedFiles) { storedFiles[path] = nil }
            reply(.ok, #"{"uuid":"none"}"#)
        }
    }
}

extension PortableSHA256Hasher {
    static func digest(of data: Data) -> String { FileDigest.sha256(of: data, makeHasher: factory) }
}
