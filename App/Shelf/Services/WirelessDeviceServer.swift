import Darwin
import Foundation
import Network
import ShelfCore

/// Listens for KOReader's "Connect to Calibre" wireless client over TCP (port 9090)
/// and answers UDP LAN discovery probes so KOReader finds Shelf automatically.
@MainActor
final class WirelessDeviceServer {

    struct ConnectedWirelessClient: Equatable {
        var device: ConnectedDevice
        var records: [WirelessBookRecord]
    }

    private(set) var isListening = false
    private(set) var listeningPort: UInt16 = WirelessDiscovery.defaultTCPPort
    private(set) var connectedClient: ConnectedWirelessClient?

    var onStateChanged: (() -> Void)?

    private var tcpListener: NWListener?
    private var udpSources: [DispatchSourceRead] = []
    private let udpQueue = DispatchQueue(label: "de.erikemmer.shelf.wireless-udp", qos: .utility)
    private var activeSession: WirelessSession?
    private var keepAliveTask: Task<Void, Never>?
    private var sessionCounter = 0

    func start() {
        guard tcpListener == nil else { return }
        startTCPListener(port: WirelessDiscovery.defaultTCPPort)
        startUDPListeners()
    }

    func stop() {
        keepAliveTask?.cancel()
        keepAliveTask = nil
        activeSession?.close(ejecting: false)
        activeSession = nil
        connectedClient = nil
        tcpListener?.cancel()
        tcpListener = nil
        for source in udpSources { source.cancel() }
        udpSources.removeAll()
        isListening = false
    }

