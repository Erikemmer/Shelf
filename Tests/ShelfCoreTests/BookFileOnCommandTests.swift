import Foundation
import Testing

@testable import ShelfCore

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

    /// The two calls the app makes for an edit, on a real EPUB that "Write into
    /// the Book File" *would* change: the file keeps every byte.
    @Test("editing every field an EPUB has, undoing it and changing the cover leave the EPUB alone")
    func anEditLeavesTheFile() async throws {
        let temporary = try TemporaryFolder()
        let library = Library(root: try temporary.folder("library"))
        let bytes = EPUBWriteTests.book(title: "Old", author: "Old Author")
        let file = try temporary.write("library/Author/Book (1)/book.epub", data: bytes)
        let id = UUID()
        let format = BookFormat(
            bookID: id, format: .epub, fileName: "book.epub", byteSize: Int64(bytes.count), sha256: "old",
            modifiedAt: Date())
        let entry = LibraryEntry(
            book: Book(id: id, title: "Old", authors: ["Old Author"]),
            number: 1, folder: "Author/Book (1)", formats: [format])
        let index = try LibraryIndex(inMemory: "on-command-\(UUID().uuidString)")
        try await index.save(entry)

        let change = MetadataChange.make(from: entry.book) {
            $0.title = "New"
            $0.authors = ["New Author"]
            $0.publisher = "New Publisher"
            $0.language = "de"
            $0.published = Date(timeIntervalSince1970: 0)
            $0.description = "New"
        }
        let editor = MetadataEditor(library: library)
        let edited = try await editor.apply(change, to: entry, in: index)
        guard case .success(let plan) = EPUBWrite.plan(for: edited, library: library) else {
            Issue.record("expected a plan")
            return
        }
        #expect(plan.hasChange, "otherwise this proves nothing")
        #expect(try Data(contentsOf: file) == bytes)

        let undone = try await editor.apply(change.inverse, to: edited, in: index)
        #expect(try Data(contentsOf: file) == bytes)

        _ = try await CoverReplacement.commit(
            CoverReplacementTests.png(), to: undone, library: library, index: index)
        #expect(try Data(contentsOf: file) == bytes)
    }
}
