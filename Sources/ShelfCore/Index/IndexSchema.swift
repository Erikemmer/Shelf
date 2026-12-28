import Foundation
import GRDB

/// The index's schema, as versioned migrations.
///
/// Migrations rather than "create if not exists": the index is rebuildable, but
/// that is not a licence to change it carelessly. A user who has spent an
/// evening arranging shelves has data in here that the folders do not hold, and
/// a migration is the difference between keeping it and asking them to do it
/// again (Leitlinie: "Schema-Änderungen nur per versionierter Migration").
///
/// The tables are the ones named in CONCEPT §5.2. Everything a book *is* can be
/// rebuilt from the folders; what cannot is marked in the comments.
enum IndexSchema {
    /// Bumped whenever a migration is added. Read back out of the file so a
    /// mismatch is visible rather than mysterious.
    static let migrator: DatabaseMigrator = {
        var migrator = DatabaseMigrator()
        // In a development build a changed migration should rebuild rather than
        // fail; the index is a cache, so there is nothing to lose. In release
        // this is off, because silently erasing shelves would not be a cache.
        #if DEBUG
            migrator.eraseDatabaseOnSchemaChange = true
        #endif

        migrator.registerMigration("v1-books") { database in
            try create(in: database)
        }
        // CONCEPT §4 asks for search over "title, author, series, tags,
        // description, ISBN" and v1 had the first five. An FTS5 table has no
        // `ALTER TABLE … ADD COLUMN`, so the table is rebuilt and refilled from
        // the tables it summarises – which is also the proof that it *can* be
        // refilled from them, since that is what a rebuild does.
        migrator.registerMigration("v2-search-by-isbn") { database in
            try database.execute(sql: "DROP TABLE IF EXISTS search")
            try createSearchTable(in: database)
            try refillSearchTable(in: database)
        }
        // Sprint 9: a cover can be replaced, and the grid has to notice. The
        // number itself lives in the book's `metadata.opf` (ADR 0001) — this
        // column is the cache of it, so the grid does not have to read five
        // thousand OPFs to know which thumbnail to ask for.
        //
        // `ADD COLUMN` rather than a rebuild: the default is 0, which is the
        // right answer for every book that existed before this migration, so
        // there is nothing to refill and no reason to make a user with an
        // arranged library wait.
        migrator.registerMigration("v3-cover-generation") { database in
            try database.alter(table: "books") { table in
                table.add(column: "cover_generation", .integer).notNull().defaults(to: 0)
            }
        }
        // Sprint 18, Teil B4: KFX's own container marker can now say "found"
        // or "clean" for some files, where before every KFX was simply never
        // asked (ADR 0011, addendum, 24 September 2026). `ADD COLUMN` defaults
        // every row to examined, which is right for every existing format but
        // wrong for KFX specifically – the whole reason this column exists is
        // that KFX rows written before this migration were never asked at
        // all, so they are corrected to `false` in the same migration rather
        // than left to claim an examination that never happened. A later
        // rebuild or import re-derives the real, per-file answer.
        migrator.registerMigration("v4-drm-examined") { database in
            try database.alter(table: "formats") { table in
                table.add(column: "drm_examined", .boolean).notNull().defaults(to: true)
            }
            try database.execute(sql: "UPDATE formats SET drm_examined = 0 WHERE format = 'kfx'")
        }
        // One name in two Unicode spellings was two rows, and "strasse" did not
        // find "Straße" (`IndexText`). Both can be put right from what is here.
        migrator.registerMigration("v5-spellings") { database in
            try IndexText.joinSpellings(in: "authors", links: [("book_authors", "author_id")], database: database)
            try IndexText.joinSpellings(in: "tags", links: [("book_tags", "tag_id")], database: database)
            try IndexText.joinSpellings(in: "series", links: [("books", "series_id")], database: database)
            try database.execute(sql: "DELETE FROM search")
            try refillSearchTable(in: database)
        }

        // A search row used to have a number of its own, so replacing one meant
        // reading the table to find it. It has the book's number now
        // (`LibraryIndex.writeSearchRow`), which only a refill can give it.
        migrator.registerMigration("v6-search-row-is-the-book-number") { database in
            try database.execute(sql: "DELETE FROM search")
            try refillSearchTable(in: database)
        }
        return migrator
    }()

