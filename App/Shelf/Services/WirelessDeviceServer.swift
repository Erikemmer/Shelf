import Darwin
import Foundation
import Network
import ShelfCore

/// Listens for KOReader's "Connect to Calibre" wireless client over TCP (port 9090)
/// and answers UDP LAN discovery probes so KOReader finds Shelf automatically.
///
/// Sockets and admission only. What is said on a connection, and what may be
/// believed of the answers, is `WirelessConversation` in the core; who may
/// connect is `WirelessAdmission` ([ADR 0024](../../../docs/adr/0024-a-wireless-reader-is-asked-in-and-read-back.md)).
@MainActor
final class WirelessDeviceServer {

    struct ConnectedWirelessClient: Equatable {
        var device: ConnectedDevice
        var records: [WirelessBookRecord]
    }

    enum State: Equatable {
        case off
        case starting
        case listening
        /// The port could not be opened, usually because Calibre has it.
        case failed
    }

    private(set) var state: State = .off
    /// The device in the sidebar: greeted *and* allowed.
    private(set) var connectedClient: ConnectedWirelessClient?
    /// A device that has introduced itself and waits for a yes.
    private(set) var waitingGuest: WirelessAdmission.Guest?

    var onStateChanged: (() -> Void)?

    private var tcpListener: NWListener?
    private var udpSources: [DispatchSourceRead] = []
    private let udpQueue = DispatchQueue(label: "de.erikemmer.shelf.wireless-udp", qos: .utility)

    private var admission = WirelessAdmission()
    private var conversation: WirelessConversation?
    private var waitingClient: ConnectedWirelessClient?
    private var keepAliveTask: Task<Void, Never>?
    private var isGreeting = false
    private var isTransferring = false
    private var sessionCounter = 0

    /// A device that is awake answers at once; KOReader itself gives up on a
    /// server that has said nothing for five seconds, so the wait for the old
    /// device has to be shorter than the new one's patience.
    private static let patienceWithCurrentDevice = Duration.seconds(3)
    private static let keepAliveInterval = Duration.seconds(25)

    func start() {
        guard tcpListener == nil else { return }
        startTCPListener(port: WirelessDiscovery.defaultTCPPort)
    }

    /// Forgets who was allowed and who was refused, too: turning it off and on
    /// again is the way to change an answer.
    func stop() {
        hangUp()
        admission = WirelessAdmission()
        stopListening()
        state = .off
    }