    /// Best local IPv4 address for manual entry in KOReader if UDP broadcast is blocked.
    static func localIPv4Address() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var fallback: String?
        for ptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
            let flags = Int32(ptr.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
                let addr = ptr.pointee.ifa_addr,
                addr.pointee.sa_family == UInt8(AF_INET)
            else { continue }

            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                addr, socklen_t(addr.pointee.sa_len),
                &hostBuffer, socklen_t(hostBuffer.count),
                nil, 0, NI_NUMERICHOST)
            guard result == 0 else { continue }
            let ip = String(cString: hostBuffer)
            let name = String(cString: ptr.pointee.ifa_name)
            if name == "en0" { return ip }
            if fallback == nil { fallback = ip }
        }
        return fallback
    }

    // MARK: - Listeners

    private func startTCPListener(port: UInt16) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let listener = try? NWListener(using: params, on: nwPort) else { return }

        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch state {
                case .ready:
                    self.isListening = true
                    self.listeningPort = listener.port?.rawValue ?? port
                case .failed:
                    self.isListening = false
                default:
                    break
                }
            }
        }

        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor [weak self] in
                await self?.handleIncomingConnection(connection)
            }
        }

        listener.start(queue: .global(qos: .userInitiated))
        tcpListener = listener
    }

    private func startUDPListeners() {
        let host = Host.current().localizedName ?? WirelessPayloads.fallbackHostName
        let tcpPort = self.listeningPort
        for port in WirelessDiscovery.broadcastPorts {
            if let source = Self.makeUDPSource(port: port, host: host, tcpPort: tcpPort, queue: udpQueue) {
                udpSources.append(source)
            }
        }
    }

    /// `nonisolated` on purpose: `DispatchSource` event and cancel handlers run on
    /// `queue`, never on the main actor. Creating them inside a `@MainActor` method
    /// makes Swift 6 inherit main-actor isolation on the closures and trip
    /// `_dispatch_assert_queue_fail` when the source fires or cancels.
    private nonisolated static func makeUDPSource(
        port: UInt16, host: String, tcpPort: UInt16, queue: DispatchQueue
    ) -> DispatchSourceRead? {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }

        var yes: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.fcntl(fd, F_SETFL, O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)

        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            Darwin.close(fd)
            return nil
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler {
            var buffer = [UInt8](repeating: 0, count: 1024)
            var senderAddr = sockaddr_storage()
            var senderLen = socklen_t(MemoryLayout<sockaddr_storage>.size)

            let received = withUnsafeMutablePointer(to: &senderAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.recvfrom(fd, &buffer, buffer.count, 0, sockPtr, &senderLen)
                }
            }
            guard received > 0 else { return }

            let text = String(decoding: buffer[0..<received], as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.lowercased().hasPrefix("hello") else { return }

            let reply = WirelessDiscovery.replyData(hostname: host, tcpPort: tcpPort)
            reply.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                withUnsafePointer(to: &senderAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        _ = Darwin.sendto(fd, base, reply.count, 0, sockPtr, senderLen)
                    }
                }
            }
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        source.resume()
        return source
    }

    // MARK: - Session & Handshake

    private func handleIncomingConnection(_ connection: NWConnection) async {
        // Replace any previous stale session cleanly.
        keepAliveTask?.cancel()
        keepAliveTask = nil
        activeSession?.close(ejecting: false)
        activeSession = nil
        connectedClient = nil

        sessionCounter += 1
        let sessionID = "koreader-\(sessionCounter)"
        let session = WirelessSession(connection: connection)
        activeSession = session
        session.start()

        do {
            let initReq = WirelessPayloads.InitRequest(
                libraryName: "Shelf",
                libraryUUID: "shelf-library")
            let initReply = try await session.request(opcode: .getInitializationInfo, payload: initReq)
            let initInfo = try? JSONDecoder().decode(WirelessPayloads.InitResponse.self, from: initReply.payloadData)
            let deviceName =
                initInfo?.deviceName?.trimmingCharacters(in: .whitespacesAndNewlines)
                .nilIfEmpty ?? WirelessPayloads.fallbackDeviceName

            _ = try await session.request(opcode: .getDeviceInformation)

            let freeReply = try await session.request(opcode: .freeSpace)
            let freeInfo = try? JSONDecoder().decode(
                WirelessPayloads.FreeSpaceResponse.self, from: freeReply.payloadData)
            let freeBytes = freeInfo?.freeSpaceOnDevice

            let countReply = try await session.request(opcode: .getBookCount)
            let countInfo = try? JSONDecoder().decode(
                WirelessPayloads.BookCountResponse.self, from: countReply.payloadData)
            let count = countInfo?.count ?? 0

            var records: [WirelessBookRecord] = []
            records.reserveCapacity(count)
            let dateFormatter = ISO8601DateFormatter()
            for _ in 0..<count {
                let frame = try await session.nextFrame()
                if let bookID = try? JSONDecoder().decode(WirelessPayloads.BookIDResponse.self, from: frame.payloadData)
                {
                    let parsedUUID = bookID.uuid.flatMap(UUID.init(uuidString:))
                    let modDate = bookID.lastModified.flatMap { dateFormatter.date(from: $0) }
                    records.append(
                        WirelessBookRecord(
                            priKey: bookID.priKey,
                            lpath: bookID.lpath,
                            uuid: parsedUUID,
                            lastModified: modDate))
                }
            }

            _ = try await session.request(
                opcode: .setLibraryInfo,
                payload: WirelessPayloads.SetLibraryInfoRequest())

            let volume = MountedVolume(
                url: URL(string: "koreader://\(sessionID)")!,
                name: deviceName,
                freeBytes: freeBytes,
                totalBytes: nil,
                isRemovable: true,
                fileSystem: nil)
            let device = ConnectedDevice(volume: volume, profile: .koreaderWireless, wasChosenByHand: false)
            connectedClient = ConnectedWirelessClient(device: device, records: records)
            onStateChanged?()

            startKeepAlive(for: session, sessionID: sessionID)
        } catch {
            if activeSession === session {
                activeSession = nil
                connectedClient = nil
                onStateChanged?()
            }
            session.close(ejecting: false)
        }
    }

    private func startKeepAlive(for session: WirelessSession, sessionID: String) {
        keepAliveTask?.cancel()
        keepAliveTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(25))
                guard !Task.isCancelled, let self, self.activeSession === session else { return }
                do {
                    _ = try await session.request(opcode: .noop)
                } catch {
                    if self.activeSession === session {
                        self.activeSession = nil
                        self.connectedClient = nil
                        self.onStateChanged?()
                    }
                    session.close(ejecting: false)
                    return
                }
            }
        }
    }

    // MARK: - Device Actions

    func disconnect() {
        keepAliveTask?.cancel()
        keepAliveTask = nil
        activeSession?.close(ejecting: true)
        activeSession = nil
        connectedClient = nil
        onStateChanged?()
    }

    func sendBooks(
        _ plan: TransferPlan,
        entriesByID: [UUID: LibraryEntry],
        progress: @Sendable (TransferRunner.Progress) -> Void
    ) async throws -> TransferReport {
        guard let session = activeSession, let client = connectedClient else {
            throw NSError(
                domain: NSCocoaErrorDomain, code: NSFileReadUnknownError,
                userInfo: [NSLocalizedDescriptionKey: Loc.string("No device is connected.")])
        }

        // Pause keep-alive while streaming book payloads.
        keepAliveTask?.cancel()
        defer {
            if activeSession === session {
                startKeepAlive(for: session, sessionID: client.device.id)
            }
        }

        let startedAt = Date()
        let operations = plan.operations
        let totalBytes = operations.reduce(Int64(0)) { $0 + $1.byteSize }
        var bytesDone: Int64 = 0
        var sent: [TransferReport.Sent] = []
        var failures: [TransferReport.Failure] = []
        var writtenRecords: [WirelessBookRecord] = []

        for (index, op) in operations.enumerated() {
            try Task.checkCancellation()
            guard let entry = entriesByID[op.bookID] else { continue }

            progress(
                TransferRunner.Progress(
                    filesDone: index, filesTotal: operations.count,
                    bytesDone: bytesDone, bytesTotal: totalBytes,
                    currentTitle: op.title))

            let fileData = try Data(contentsOf: op.source)
            let metadata = WirelessPayloads.BookMetadataRequest(
                entry: entry, lpath: op.destinationPath, size: Int64(fileData.count))
            let req = WirelessPayloads.SendBookRequest(
                lpath: op.destinationPath,
                length: Int64(fileData.count),
                thisBook: index,
                totalBooks: operations.count,
                metadata: metadata)

            let reply = try await session.request(opcode: .sendBook, payload: req)
            if reply.opcode == .error {
                let reason =
                    (try? JSONSerialization.jsonObject(with: reply.payloadData) as? [String: Any])?["message"]
                    as? String
                    ?? WirelessPayloads.fallbackRefusalMessage
                failures.append(TransferReport.Failure(title: op.title, path: op.destinationPath, message: reason))
                continue
            }

            try await session.sendRaw(fileData)
            bytesDone += Int64(fileData.count)
            sent.append(
                TransferReport.Sent(
                    title: op.title, author: op.author, format: op.format,
                    path: op.destinationPath, byteSize: Int64(fileData.count)))
            writtenRecords.append(
                WirelessBookRecord(
                    priKey: (connectedClient?.records.count ?? 0) + writtenRecords.count + 1,
                    lpath: op.destinationPath,
                    uuid: entry.id,
                    title: op.title,
                    authors: entry.book.authors,
                    byteSize: Int64(fileData.count),
                    lastModified: Date()))
        }

        progress(
            TransferRunner.Progress(
                filesDone: operations.count, filesTotal: operations.count,
                bytesDone: bytesDone, bytesTotal: totalBytes,
                currentTitle: ""))

        // Refresh free space and update tracked records.
        if let freeReply = try? await session.request(opcode: .freeSpace),
            let freeInfo = try? JSONDecoder().decode(
                WirelessPayloads.FreeSpaceResponse.self, from: freeReply.payloadData),
            var updated = connectedClient
        {
            updated.device.volume.freeBytes = freeInfo.freeSpaceOnDevice
            updated.records.append(contentsOf: writtenRecords)
            connectedClient = updated
            onStateChanged?()
        } else if var updated = connectedClient {
            updated.records.append(contentsOf: writtenRecords)
            connectedClient = updated
            onStateChanged?()
        }

        return TransferReport(
            deviceName: client.device.name,
            profileName: client.device.profile.name,
            startedAt: startedAt,
            duration: Date().timeIntervalSince(startedAt),
            sent: sent,
            skipped: plan.skipped,
            failures: failures,
            copiedBytes: bytesDone)
    }

    func deleteBooks(lpaths: [String]) async throws {
        guard let session = activeSession, !lpaths.isEmpty else { return }
        _ = try await session.request(opcode: .deleteBook, payload: WirelessPayloads.DeleteBookRequest(lpaths: lpaths))
        if var updated = connectedClient {
            let removed = Set(lpaths)
            updated.records.removeAll { removed.contains($0.lpath) }
            connectedClient = updated
            onStateChanged?()
        }
    }
}

