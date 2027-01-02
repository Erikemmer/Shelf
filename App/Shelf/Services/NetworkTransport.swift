import Foundation
import Network
import ShelfCore

/// One TCP connection, as the bytes under a `WirelessConversation`.
///
/// Holds no buffer and no protocol knowledge: it reads only when it is asked
/// to, so what a device sends stays in the kernel until somebody wants it.
final class NetworkTransport: WirelessTransport {
    private let connection: NWConnection

    init(_ connection: NWConnection) {
        self.connection = connection
        connection.start(queue: DispatchQueue(label: "de.erikemmer.shelf.wireless-session"))
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            connection.send(
                content: data,
                completion: .contentProcessed { error in
                    if let error { done.resume(throwing: error) } else { done.resume() }
                })
        }
    }

    func receive() async throws -> Data {
        try await withCheckedThrowingContinuation { done in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, _, error in
                if let data, !data.isEmpty {
                    done.resume(returning: data)
                } else {
                    done.resume(throwing: error ?? WirelessFailure.closed)
                }
            }
        }
    }

    /// Fails whatever `receive` is waiting; that is how a wait is ended.
    func close() { connection.cancel() }
}
