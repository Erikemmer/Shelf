import Foundation

/// A body read only as far as it is allowed to go.
///
/// The answers Shelf asks for are a few kilobytes of JSON or one picture. A
/// server that keeps sending must not be able to fill the memory, and the
/// length it announces is only what it says.
public enum LimitedBody {
    public struct TooLarge: Error, Equatable, LocalizedError {
        public let limit: Int
        public var errorDescription: String? { "the answer was too large" }
    }

    /// Far beyond any answer either service gives.
    public static let json = 8 * 1024 * 1024
    /// Beyond any cover either service serves.
    public static let picture = 32 * 1024 * 1024

    public static func collect<Bytes: AsyncSequence>(
        _ bytes: Bytes, limit: Int
    ) async throws -> Data where Bytes.Element == UInt8 {
        var body = Data()
        for try await byte in bytes {
            guard body.count < limit else { throw TooLarge(limit: limit) }
            body.append(byte)
        }
        return body
    }
}
