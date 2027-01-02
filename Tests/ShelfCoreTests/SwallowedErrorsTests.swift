import Foundation
import Testing

/// A write that failed has to be said, or a full disk looks like a saved shelf.
///
/// `LibraryModel` has no test target, so this reads the repository, as
/// `BookFileOnCommandTests` does.
@Suite("The window says when a write failed")
struct SwallowedErrorsTests {
    @Test(
        "no write of the library is tried and forgotten",
        arguments: [".write(descriptor)", ".write(stored)", ".saveShelves(", ".save(entry)", ".report.append("])
    func noWriteIsSwallowed(_ call: String) throws {
        let model = try #require(
            LocalisationTests.swiftSources().first { $0.lastPathComponent == "LibraryModel.swift" })
        let swallowed = try String(contentsOf: model, encoding: .utf8)
            .split(separator: "\n")
            .filter { $0.contains(call) && $0.contains("try?") }
        #expect(swallowed.isEmpty, "\(swallowed)")
    }
}
