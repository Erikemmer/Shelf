import Foundation
import Testing

/// A book file is written on an explicit command only (ADR 0021, `CLAUDE.md`).
///
/// 1.3.0 had a second way in for two days: every title edit and every cover
/// rewrote the EPUB, with no confirmation. All tests were green, because
/// `LibraryModel` has no test target. So this reads the **repository**, as
/// `LocalisationTests` does: which places in the app reach the writer at all.
@Suite("A book file is written on command only")
struct BookFileOnCommandTests {
    /// Every line under `App/Shelf` that calls `call`, as "File.swift: line".
    private static func callers(of call: String) throws -> [String] {
        try LocalisationTests.swiftSources().flatMap { url in
            try String(contentsOf: url, encoding: .utf8)
                .split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { $0.contains(call) && !$0.hasPrefix("//") }
                .map { "\(url.lastPathComponent): \($0)" }
        }
    }

    @Test("the app reaches the EPUB writer in one place, and only the confirmation leads there")
    func oneWayIn() throws {
        let writes = try Self.callers(of: "EPUBWrite.run(")
        #expect(writes.count == 1, "more than one way into a book file: \(writes)")

        let confirmed = try Self.callers(of: ".runEPUBWrite(")
        #expect(confirmed.count == 1, "\(confirmed)")
        #expect(confirmed.allSatisfy { $0.hasPrefix("WriteIntoBookSheet.swift: ") }, "\(confirmed)")
    }

    @Test(
        "the app never goes round the command to the parts beneath it",
        arguments: ["EPUBFileReplacement.replace(", "ArchiveWriter"])
    func noWayRound(_ call: String) throws {
        let found = try Self.callers(of: call)
        #expect(found.isEmpty, "\(found)")
    }
}
