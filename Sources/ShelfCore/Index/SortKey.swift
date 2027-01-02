import Foundation
import GRDB

/// What a word is sorted by: without case and without accents, so that Ärger
/// stands between Apfel and Zorn.
///
/// SQLite's `COLLATE NOCASE` knows the 26 letters of ASCII and puts every
/// other one behind Z. A collation that asks the system would be right too, and
/// is called for every *comparison*; this is a function in the `ORDER BY`,
/// which SQLite calls once per row before it sorts bytes.
///
/// The same on every Mac and on Linux: an umlaut sorts as its letter, as a
/// German dictionary does it (DIN 5007-1), whatever language the window is in.
enum SortKey {
    static let functionName = "sort_key"

    static let function = DatabaseFunction(functionName, argumentCount: 1, pure: true) { values in
        String.fromDatabaseValue(values[0]).map(of)
    }

    static func of(_ text: String) -> String {
        guard text.utf8.contains(where: { $0 >= 0x80 }) else { return text.lowercased() }
        let folded = text.folding(
            options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
        return folded.reduce(into: "") { result, letter in
            if let spelled = letters[letter] { result += spelled } else { result.append(letter) }
        }
    }

    /// Letters of their own rather than a letter with an accent, which folding
    /// therefore leaves alone.
    private static let letters: [Character: String] = [
        "ß": "ss", "æ": "ae", "œ": "oe", "ø": "o", "ł": "l", "đ": "d", "ð": "d", "þ": "th", "ı": "i",
    ]
}
