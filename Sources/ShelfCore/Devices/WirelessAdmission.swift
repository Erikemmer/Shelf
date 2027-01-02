import Foundation

/// Who may talk to Shelf over Wi-Fi.
///
/// The protocol's own password only protects a device from a stranger's Shelf
/// if the owner has set one, so it cannot be relied on here. What stands in
/// for it: Shelf listens only when it was asked to, talks to one device at a
/// time, and shows a device in the window only after somebody has said yes.
public struct WirelessAdmission: Sendable {

    /// A device as far as it can be told apart. Both halves can be made up, so
    /// this saves a second click on the same evening; it is not a proof of
    /// identity, and it is never stored.
    public struct Guest: Hashable, Sendable {
        public var name: String
        public var address: String

        public init(name: String, address: String) {
            self.name = name
            self.address = address
        }
    }

    public enum Answer: Equatable, Sendable {
        case greet
        /// Somebody is connected. If that device no longer answers — an
        /// e-reader that fell asleep does not say goodbye — the new one is let
        /// in; if it does, the new one is turned away.
        case checkCurrentFirst
        case refuse
    }

    /// What was said about a device that has introduced itself.
    public enum Standing: Equatable, Sendable {
        case allowed
        /// Not asked about again: a stranger must not be able to put the same
        /// question on the screen until it is answered differently.
        case refused
        case unknown
    }

    private var answers: [Guest: Standing] = [:]

    public init() {}

    /// Off until somebody turns it on: an open port is a decision, not a
    /// default.
    public static func isEnabled(stored: Bool?) -> Bool { stored ?? false }

    public static func answer(isConnected: Bool, isTransferring: Bool, isGreetingAnother: Bool) -> Answer {
        if isTransferring || isGreetingAnother { return .refuse }
        return isConnected ? .checkCurrentFirst : .greet
    }

    public func standing(of guest: Guest) -> Standing { answers[guest] ?? .unknown }
    public mutating func allow(_ guest: Guest) { answers[guest] = .allowed }
    public mutating func refuse(_ guest: Guest) { answers[guest] = .refused }
}
