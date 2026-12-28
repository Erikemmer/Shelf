import Foundation
import ShelfCore
import ShelfFixtures

/// Orphans, duplicates, spellings and fields.
extension Commands {

    /// Lists the folders in a library that no book points at. Reads only.
    ///
    /// The command line half of `Library ▸ Find Orphaned Folders…`, and it
    /// stops at listing: moving anything to the Trash needs a person looking at
    /// a list of file names, which is a window's job.
    static func orphans(_ arguments: [String]) async throws {
        guard let path = arguments.first else {
            print("usage: shelf-tool orphans <library folder>")
            exit(2)
        }
        let libraryURL = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        let (library, _) = try Library.open(libraryURL)
        let index = try LibraryIndex(library: library)
        let entries = try await index.allEntries()
        let known = Set(entries.map(\.folder))
        let books = Dictionary(entries.map { ($0.id, $0.folder) }, uniquingKeysWith: { first, _ in first })
        let found = OrphanedFolders.find(in: library, knownFolders: known)

        print("books in the index: \(known.count)")
        print("orphaned folders: \(found.count)")
        if known.isEmpty, found.contains(where: \.holdsABook) {
            print("  the index is empty, so these may all be books: run shelf-tool rebuild first")
        }
        for folder in found {
            print("  \(folder.path)")
            print("    \(folder.summary)")
            if let original = folder.bookID.flatMap({ books[$0] }) { print("    a copy of \(original)") }
            for file in folder.files { print("      \(file)") }
        }
        if found.isEmpty { print("  (every folder in the library belongs to a book)") }
    }

    /// What the *Duplicates* collection holds, from the command line.
    ///
    /// The sidebar shows a number and the inspector shows one line; this prints
    /// the whole list with the rule that found each book, which is what a proof
    /// run needs and what the Sprint 4 screenshot had no way of showing.
    static func duplicates(_ arguments: [String]) async throws {
        guard let path = arguments.first else {
            print("usage: shelf-tool duplicates <library folder>")
            exit(2)
        }
        let libraryURL = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        let (library, _) = try Library.open(libraryURL)
        let index = try LibraryIndex(library: library)
        let found = try await index.duplicates()
        let groups = DuplicateGroups(reasons: found)
        let entries = try await index.allEntries()

        // The two numbers the sidebar shows, said apart: a byte-for-byte match
        // and a shared title are not the same claim, and a single total made
        // the second one drown the first.
        print(
            "books: \(entries.count) · duplicates: \(groups.certain.count)"
                + " · possible duplicates: \(groups.possible.count)")
        for (heading, ids) in [("Duplicates", groups.certain), ("Possible duplicates", groups.possible)] {
            print("\(heading): \(ids.count)")
            for entry in entries.sorted(by: { $0.book.title < $1.book.title }) where ids.contains(entry.id) {
                guard let reasons = found[entry.id], let strongest = DuplicateReason.strongest(of: reasons) else {
                    continue
                }
                print(
                    "  \(strongest.label): \(entry.book.title) — \(entry.book.primaryAuthor)"
                        + " [\(entry.formatLine)]")
            }
            if ids.isEmpty { print("  (none)") }
        }
    }

    /// What "Merge Books…" would offer, from the command line. Reads only —
    /// `MergeCandidates.certainGroups` is a pure function over what the index
    /// already holds.
    static func mergeCandidates(_ arguments: [String]) async throws {
        guard let path = arguments.first else {
            print("usage: shelf-tool merge-candidates <library folder>")
            exit(2)
        }
        let libraryURL = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        let (library, _) = try Library.open(libraryURL)
        let index = try LibraryIndex(library: library)
        let entries = try await index.allEntries()
        let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        let groups = MergeCandidates.certainGroups(among: entries)

        print("books: \(entries.count) · safe merge groups: \(groups.count)")
        let membersByGroup = groups.map { group in
            group.bookIDs.compactMap { byID[$0] }.sorted { $0.number < $1.number }
        }
        for members in membersByGroup.sorted(by: { ($0.first?.number ?? 0) < ($1.first?.number ?? 0) }) {
            print("  group of \(members.count):")
            for member in members {
                print(
                    "    \(member.number). \(member.book.title) — \(member.book.primaryAuthor)"
                        + " [\(member.formatLine)]")
            }
        }
        if groups.isEmpty { print("  (none)") }
    }

    /// What "Similar Spellings…" would propose, from the command line. Reads
    /// only — nothing here merges anything.
    static func similarSpellings(_ arguments: [String]) async throws {
        guard let path = arguments.first else {
            print("usage: shelf-tool similar-spellings <library folder>")
            exit(2)
        }
        let libraryURL = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        let (library, _) = try Library.open(libraryURL)
        let index = try LibraryIndex(library: library)
        let entries = try await index.allEntries()
        let groups = SimilarSpellings.authorGroups(among: entries) + SimilarSpellings.publisherGroups(among: entries)

        print("books: \(entries.count) · proposed groups: \(groups.count)")
        for group in groups {
            print("  \(group.kind.label): \"\(group.winner)\" wins")
            for spelling in group.spellings {
                print("    \(spelling) (\(group.bookCounts[spelling] ?? 0))")
            }
        }
        if groups.isEmpty { print("  (none)") }
    }

    /// What "Standardize Fields…" would change, from the command line. Reads
    /// only — nothing here writes anything (Sprint 18, Teil C3).
    static func standardizeFields(_ arguments: [String]) async throws {
        guard let path = arguments.first else {
            print("usage: shelf-tool standardize-fields <library folder>")
            exit(2)
        }
        let libraryURL = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        let (library, _) = try Library.open(libraryURL)
        let index = try LibraryIndex(library: library)
        let entries = try await index.allEntries()
        let plan = FieldStandardization.plan(over: entries)

        print("books: \(entries.count) · would change: \(plan.bookCount)")
        for (entry, change) in plan.changes {
            print("  \(entry.book.title)")
            for field in change.fields {
                switch field {
                case .title: print("    title: \"\(change.before.title)\" → \"\(change.after.title)\"")
                case .language:
                    print(
                        "    language: \(change.before.language ?? "–") → \(change.after.language ?? "–")")
                case .identifiers:
                    let before = change.before.identifiers["isbn"] ?? "–"
                    let after = change.after.identifiers["isbn"] ?? "dropped"
                    print("    isbn: \(before) → \(after)")
                case .tags:
                    print(
                        "    tags: [\(change.before.tags.joined(separator: ", "))] → "
                            + "[\(change.after.tags.joined(separator: ", "))]")
                default: break
                }
            }
        }
        if plan.isEmpty { print("  (none)") }
    }
}
