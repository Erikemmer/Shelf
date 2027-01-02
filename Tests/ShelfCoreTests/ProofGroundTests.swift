import Foundation
import Testing

@testable import ShelfFixtures

@Suite("Where the proof commands may write")
struct ProofGroundTests {
    private func folder(_ name: String, in root: TemporaryFolder) throws -> URL {
        let url = root.url.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test(
        "a command that changes a library refuses one outside the cache folder",
        arguments: [
            ["bulk-edit", "10"], ["bulk-tag-undo", "10"], ["edit", "Title", "3", "yes"], ["shelve", "A", "1"],
            ["unshelve"], ["set-author", "Title", "Name"], ["make-collision", "exact"],
            ["merge", "author", "Voss", "M. Voss"], ["epub-write-fixture"],
        ])
    func refusesOutside(call: [String]) throws {
        let root = try TemporaryFolder()
        let home = try folder("cache", in: root)
        let mine = try folder("cache/library", in: root)
        let real = try folder("Books", in: root)
        let rest = Array(call.dropFirst())

        #expect(ProofGround.refusal(call[0], [real.path] + rest, home: home) != nil)
        #expect(ProofGround.refusal(call[0], [mine.path] + rest, home: home) == nil)
        #expect(ProofGround.refusal(call[0], [real.path] + rest + ["--really"], home: home) == nil)
    }

    @Test("a way out of the cache folder is not a way round")
    func resolvesFirst() throws {
        let root = try TemporaryFolder()
        let home = try folder("cache", in: root)
        let real = try folder("Books", in: root)
        let link = home.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        #expect(ProofGround.refusal("unshelve", [home.path + "/../Books"], home: home) != nil)
        #expect(ProofGround.refusal("unshelve", [link.path], home: home) != nil)
        #expect(ProofGround.refusal("unshelve", [home.path], home: home) != nil)
        #expect(ProofGround.refusal("unshelve", [home.path + "-2/library"], home: home) != nil)
    }

    @Test("a command that only reads, or only previews, is not asked")
    func readingIsFree() {
        let home = URL(fileURLWithPath: "/nowhere/cache")
        #expect(ProofGround.refusal("show", ["/Books", "Title"], home: home) == nil)
        #expect(ProofGround.refusal("organize", ["/Books"], home: home) == nil)
        #expect(ProofGround.refusal("merge", ["/Books", "author", "Voss"], home: home) == nil)
    }

    @Test(
        "the folder the books are read from is never the one that is written",
        arguments: ["epub-roundtrip", "epub-metadata-patch", "epub-cover-patch", "epub-file-replace-proof"])
    func outputIsNotTheSource(command: String) throws {
        let root = try TemporaryFolder()
        let books = try folder("books", in: root)
        let link = root.url.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: books)

        for output in [books.path, books.path + "/", books.path + "/../books", link.path, books.path + "/out"] {
            #expect(ProofGround.refusal(command, [books.path, output]) != nil, "\(output)")
            #expect(ProofGround.refusal(command, [books.path, output, "--really"]) != nil, "\(output)")
        }
        #expect(ProofGround.refusal(command, [books.path, root.url.path + "/out"]) == nil)
    }

    @Test("the folder of the book a cover is taken from counts as read, too")
    func coverSource() throws {
        let root = try TemporaryFolder()
        let covers = try folder("covers", in: root)
        let books = try folder("books", in: root)
        let source = covers.path + "/source.epub"

        #expect(ProofGround.refusal("epub-cover-real-size", [source, books.path, covers.path]) != nil)
        #expect(ProofGround.refusal("epub-cover-real-size", [source, books.path, books.path]) != nil)
        #expect(ProofGround.refusal("epub-cover-real-size", [source, books.path, root.url.path + "/o"]) == nil)
    }

    @Test("a proof is not written into a library", arguments: [".shelf/library.json", "metadata.db"])
    func outputIsNotALibrary(mark: String) throws {
        let root = try TemporaryFolder()
        let books = try folder("books", in: root)
        let library = try folder("library", in: root)
        _ = try folder("library/.shelf", in: root)
        try Data("{}".utf8).write(to: library.appendingPathComponent(mark))

        #expect(ProofGround.refusal("epub-roundtrip", [books.path, library.path]) != nil)
        #expect(ProofGround.refusal("epub-roundtrip", [books.path, library.path + "/Author/Book (1)"]) != nil)
    }
}
