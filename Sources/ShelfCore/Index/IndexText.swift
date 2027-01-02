import Foundation
import GRDB

/// How text is spelled inside the index. SQLite compares bytes, people do not.
enum IndexText {
    /// `ü` can be one character or a `u` with two dots after it. Both look the
    /// same, and Swift calls them equal; SQLite makes two authors out of them.
    static func name(_ text: String) -> String { text.precomposedStringWithCanonicalMapping }

    /// What the search table holds and what a query is turned into. The
    /// tokenizer folds accents by itself; that ß and ss are the same it does not
    /// know.
    static func searchable(_ text: String) -> String {
        text.replacingOccurrences(of: "ß", with: "ss").replacingOccurrences(of: "ẞ", with: "SS")
    }

    /// Joins up rows that an earlier version made for two spellings of one
    /// name. `links` are the columns that point at such a row.
    static func joinSpellings(
        in table: String, links: [(table: String, column: String)], database: Database
    ) throws {
        for row in try Row.fetchAll(database, sql: "SELECT id, name FROM \(table)") {
            let id: String = row["id"]
            let old: String = row["name"]
            let new = name(old)
            guard !old.utf8.elementsEqual(new.utf8) else { continue }
            guard
                let kept = try String.fetchOne(
                    database, sql: "SELECT id FROM \(table) WHERE name = ?", arguments: [new])
            else {
                try database.execute(sql: "UPDATE \(table) SET name = ? WHERE id = ?", arguments: [new, id])
                continue
            }
            for link in links {
                try database.execute(
                    sql: "UPDATE OR IGNORE \(link.table) SET \(link.column) = ? WHERE \(link.column) = ?",
                    arguments: [kept, id])
                // A book can carry both spellings; then one link is enough and
                // the other stays behind. Taken by hand: nothing cascades while
                // a migration runs. A series is a column of the book itself,
                // where nothing is ever left over – and nothing may be deleted.
                guard link.table != "books" else { continue }
                try database.execute(
                    sql: "DELETE FROM \(link.table) WHERE \(link.column) = ?", arguments: [id])
            }
            try database.execute(sql: "DELETE FROM \(table) WHERE id = ?", arguments: [id])
        }
    }
}
