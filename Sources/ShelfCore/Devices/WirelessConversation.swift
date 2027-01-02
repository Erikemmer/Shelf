import Foundation

/// The bytes under a conversation: a TCP connection in the app, a stand-in for
/// KOReader in the tests.
public protocol WirelessTransport: Sendable {
    func send(_ data: Data) async throws
    /// The next bytes, however many there are. Pulled rather than pushed, so a
    /// device can never make Shelf hold more than one read ahead.
    func receive() async throws -> Data
    /// Ends the connection. A `receive` that is waiting has to throw.
    func close()
}

/// What Shelf accepts from the network. Everything a device says arrives from
/// somebody else's machine and is checked before it is used.
public enum WirelessLimits {
    /// The largest message KOReader sends is one book's metadata, a few KB.
    public static let maxFrameBytes = 1 << 20
    public static let maxBooks = 100_000
    public static let maxDeviceNameLength = 80
    /// One character can carry any number of combining marks.
    static let maxDeviceNameBytes = 4 * maxDeviceNameLength
    /// The whole book list, which comes before anybody has said yes. A real one
    /// needs a few hundred bytes per book.
    static let maxListBytes = 32 << 20
    /// macOS and Linux stop at 1024 and 4096.
    static let maxPathBytes = 1024
    /// More than any book; a device that claims more is not sending a book.
    static let maxFileBytes: Int64 = 4 << 30
}

/// Why a conversation ended. After any of these the connection is closed: the
/// protocol numbers nothing, so once one answer is missing every later one
/// would be taken for the answer to a different question.
public enum WirelessFailure: Error, Equatable {
    case closed
    case timedOut
    case unexpectedReply
    case implausibleBookCount(Int)
    case listTooLong
}

/// Why one book was not sent. Raw values are the sentences the window shows.
public enum WirelessSendProblem: String, CaseIterable, Sendable {
    case nameTaken = "A file of that name is already on the device."
    case unreadableSource = "The book could not be read out of the library."
    case damagedAndRemoved = "The book arrived damaged. The damaged copy was removed from the device."
    case damagedAndStillThere = "The book arrived damaged, and the damaged copy is still on the device."
    case connectionLost =
        "The connection was lost while this book was being sent. An incomplete copy may be on the device."
    case notAttempted = "Not sent, because the connection was lost."
    case stopped = "Not sent, because the transfer was stopped."
}

