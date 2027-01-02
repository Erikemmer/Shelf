import Foundation
import Network
import ShelfCore
import Testing

/// The one part of the wireless sync the core's tests cannot reach: real
/// sockets. Everything here stays on this Mac's loopback interface.
@Suite("A real TCP connection under the conversation", .timeLimit(.minutes(1)))
struct NetworkTransportTests {

    /// Both ends of one connection over 127.0.0.1.
    private func pair() async throws -> (NetworkTransport, NetworkTransport, NWListener) {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters, on: .any)
        let (incoming, arrived) = AsyncStream<NWConnection>.makeStream()
        let (states, changed) = AsyncStream<NWListener.State>.makeStream()
        listener.newConnectionHandler = { arrived.yield($0) }
        listener.stateUpdateHandler = { changed.yield($0) }
        listener.start(queue: .global())
        for await state in states where state == .ready { break }
        let port = try #require(listener.port)
        let near = NetworkTransport(NWConnection(host: "127.0.0.1", port: port, using: .tcp))
        // Sending is what makes the listener see the connection at all.
        try await near.send(Data("hello".utf8))
        var iterator = incoming.makeAsyncIterator()
        let far = NetworkTransport(try #require(await iterator.next()))
        #expect(try await far.receive() == Data("hello".utf8))
        return (near, far, listener)
    }

    @Test("a large file arrives whole and in order")
    func largeTransfer() async throws {
        let (near, far, listener) = try await pair()
        defer { listener.cancel() }
        let original = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        async let sending: Void = near.send(original)
        var received = Data()
        while received.count < original.count { received.append(try await far.receive()) }
        try await sending
        #expect(received == original)
    }

    /// The watchdog depends on this: closing has to end a read that waits.
    @Test("closing ends a read that is waiting")
    func closeEndsAWait() async throws {
        let (near, far, listener) = try await pair()
        defer { listener.cancel() }
        let waiting = Task { try await near.receive() }
        try await Task.sleep(for: .milliseconds(50))
        near.close()
        await #expect(throws: (any Error).self) { _ = try await waiting.value }
        await #expect(throws: (any Error).self) { _ = try await far.receive() }
    }

    @Test("a device that never says a word is given up on")
    func silentPeer() async throws {
        let (near, far, listener) = try await pair()
        defer { listener.cancel() }
        let talk = WirelessConversation(transport: near, timeout: .milliseconds(200))
        await #expect(throws: WirelessFailure.timedOut) { _ = try await talk.handshake() }
        far.close()
    }
}
