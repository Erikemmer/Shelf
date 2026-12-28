/// Which plan the Export button may run.
///
/// A plan is made in the background and asked for again on every keystroke, so
/// two can be under way at once, and the slower one may be the older one. The
/// count under the button has to be the count the button executes: only the plan
/// that was asked for last is let through, and options that cannot be run let
/// none through.
public struct ExportPlanGate: Equatable, Sendable {
    private var latest = 0

    public init() {}

    /// Asks for a plan. Every plan asked for earlier is out from here on.
    /// `nil` means these options cannot be run and there is nothing to plan.
    public mutating func begin(_ options: ExportOptions) -> Int? {
        latest += 1
        return options.refusal == nil ? latest : nil
    }

    public func admits(_ ticket: Int) -> Bool { ticket == latest }
}
