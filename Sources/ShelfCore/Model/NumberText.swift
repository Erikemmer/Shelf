import Foundation

/// Numbers out of files somebody else wrote, and back into text.
///
/// `Int(_: Double)` ends the program when the value is not a number, is
/// infinite or does not fit – and `Double("nan")` and `Double("1e300")` are
/// both perfectly good doubles. A book file can say either, so no `Double` that
/// came out of a file is converted anywhere but here.
public enum NumberText {
    /// The value without its fraction, or nil when no `Int` holds it.
    public static func whole(_ value: Double) -> Int? {
        Int(exactly: value.rounded(.towardZero))
    }

    /// A position in a series or an issue number, as a file writes it. Nil for
    /// anything that is not a number a person could have meant, so the nonsense
    /// is dropped where it is read instead of being carried into the index.
    public static func position(_ text: String) -> Double? {
        guard let value = Double(text), whole(value) != nil else { return nil }
        return value
    }

    /// `3` rather than `3.0`, `3.5` as itself – the way Calibre writes it.
    public static func short(_ value: Double) -> String {
        let rounded = value.rounded()
        guard abs(value - rounded) < 0.001, let whole = whole(rounded) else {
            return String(format: "%g", value)
        }
        return String(whole)
    }
}