    private static func create(in database: Database) throws {
        // MARK: People, series, keywords
        //
        // Before `books`, because `books` points at `series`: SQLite resolves a
        // `REFERENCES` clause when the table is created, so a forward reference
        // fails with "no such table". Parents first is the order a schema with
        // foreign keys has to be written in.

        try database.create(table: "authors") { table in
            table.primaryKey("id", .text).notNull()
            table.column("name", .text).notNull().unique()
            table.column("name_sort", .text).notNull().indexed()
        }

        try database.create(table: "series") { table in
            table.primaryKey("id", .text).notNull()
            table.column("name", .text).notNull().unique()
            table.column("name_sort", .text).notNull().indexed()
        }

        try database.create(table: "tags") { table in
            table.primaryKey("id", .text).notNull()
            table.column("name", .text).notNull().unique()
        }

        // MARK: Shelves
        //
        // The one part of the index that is *not* derivable from the folders
        // alone – it is mirrored into each book's `metadata.opf` as
        // `shelf:shelves` and into `library.json` so that a lost index costs
        // nothing, but within the index this is the authority.

        try database.create(table: "shelves") { table in
            table.primaryKey("id", .text).notNull()
            table.column("name", .text).notNull()
            table.column("parent_id", .text).references("shelves", onDelete: .cascade)
            table.column("position", .integer).notNull().defaults(to: 0)
        }

        // MARK: Books

        try database.create(table: "books") { table in
            // The UUID as text. Text and not a blob so the file can be read
            // with any SQLite tool – a library nobody but Shelf can open would
            // be the lock-in the Leitlinie forbids.
            table.primaryKey("id", .text).notNull()
            // The running number in the book's folder name, `… (17)`. Unique,
            // because two books in one folder would overwrite each other.
            table.column("number", .integer).notNull().unique()
            /// Path of the book's folder relative to the library root.
            table.column("folder", .text).notNull()
            table.column("title", .text).notNull()
            table.column("title_sort", .text).notNull().indexed()
            table.column("series_id", .text).references("series", onDelete: .setNull)
            table.column("series_index", .double)
            table.column("rating", .integer).notNull().defaults(to: 0)
            table.column("is_read", .boolean).notNull().defaults(to: false)
            table.column("publisher", .text)
            table.column("published", .datetime)
            table.column("language", .text)
            table.column("description", .text)
            table.column("added_at", .datetime).notNull().indexed()
            table.column("modified_at", .datetime).notNull()
            // Whether the last look at the disk found the folder as expected.
            // The index is never allowed to quietly disagree with the folders
            // (CONCEPT §5.2): a mismatch is shown, not resolved.
            table.column("last_seen_at", .datetime)
        }

        // MARK: What links a book to the rest

        try database.create(table: "book_authors") { table in
            table.column("book_id", .text).notNull().references("books", onDelete: .cascade)
            table.column("author_id", .text).notNull().references("authors", onDelete: .cascade)
            // The order the names are printed in. Not a set: the first author
            // decides the folder, so the order is data.
            table.column("position", .integer).notNull().defaults(to: 0)
            table.primaryKey(["book_id", "author_id"])
        }

        try database.create(table: "book_tags") { table in
            table.column("book_id", .text).notNull().references("books", onDelete: .cascade)
            table.column("tag_id", .text).notNull().references("tags", onDelete: .cascade)
            table.primaryKey(["book_id", "tag_id"])
        }

        try database.create(table: "book_shelves") { table in
            table.column("book_id", .text).notNull().references("books", onDelete: .cascade)
            table.column("shelf_id", .text).notNull().references("shelves", onDelete: .cascade)
            table.column("position", .integer).notNull().defaults(to: 0)
            table.primaryKey(["book_id", "shelf_id"])
        }

        // MARK: Files

        try database.create(table: "formats") { table in
            table.autoIncrementedPrimaryKey("rowid")
            table.column("book_id", .text).notNull().references("books", onDelete: .cascade)
            table.column("format", .text).notNull()
            table.column("file_name", .text).notNull()
            table.column("byte_size", .integer).notNull()
            // Indexed because this is how a duplicate is found and how a book
            // already on a device is recognised (CONCEPT §5.3).
            table.column("sha256", .text).notNull().indexed()
            table.column("modified_at", .datetime).notNull()
            table.column("drm", .text)
            table.uniqueKey(["book_id", "file_name"])
        }

        try database.create(table: "identifiers") { table in
            table.column("book_id", .text).notNull().references("books", onDelete: .cascade)
            table.column("scheme", .text).notNull()
            table.column("value", .text).notNull()
            table.primaryKey(["book_id", "scheme"])
        }
        // The importer looks a book up by ISBN before anything else.
        try database.create(indexOn: "identifiers", columns: ["scheme", "value"])

        // MARK: Calibre's custom columns
        //
        // Read-only in v1.0 (CONCEPT §4, "Should"). The tables exist from the
        // first migration so Sprint 3 does not have to migrate a library that
        // is already in use.

        try database.create(table: "custom_columns") { table in
            table.primaryKey("id", .text).notNull()
            /// Calibre's label, e.g. `#read_date`.
            table.column("label", .text).notNull().unique()
            table.column("name", .text).notNull()
            /// `text`, `bool`, `datetime`, `int`, `float`, … as Calibre names it.
            table.column("kind", .text).notNull()
        }
        try database.create(table: "custom_values") { table in
            table.column("book_id", .text).notNull().references("books", onDelete: .cascade)
            table.column("column_id", .text).notNull().references("custom_columns", onDelete: .cascade)
            table.column("value", .text)
            table.primaryKey(["book_id", "column_id"])
        }

        // MARK: Devices
        //
        // Sprint 5. Here from the start for the same reason as the custom
        // columns, and because "which books are on my Kobo" is a question the
        // index has to be able to answer without the Kobo being plugged in.

        try database.create(table: "devices") { table in
            table.primaryKey("id", .text).notNull()
            table.column("name", .text).notNull()
            /// Which profile recognised it: `kobo`, `kindle`, `tolino`, …
            table.column("profile", .text).notNull()
            table.column("last_seen_at", .datetime)
        }
        try database.create(table: "device_books") { table in
            table.column("device_id", .text).notNull().references("devices", onDelete: .cascade)
            table.column("book_id", .text).references("books", onDelete: .setNull)
            /// Path on the device. Kept even when the book is not in the
            /// library, so a device's own contents can be listed honestly.
            table.column("path", .text).notNull()
            table.column("sha256", .text)
            table.column("verified_at", .datetime)
            table.primaryKey(["device_id", "path"])
        }

        try createSearchTable(in: database)
    }