// MARK: - Single TCP Session

private final class WirelessSession: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "de.erikemmer.shelf.wireless-session")
    private var buffer = Data()
    private var waiters: [CheckedContinuation<(opcode: WirelessOpcode, payloadData: Data), any Error>] = []
    private var isClosed = false

    init(connection: NWConnection) {
        self.connection = connection
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            if case .failed(let err) = state {
                self?.failAll(err)
            } else if case .cancelled = state {
                self?.failAll(CancellationError())
            }
        }
        connection.start(queue: queue)
        receiveLoop()
    }

    func request(opcode: WirelessOpcode) async throws -> (opcode: WirelessOpcode, payloadData: Data) {
        let frame = WirelessFraming.encode(opcode: opcode)
        try await sendRaw(frame)
        return try await nextFrame()
    }

    func request<T: Encodable>(
        opcode: WirelessOpcode, payload: T
    ) async throws -> (opcode: WirelessOpcode, payloadData: Data) {
        let frame = try WirelessFraming.encode(opcode: opcode, payload: payload)
        try await sendRaw(frame)
        return try await nextFrame()
    }

    func sendRaw(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            connection.send(
                content: data,
                completion: .contentProcessed { error in
                    if let error { cont.resume(throwing: error) } else { cont.resume() }
                })
        }
    }

    func nextFrame() async throws -> (opcode: WirelessOpcode, payloadData: Data) {
        try await withCheckedThrowingContinuation { cont in
            queue.async {
                if self.isClosed {
                    cont.resume(throwing: CancellationError())
                    return
                }
                do {
                    if let decoded = try WirelessFraming.decodeNext(from: &self.buffer) {
                        cont.resume(returning: decoded)
                        return
                    }
                    self.waiters.append(cont)
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    func close(ejecting: Bool) {
        queue.async {
            guard !self.isClosed else { return }
            self.isClosed = true
            if ejecting {
                let frame =
                    (try? WirelessFraming.encode(
                        opcode: .noop, payload: WirelessPayloads.EjectNoopRequest()))
                    ?? WirelessFraming.encode(opcode: .noop)
                self.connection.send(
                    content: frame,
                    completion: .contentProcessed { _ in
                        self.connection.cancel()
                    })
            } else {
                self.connection.cancel()
            }
            let pending = self.waiters
            self.waiters.removeAll()
            for waiter in pending { waiter.resume(throwing: CancellationError()) }
        }
    }

    private func receiveLoop() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                self.drainBuffer()
            }
            if let error {
                self.failAll(error)
                return
            }
            if isComplete {
                self.failAll(CancellationError())
                return
            }
            if !self.isClosed {
                self.receiveLoop()
            }
        }
    }

    private func drainBuffer() {
        while !waiters.isEmpty {
            do {
                guard let frame = try WirelessFraming.decodeNext(from: &buffer) else { break }
                let waiter = waiters.removeFirst()
                waiter.resume(returning: frame)
            } catch {
                let pending = waiters
                waiters.removeAll()
                for waiter in pending { waiter.resume(throwing: error) }
                break
            }
        }
    }

    private func failAll(_ error: any Error) {
        queue.async {
            self.isClosed = true
            let pending = self.waiters
            self.waiters.removeAll()
            for waiter in pending { waiter.resume(throwing: error) }
        }
    }
}

extension String {
    fileprivate var nilIfEmpty: String? { isEmpty ? nil : self }
}