    private func stopListening() {
        tcpListener?.cancel()
        tcpListener = nil
        for source in udpSources { source.cancel() }
        udpSources.removeAll()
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
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        guard let nwPort = NWEndpoint.Port(rawValue: port),
            let listener = try? NWListener(using: parameters, on: nwPort)
        else {
            state = .failed
            return
        }
        state = .starting
        listener.stateUpdateHandler = { [weak self] newState in
            Task { @MainActor [weak self] in self?.listenerChanged(listener, to: newState) }
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor [weak self] in
                guard let self, self.tcpListener === listener else { return connection.cancel() }
                await self.admit(connection)
            }
        }
        listener.start(queue: .global(qos: .userInitiated))
        tcpListener = listener
    }

    private func listenerChanged(_ listener: NWListener, to newState: NWListener.State) {
        // A listener that was stopped still reports its own end.
        guard tcpListener === listener else { return }
        switch newState {
        case .ready:
            state = .listening
            // Not before: an answer to "is anybody there?" is a promise that
            // the port behind it is open.
            startUDPListeners()
        case .failed, .waiting:
            stopListening()
            state = .failed
        default:
            return
        }
        onStateChanged?()
    }

    private func startUDPListeners() {
        let host = Host.current().localizedName ?? WirelessPayloads.fallbackHostName
        let tcpPort = WirelessDiscovery.defaultTCPPort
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

    // MARK: - Admission

    /// Nobody new is asked about any more, see `WirelessAdmission`.
    var hasStoppedAsking: Bool { admission.hasStoppedAsking }

    private func admit(_ connection: NWConnection) async {
        guard admission.mayKnock(from: Self.address(of: connection)) else { return connection.cancel() }
        let answer = WirelessAdmission.answer(
            isConnected: conversation != nil, isTransferring: isTransferring, isGreetingAnother: isGreeting)
        guard answer != .refuse else { return connection.cancel() }
        isGreeting = true
        defer { isGreeting = false }

        if answer == .checkCurrentFirst, let current = conversation {
            let isAwake = (try? await current.ping(within: Self.patienceWithCurrentDevice)) != nil
            if isAwake { return connection.cancel() }
            if conversation === current { hangUp() }
        }
        await greet(connection)
    }

    private func greet(_ connection: NWConnection) async {
        let talk = WirelessConversation(transport: NetworkTransport(connection))
        conversation = talk
        guard let greeting = try? await talk.handshake(), conversation === talk else {
            await talk.close()
            if conversation === talk { hangUp() }
            onStateChanged?()
            return
        }
        sessionCounter += 1
        let client = Self.client(for: greeting, session: sessionCounter)
        let guest = WirelessAdmission.Guest(
            name: greeting.deviceName, address: Self.address(of: connection))
        switch admission.standing(of: guest) {
        case .refused:
            hangUp()
            return
        case .allowed:
            connectedClient = client
        case .unknown:
            waitingClient = client
            waitingGuest = guest
        }
        startKeepAlive(for: talk)
        onStateChanged?()
    }

    /// - Parameter guest: the one the question on the screen named.
    func allowGuest(_ guest: WirelessAdmission.Guest) {
        guard let client = waitingClient, admission.allow(guest, waiting: waitingGuest) else {
            // Somebody else waits by now. Neither let in nor refused: it can
            // connect again and will be asked about by its own name.
            if waitingGuest != nil { disconnect() }
            return
        }
        connectedClient = client
        waitingGuest = nil
        waitingClient = nil
        onStateChanged?()
    }

    func refuseGuest(_ guest: WirelessAdmission.Guest) {
        admission.refuse(guest)
        if waitingGuest != nil { disconnect() } else { onStateChanged?() }
    }

    /// Hangs up, on a waiting device and a connected one alike.
    func disconnect() {
        let leaving = conversation
        conversation = nil
        hangUp()
        Task { await leaving?.eject() }
        onStateChanged?()
    }

    private func hangUp() {
        keepAliveTask?.cancel()
        keepAliveTask = nil
        let old = conversation
        conversation = nil
        connectedClient = nil
        waitingClient = nil
        waitingGuest = nil
        Task { await old?.close() }
    }

    private static func address(of connection: NWConnection) -> String {
        guard case .hostPort(let host, _) = connection.endpoint else { return "" }
        return "\(host)"
    }

    private static func client(
        for greeting: WirelessConversation.Greeting, session: Int
    ) -> ConnectedWirelessClient {
        let volume = MountedVolume(
            url: URL(string: "koreader://koreader-\(session)")!, name: greeting.deviceName,
            freeBytes: greeting.freeBytes, totalBytes: nil, isRemovable: true, fileSystem: nil)
        return ConnectedWirelessClient(
            device: ConnectedDevice(volume: volume, profile: .koreaderWireless, wasChosenByHand: false),
            records: greeting.records)
    }

    /// KOReader hangs up after five minutes without a word. The conversation
    /// takes one question at a time, so this simply waits its turn while books
    /// are being sent.
    private func startKeepAlive(for talk: WirelessConversation) {
        keepAliveTask?.cancel()
        keepAliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.keepAliveInterval)
                guard !Task.isCancelled else { return }
                if (try? await talk.ping()) != nil { continue }
                guard let self, self.conversation === talk else { return }
                self.hangUp()
                self.onStateChanged?()
                return
            }
        }
    }

    // MARK: - Books

    private func connected() throws -> (WirelessConversation, ConnectedWirelessClient) {
        guard let conversation, let connectedClient else { throw WirelessFailure.closed }
        return (conversation, connectedClient)
    }

    /// - Parameter replacing: paths of older copies this run is meant to
    ///   replace. Any other file of the same name on the device is left alone.
    func sendBooks(
        _ plan: TransferPlan, entriesByID: [UUID: LibraryEntry], replacing: Set<String> = [],
        progress: @Sendable (TransferRunner.Progress) -> Void
    ) async throws -> TransferReport {
        let (talk, client) = try connected()
        isTransferring = true
        defer { isTransferring = false }

        let outcome = await talk.send(
            plan, entries: entriesByID, existing: Set(client.records.map(\.lpath)), replacing: replacing,
            makeHasher: SHA256Hasher.factory, progress: progress)
        let free = try? await talk.freeBytes()
        if conversation === talk, var updated = connectedClient {
            let written = Set(outcome.records.map(\.lpath))
            updated.records.removeAll { written.contains($0.lpath) }
            updated.records += outcome.records
            if let free { updated.device.volume.freeBytes = free }
            connectedClient = updated
            onStateChanged?()
        }
        var report = outcome.report
        report.deviceName = client.device.name
        report.profileName = client.device.profile.name
        return report
    }

    /// Reads files back and remembers what is in them for as long as the device
    /// stays connected.
    func contents(of paths: [String]) async throws -> [String: WirelessConversation.FileContents] {
        let (talk, _) = try connected()
        isTransferring = true
        defer { isTransferring = false }
        let found = try await talk.contents(of: paths, makeHasher: SHA256Hasher.factory)
        if conversation === talk, var updated = connectedClient {
            for index in updated.records.indices {
                guard let contents = found[updated.records[index].lpath] else { continue }
                updated.records[index].sha256 = contents.sha256
                updated.records[index].byteSize = contents.byteSize
            }
            connectedClient = updated
            onStateChanged?()
        }
        return found
    }

    func deleteBooks(_ paths: [String]) async throws -> DeviceDeletion.Outcome {
        let (talk, _) = try connected()
        isTransferring = true
        defer { isTransferring = false }
        let outcome = try await talk.delete(paths)
        if conversation === talk, var updated = connectedClient {
            let removed = Set(outcome.deleted)
            updated.records.removeAll { removed.contains($0.lpath) }
            connectedClient = updated
            onStateChanged?()
        }
        return outcome
    }
}
