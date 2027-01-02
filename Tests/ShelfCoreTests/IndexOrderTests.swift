import Foundation
import GRDB
import Testing

@testable import ShelfCore

/// The order lists come in, and how the search row of a book is found again.
@Suite("Sorting and the search table")
struct IndexOrderTests {

    private func entry(
        _ title: String, author: String = "A", series: String? = nil, tags: [String] = [], number: Int
    ) -> LibraryEntry {
        LibraryEntry(
            book: Book(
                title: title, authors: [author], series: series.map { SeriesRef(name: $0, index: 1) },
                publisher: author, tags: tags),
            number: number, folder: "\(author)/\(title) (\(number))")
    }

    // MARK: Umlauts

    /// SQLite's `NOCASE` knows the 26 letters of ASCII and puts everything
    /// else behind Z.
    @Test("a letter with an accent stands with its letter, in the grid and in the sidebar")
    func umlautsInOrder() async throws {
        let index = try LibraryIndex(inMemory: "umlauts-\(UUID().uuidString)")
        let words = ["Zorn", "Ärger", "apfel", "Édith", "Straße", "Strand", "Strassen", "Øre", "Papier"]
        let wanted = ["apfel", "Ärger", "Édith", "Øre", "Papier", "Strand", "Straße", "Strassen", "Zorn"]
        try await index.save(
            words.enumerated().map { entry($1, author: $1, series: $1, tags: [$1], number: $0 + 1) })

        for field in [BookSort.title, .author, .series, .tags] {
            let order = BookOrder(field: field, ascending: true)
            #expect(try await index.allEntries(sortedBy: order).map(\.book.title) == wanted, "\(field)")
            #expect(
                try await index.allEntries(sortedBy: order.reversed).map(\.book.title) == wanted.reversed(),
                "\(field)")
        }
        #expect(try await index.tagFacets().map(\.name) == wanted)
        #expect(try await index.authorFacets().map(\.name) == wanted)
        #expect(try await index.seriesFacets().map(\.name) == wanted)
        #expect(try await index.publisherFacets().map(\.name) == wanted)
    }

    // MARK: The search row

    /// Read off the table itself: a second row for one book finds it twice.
    private func searchRows(_ url: URL) throws -> [Int64: String] {
        let queue = try DatabaseQueue(path: url.path)
        let rows = try queue.read { try Row.fetchAll($0, sql: "SELECT rowid, title FROM search") }
        return Dictionary(uniqueKeysWithValues: rows.map { ($0["rowid"], $0["title"]) })
    }

    @Test("a book's search row carries the book's number, through edits, moves and deletion")
    func searchRowFollowsTheBook() async throws {
        let folder = try TemporaryFolder()
        let (library, _) = try Library.create(at: try folder.folder("Lib"))
        let index = try LibraryIndex(library: library)
        var emma = entry("Emma", number: 17)
        let other = entry("Persuasion", number: 4)
        try await index.save([emma, other])
        #expect(try searchRows(library.indexURL) == [17: "Emma", 4: "Persuasion"])

        emma.book.title = "Emma, revised"
        try await index.save(emma)
        #expect(try searchRows(library.indexURL) == [17: "Emma, revised", 4: "Persuasion"])

        emma.number = 20
        try await index.save(emma)
        #expect(try searchRows(library.indexURL) == [20: "Emma, revised", 4: "Persuasion"])

        try await index.delete(id: emma.id)
        #expect(try searchRows(library.indexURL) == [4: "Persuasion"])
        #expect(try await index.search("emma").isEmpty)
        #expect(try await index.search("persuasion") == [other.id])
    }

    /// Shelf 1.2.0 opens this index too and numbers its search rows as it likes.
    /// Such a number may be the next book's.
    @Test("a search row an older Shelf left behind does not keep a book from being saved")
    func strayRowIsReplaced() async throws {
        let folder = try TemporaryFolder()
        let (library, _) = try Library.create(at: try folder.folder("Lib"))
        let index = try LibraryIndex(library: library)
        try await DatabaseQueue(path: library.indexURL.path).write { database in
            try database.execute(sql: "INSERT INTO search (rowid, title, book_id) VALUES (5, 'Stray', 'x')")
        }

        let emma = entry("Emma", number: 5)
        try await index.save(emma)

        #expect(try searchRows(library.indexURL) == [5: "Emma"])
        #expect(try await index.search("emma") == [emma.id])
    }

    /// FTS5 calls every read a scan; what follows the colon is what it narrows
    /// it by, and nothing there means the whole table.
    @Test("replacing a search row does not read the whole table")
    func searchRowIsFoundDirectly() throws {
        let queue = try DatabaseQueue()
        try IndexSchema.migrator.migrate(queue)
        func plan(_ sql: String) throws -> String {
            let steps = try queue.read { database in
                try Row.fetchAll(database, sql: "EXPLAIN QUERY PLAN \(sql)", arguments: ["x"])
                    .map { $0["detail"] as String }
            }
            return try #require(steps.first { $0.contains("search") })
        }
        // How it used to be done, so that this test is known to tell them apart.
        #expect(try plan("DELETE FROM search WHERE book_id = ?").hasSuffix(":"))
        let now = try plan(LibraryIndex.searchRowDeletion)
        #expect(!now.hasSuffix(":"), "\(now)")
    }

    @Test("an index from before has its search rows numbered once, and loses none")
    func migrationNumbersTheRows() throws {
        let queue = try DatabaseQueue()
        try IndexSchema.migrator.migrate(queue, upTo: "v4-drm-examined")
        try queue.write { database in
            for (id, number, title) in [("a", 30, "Emma"), ("b", 12, "Persuasion")] {
                try database.execute(
                    sql: """
                        INSERT INTO books (id, number, folder, title, title_sort, added_at, modified_at)
                        VALUES (?, ?, ?, ?, ?, ?, ?)
                        """,
                    arguments: [id, number, "F/\(title)", title, title, Date(), Date()])
                try database.execute(
                    sql: "INSERT INTO search (title, book_id) VALUES (?, ?)", arguments: [title, id])
            }
        }
        try IndexSchema.migrator.migrate(queue)
        let rows = try queue.read { try Row.fetchAll($0, sql: "SELECT rowid, book_id FROM search ORDER BY rowid") }
        #expect(rows.map { $0["rowid"] as Int } == [12, 30])
        #expect(rows.map { $0["book_id"] as String } == ["b", "a"])
    }
}