    // MARK: Full-text search
    //
    // A plain FTS5 table rather than one contentful over `books`: the text that
    // is searched spans six tables (title, authors, series, tags, description,
    // identifiers), and there is no single row to point an external-content
    // table at. `LibraryIndex` writes this row whenever it writes a book, which
    // keeps the two in step in one place instead of in six triggers.
    //
    // Its own function because migration 2 has to build the same table again:
    // two copies of a column list are two column lists that will differ.
    private static func createSearchTable(in database: Database) throws {
        try database.create(virtualTable: "search", using: FTS5()) { table in
            table.tokenizer = .unicode61(diacritics: .removeLegacy)
            table.column("title")
            table.column("authors")
            table.column("series")
            table.column("tags")
            table.column("description")
            // Both spellings of the ISBN go in here – what the book claims and
            // the normalised form – so `978-0-306-40615-7` and `9780306406157`
            // are both found, whichever one is typed.
            table.column("isbn")
            // Not searched, only carried, so a hit can be turned back into a
            // book without a join on a rowid nobody stored.
            table.column("book_id").notIndexed()
        }
    }

    /// Fills the search table from the tables it summarises.
    ///
    /// One statement rather than a loop in Swift: a library of 5 000 books
    /// migrates in one pass instead of 5 000 round trips, and the row a book
    /// gets here is the same row `LibraryIndex.writeSearchRow` would write.
    private static func refillSearchTable(in database: Database) throws {
        try database.execute(
            sql: """
                INSERT INTO search (rowid, title, authors, series, tags, description, isbn, book_id)
                SELECT b.number,
                       replace(replace(b.title, 'ß', 'ss'), 'ẞ', 'SS'),
                       COALESCE((SELECT group_concat(replace(replace(a.name, 'ß', 'ss'), 'ẞ', 'SS'), ' ') FROM book_authors ba
                                  JOIN authors a ON a.id = ba.author_id
                                 WHERE ba.book_id = b.id), ''),
                       replace(replace(COALESCE(s.name, ''), 'ß', 'ss'), 'ẞ', 'SS'),
                       COALESCE((SELECT group_concat(replace(replace(t.name, 'ß', 'ss'), 'ẞ', 'SS'), ' ') FROM book_tags bt
                                  JOIN tags t ON t.id = bt.tag_id
                                 WHERE bt.book_id = b.id), ''),
                       replace(replace(COALESCE(b.description, ''), 'ß', 'ss'), 'ẞ', 'SS'),
                       COALESCE((SELECT group_concat(i.value, ' ') FROM identifiers i
                                 WHERE i.book_id = b.id
                                   AND i.scheme IN ('isbn', 'isbn_normalised')), ''),
                       b.id
                FROM books b
                LEFT JOIN series s ON s.id = b.series_id
                """)
    }
}