/// One connection to KOReader, one question at a time.
///
/// The protocol is question and answer over a single stream with nothing to
/// tell one answer from another. So every exchange here has the stream to
/// itself (`exclusively`) and reads exactly as many frames as KOReader sends —
/// and one that fails half way closes the connection instead of carrying on.
///
/// **What the protocol gives for ADR 0002's "copy, verify, then trust":**
/// KOReader says nothing after a book's last byte and sends no checksum. It
/// does hand a file back on request, so that is the proof: every book is read
/// back whole and hashed before it counts as sent (ADR 0024).
public actor WirelessConversation {

    public struct Greeting: Equatable, Sendable {
        public var deviceName: String
        public var freeBytes: Int64?
        public var records: [WirelessBookRecord]
    }

    public struct SendOutcome: Equatable, Sendable {
        public var report: TransferReport
        /// The books that are verifiably on the device now.
        public var records: [WirelessBookRecord]
    }

    public struct FileContents: Equatable, Sendable {
        public var byteSize: Int64
        public var sha256: String
    }

    typealias Frame = (opcode: WirelessOpcode, payloadData: Data)

    private let transport: any WirelessTransport
    private var timeout: Duration
    private var buffer = Data()
    private var isClosed = false
    private var isBusy = false
    private var queue: [CheckedContinuation<Void, Never>] = []

    /// How much of a book is held in memory at once.
    static let chunkSize = 64 * 1024

    public init(transport: any WirelessTransport, timeout: Duration = .seconds(30)) {
        self.transport = transport
        self.timeout = timeout
    }

    // MARK: Questions

    /// Everything KOReader wants to hear before it calls itself connected. It
    /// allows one second between the first two messages, so nothing here may
    /// wait for a person.
    ///
    /// - Parameter limit: for all of it together. Each answer has a limit of its
    ///   own, but nobody else can connect until the last one is there.
    public func handshake(within limit: Duration = .seconds(60)) async throws -> Greeting {
        try await exclusively(within: limit) {
            let hello = try await ask(
                .getInitializationInfo,
                WirelessPayloads.InitRequest(libraryName: "Shelf", libraryUUID: "shelf-library"))
            let info = try? decode(WirelessPayloads.InitResponse.self, from: hello)
            _ = try await ask(.getDeviceInformation)
            let free = try await askFreeBytes()
            let records = try await askForBooks()
            _ = try await ask(.setLibraryInfo, WirelessPayloads.SetLibraryInfoRequest())
            return Greeting(
                deviceName: Self.tamed(info?.deviceName), freeBytes: free, records: records)
        }
    }

    /// Whether the device is still there. With a `limit`, a device that has
    /// not answered by then is given up on.
    public func ping(within limit: Duration? = nil) async throws {
        try await exclusively(within: limit ?? timeout) {
            let usual = timeout
            defer { timeout = usual }
            timeout = limit ?? usual
            _ = try await ask(.noop)
        }
    }

    public func freeBytes() async throws -> Int64? {
        try await exclusively { try await askFreeBytes() }
    }

    /// Deletes files on the device, and looks afterwards.
    ///
    /// KOReader answers "deleted" for every path it is given, including one it
    /// has never heard of. Asking for the file is the only way to know: it can
    /// hand back a file that is still there and says so when there is none.
    public func delete(_ paths: [String]) async throws -> DeviceDeletion.Outcome {
        guard !paths.isEmpty else { return DeviceDeletion.Outcome() }
        return try await exclusively {
            var outcome = DeviceDeletion.Outcome()
            for path in try await removeAndLook(paths) {
                outcome.failed[path] = "the device still has it"
            }
            outcome.deleted = paths.filter { outcome.failed[$0] == nil }
            return outcome
        }
    }

    /// Reads files back whole and says what is in them. A path without a file
    /// is left out; stopping leaves out the rest.
    public func contents(of paths: [String], makeHasher: HasherFactory) async throws -> [String: FileContents] {
        var found: [String: FileContents] = [:]
        for path in paths {
            if Task.isCancelled { break }
            // A turn for each file, so the keep-alive gets its own in between.
            found[path] = try await exclusively {
                let hasher = makeHasher()
                var length: Int64 = 0
                let isThere = try await readBack(path) {
                    hasher.update($0)
                    length += Int64($0.count)
                }
                if isThere { return FileContents(byteSize: length, sha256: hasher.finish()) }
                // Hanging up sounds the same as having no such file.
                _ = try await ask(.noop)
                return nil
            }
        }
        return found
    }

    /// Says goodbye, so KOReader closes its own side tidily, and hangs up.
    public func eject() async {
        try? await exclusively { _ = try await ask(.noop, WirelessPayloads.EjectNoopRequest()) }
        close()
    }

    public func close() {
        isClosed = true
        transport.close()
    }

    // MARK: Sending books

    /// Sends the plan book by book. Never throws: a connection that breaks
    /// after forty books must not take the forty verified ones with it.
    ///
    /// - Parameters:
    ///   - existing: every path the device reported. KOReader writes over a
    ///     file without asking, so Shelf has to know what is there. The list is
    ///     KOReader's own and not the card's, so a new name is asked about too.
    ///   - replacing: the paths of older copies this run is meant to replace.
    public func send(
        _ plan: TransferPlan, entries: [UUID: LibraryEntry], existing: Set<String>, replacing: Set<String>,
        makeHasher: HasherFactory, progress: @Sendable (TransferRunner.Progress) -> Void = { _ in }
    ) async -> SendOutcome {
        let started = Date()
        let reported = Set(existing.subtracting(replacing).map { $0.lowercased() })
        var written: Set<String> = []
        var sent: [TransferReport.Sent] = []
        var failures: [TransferReport.Failure] = []
        var records: [WirelessBookRecord] = []
        var bytesDone: Int64 = 0

        for (index, operation) in plan.operations.enumerated() {
            progress(
                .init(
                    filesDone: index, filesTotal: plan.fileCount, bytesDone: bytesDone, bytesTotal: plan.totalBytes,
                    currentTitle: operation.title))
            let name = operation.destinationPath.lowercased()
            let target: Target =
                written.contains(name)
                ? .writtenInThisRun
                : replacing.contains(operation.destinationPath)
                    ? .olderCopy : .new(isReported: reported.contains(name))
            let result = await sendOne(
                operation, entry: entries[operation.bookID], target: target, place: (index, plan.fileCount),
                makeHasher: makeHasher)
            bytesDone += operation.byteSize
            switch result {
            case .verified(let record):
                // From here on it is a book of this run, whatever it replaced.
                written.insert(name)
                records.append(record)
                sent.append(
                    .init(
                        title: operation.title, author: operation.author, format: operation.format,
                        path: operation.destinationPath, byteSize: record.byteSize))
            case .failed(let message):
                failures.append(
                    .init(title: operation.title, path: operation.destinationPath, message: message))
            }
        }

        let report = TransferReport(
            deviceName: "", profileName: "", startedAt: started, duration: Date().timeIntervalSince(started),
            sent: sent, skipped: plan.skipped, failures: failures,
            copiedBytes: sent.reduce(0) { $0 + $1.byteSize })
        return SendOutcome(report: report, records: records)
    }

    /// What Shelf knows about the name a book is to have.
    private enum Target: Equatable, Sendable {
        case new(isReported: Bool)
        /// The sync plan names it as an older copy of the same book.
        case olderCopy
        case writtenInThisRun
    }

    private enum BookResult: Sendable {
        case verified(WirelessBookRecord)
        case failed(String)

        static func problem(_ problem: WirelessSendProblem) -> BookResult { .failed(problem.rawValue) }
    }

    private func sendOne(
        _ operation: TransferOperation, entry: LibraryEntry?, target: Target, place: (index: Int, total: Int),
        makeHasher: HasherFactory
    ) async -> BookResult {
        // Only ever between two books: KOReader counts a book's bytes and
        // takes whatever comes next as more of them, so stopping inside one
        // would cost the connection and leave half a book.
        if isClosed { return .problem(.notAttempted) }
        if Task.isCancelled { return .problem(.stopped) }
        if target == .writtenInThisRun { return .problem(.nameTaken) }
        guard let entry, let source = BookSource(operation.source) else { return .problem(.unreadableSource) }
        do {
            return try await exclusively {
                if case .new(let isReported) = target {
                    let hasher = makeHasher()
                    switch try await occupant(of: operation.destinationPath, comparedTo: source, hasher: hasher) {
                    case .sameBook:
                        return .verified(
                            Self.record(of: operation, entry: entry, length: source.length, digest: hasher.finish()))
                    case .other: return .problem(.nameTaken)
                    // Reported under a name that differs in case only.
                    case .nobody where isReported: return .problem(.nameTaken)
                    case .nobody, .startOfTheBook: break
                    }
                }
                return try await sendAndLook(
                    source, operation: operation, entry: entry, place: place, makeHasher: makeHasher)
            }
        } catch {
            return .problem(.connectionLost)
        }
    }

    private enum Occupant {
        case nobody
        case sameBook
        /// The first part of this very book, or nothing at all: what a lost
        /// connection leaves. Writing over it loses nothing.
        case startOfTheBook
        case other
    }

    private func occupant(
        of path: String, comparedTo source: BookSource, hasher: any ContentHasher
    ) async throws -> Occupant {
        var length: Int64 = 0
        var agrees = true
        let isThere = try await readBack(path) { part in
            hasher.update(part)
            length += Int64(part.count)
            if agrees { agrees = (try? source.read(upTo: part.count)) == part }
        }
        try source.rewind()
        guard isThere else { return .nobody }
        guard agrees else { return .other }
        return length == source.length ? .sameBook : .startOfTheBook
    }

    private static func record(
        of operation: TransferOperation, entry: LibraryEntry, length: Int64, digest: String
    ) -> WirelessBookRecord {
        WirelessBookRecord(
            priKey: 0, lpath: operation.destinationPath, uuid: entry.id, title: operation.title,
            authors: entry.book.authors, byteSize: length, lastModified: Date(), sha256: digest)
    }

    private func sendAndLook(
        _ source: BookSource, operation: TransferOperation, entry: LibraryEntry,
        place: (index: Int, total: Int), makeHasher: HasherFactory
    ) async throws -> BookResult {
        let path = operation.destinationPath
        let request = WirelessPayloads.SendBookRequest(
            lpath: path, length: source.length, thisBook: place.index, totalBooks: place.total,
            metadata: .init(entry: entry, lpath: path, size: source.length))
        let answer = try await ask(.sendBook, request, allowing: [.ok, .error])
        if answer.opcode == .error {
            return .failed(Self.reason(in: answer) ?? WirelessPayloads.fallbackRefusalMessage)
        }

        let sentDigest = try await stream(source, into: makeHasher())
        let hasher = makeHasher()
        let isThere = try await readBack(path) { hasher.update($0) }
        if isThere, hasher.finish() == sentDigest {
            return .verified(
                Self.record(of: operation, entry: entry, length: source.length, digest: sentDigest))
        }
        // Shelf's own copy, written a moment ago and known to be wrong. Left
        // alone, the next connection would find the book by name and call it
        // up to date.
        let isStillThere = try await !removeAndLook([path]).isEmpty
        return .problem(isStillThere ? .damagedAndStillThere : .damagedAndRemoved)
    }

    /// Sends the file and returns the digest of what was sent. Throws — and so
    /// hangs up — when the file ends early, because KOReader is owed the rest.
    private func stream(_ source: BookSource, into hasher: any ContentHasher) async throws -> String {
        var remaining = source.length
        while remaining > 0 {
            let chunk = try source.read(upTo: Int(min(remaining, Int64(Self.chunkSize))))
            guard !chunk.isEmpty else { throw WirelessFailure.closed }
            hasher.update(chunk)
            try await push(chunk)
            remaining -= Int64(chunk.count)
        }
        return hasher.finish()
    }

    // MARK: Single exchanges, inside `exclusively`

    private func askFreeBytes() async throws -> Int64? {
        let answer = try await ask(.freeSpace)
        guard let free = try? decode(WirelessPayloads.FreeSpaceResponse.self, from: answer).freeSpaceOnDevice
        else { return nil }
        return max(0, free)
    }

    private func askForBooks() async throws -> [WirelessBookRecord] {
        let answer = try await ask(.getBookCount)
        let count = (try? decode(WirelessPayloads.BookCountResponse.self, from: answer))?.count ?? 0
        guard (0...WirelessLimits.maxBooks).contains(count) else {
            throw WirelessFailure.implausibleBookCount(count)
        }
        let dates = ISO8601DateFormatter()
        var records: [WirelessBookRecord] = []
        var bytes = 0
        for _ in 0..<count {
            let frame = try await nextFrame()
            // Each message has its own limit; without this one the sum had none.
            bytes += frame.payloadData.count
            guard bytes <= WirelessLimits.maxListBytes else { throw WirelessFailure.listTooLong }
            guard let book = try? decode(WirelessPayloads.BookIDResponse.self, from: frame),
                book.lpath.utf8.count <= WirelessLimits.maxPathBytes
            else { continue }
            records.append(
                WirelessBookRecord(
                    priKey: book.priKey, lpath: book.lpath, uuid: book.uuid.flatMap(UUID.init(uuidString:)),
                    lastModified: book.lastModified.flatMap { dates.date(from: $0) }))
        }
        return records
    }

    /// Asks for the paths to be deleted and returns those that are still there.
    private func removeAndLook(_ paths: [String]) async throws -> [String] {
        _ = try await ask(.deleteBook, WirelessPayloads.DeleteBookRequest(lpaths: paths))
        // One more frame per path, after the one that acknowledged the lot.
        for _ in paths { _ = try await nextFrame() }
        var remaining: [String] = []
        for path in paths where try await readBack(path, { _ in }) { remaining.append(path) }
        // A device that is hanging up says the same thing as one that has no
        // such file. If it still answers, it meant the latter.
        _ = try await ask(.noop)
        return remaining
    }

    /// Has the device send a file back. `false` when it has none.
    private func readBack(_ path: String, _ take: (Data) -> Void) async throws -> Bool {
        let answer = try await ask(
            .getBookFileSegment, WirelessPayloads.FileSegmentRequest(lpath: path), allowing: [.ok, .noop])
        if answer.opcode == .noop { return false }
        guard let length = (try? decode(WirelessPayloads.FileSegmentResponse.self, from: answer))?.fileLength,
            (0...WirelessLimits.maxFileBytes).contains(length)
        else { throw WirelessFailure.unexpectedReply }
        var remaining = length
        while remaining > 0 {
            if buffer.isEmpty { buffer = try await pull() }
            let part = buffer.prefix(Int(min(remaining, Int64(buffer.count))))
            take(Data(part))
            remaining -= Int64(part.count)
            buffer = Data(buffer.dropFirst(part.count))
        }
        return true
    }

    // MARK: Frames

    private func ask(_ opcode: WirelessOpcode, allowing: Set<WirelessOpcode> = [.ok]) async throws -> Frame {
        try await push(WirelessFraming.encode(opcode: opcode))
        return try await answer(allowing)
    }

    private func ask(
        _ opcode: WirelessOpcode, _ payload: some Encodable, allowing: Set<WirelessOpcode> = [.ok]
    ) async throws -> Frame {
        try await push(try WirelessFraming.encode(opcode: opcode, payload: payload))
        return try await answer(allowing)
    }

    /// A NOOP nobody asked for is KOReader saying it is leaving.
    private func answer(_ allowed: Set<WirelessOpcode>) async throws -> Frame {
        let frame = try await nextFrame()
        guard allowed.contains(frame.opcode) else { throw WirelessFailure.unexpectedReply }
        return frame
    }

    private func nextFrame() async throws -> Frame {
        while true {
            if let frame = try WirelessFraming.decodeNext(from: &buffer) { return frame }
            buffer.append(try await pull())
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from frame: Frame) throws -> T {
        try JSONDecoder().decode(type, from: frame.payloadData)
    }

    private static func reason(in frame: Frame) -> String? {
        let object = try? JSONSerialization.jsonObject(with: frame.payloadData) as? [String: Any]
        return (object?["message"] as? String).map { clipped(String($0.prefix(300)), toBytes: 1200) }
    }

    /// The name goes into the sidebar: one line, not too long.
    private static func tamed(_ name: String?) -> String {
        let line = (name ?? "").split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        let short = clipped(
            String(line.prefix(WirelessLimits.maxDeviceNameLength)), toBytes: WirelessLimits.maxDeviceNameBytes)
        return short.isEmpty ? WirelessPayloads.fallbackDeviceName : short
    }

    /// By scalar rather than by character, because one character may be the
    /// whole of what is too long.
    private static func clipped(_ text: String, toBytes limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        var result = String.UnicodeScalarView()
        var bytes = 0
        for scalar in text.unicodeScalars {
            bytes += UTF8.width(scalar)
            if bytes > limit { break }
            result.append(scalar)
        }
        return String(result)
    }

    // MARK: Bytes and turns

    private func push(_ data: Data) async throws {
        try await watched { try await self.transport.send(data) }
    }

    private func pull() async throws -> Data {
        let data = try await watched { try await self.transport.receive() }
        guard !data.isEmpty else { throw WirelessFailure.closed }
        return data
    }

    /// Hangs up when nothing moves for `timeout`. Closing is what ends the
    /// wait: a read on a socket cannot be cancelled any other way.
    private func watched<T: Sendable>(_ work: @Sendable () async throws -> T) async throws -> T {
        let deadline = ContinuousClock.now + timeout
        let watchdog = Task { [transport, timeout] in
            try await Task.sleep(for: timeout)
            transport.close()
        }
        defer { watchdog.cancel() }
        do {
            return try await work()
        } catch {
            throw ContinuousClock.now >= deadline ? WirelessFailure.timedOut : error
        }
    }

    /// Runs one exchange with the stream to itself, in the order asked. With a
    /// `limit`, the whole of it has to be over by then, not only each answer.
    private func exclusively<T: Sendable>(
        within limit: Duration? = nil, _ exchange: () async throws -> T
    ) async throws -> T {
        if isBusy {
            await withCheckedContinuation { queue.append($0) }
        } else {
            isBusy = true
        }
        defer {
            // The turn is handed over rather than given up, so nobody who asks
            // in between can jump the queue.
            if queue.isEmpty { isBusy = false } else { queue.removeFirst().resume() }
        }
        guard !isClosed else { throw WirelessFailure.closed }
        let end = limit.map { ContinuousClock.now + $0 }
        let watchdog = limit.map { limit in
            Task { [transport] in
                try await Task.sleep(for: limit)
                transport.close()
            }
        }
        defer { watchdog?.cancel() }
        do {
            return try await exchange()
        } catch {
            close()
            if let end, ContinuousClock.now >= end { throw WirelessFailure.timedOut }
            throw error
        }
    }
}

/// A book file open for reading, with the length that was announced for it.
private struct BookSource {
    let length: Int64
    private let handle: FileHandle

    /// `nil` for a file that is missing or **empty**: KOReader leaves its file
    /// mode only when a byte arrives, so after an empty book it would read the
    /// next message as that book's content.
    init?(_ url: URL) {
        guard let handle = try? FileHandle(forReadingFrom: url),
            let end = try? handle.seekToEnd(), end > 0,
            (try? handle.seek(toOffset: 0)) != nil
        else { return nil }
        self.handle = handle
        self.length = Int64(end)
    }

    func read(upTo count: Int) throws -> Data { try handle.read(upToCount: count) ?? Data() }
    func rewind() throws { try handle.seek(toOffset: 0) }
}
