import Foundation
import Testing

@testable import ShelfCore

/// When two files are one book, and above all when they are not: a file taken
/// for a duplicate is not imported, and nobody goes looking for it.
@Suite("Telling two books apart on the way in")
struct ImportMatcherTests {

    private func candidate(
        _ name: String, _ title: String, author: String? = "An Author", format: BookFileFormat = .epub,
        isbn: String? = nil, id: UUID = UUID()
    ) -> ImportCandidate {
        let book = Book(
            id: id, title: title, authors: author.map { [$0] } ?? [],
            identifiers: isbn.map { ["isbn": $0] } ?? [:])
        return ImportCandidate(
            source: URL(fileURLWithPath: "/source/\(name)"), byteSize: 1, format: format,
            sha256: UUID().uuidString, book: book)
    }

    private func entry(_ book: Book) -> LibraryEntry {
        LibraryEntry(
            book: book, number: 1, folder: "A/\(book.title) (1)",
            formats: [
                BookFormat(bookID: book.id, format: .epub, fileName: "a.epub", byteSize: 1, sha256: "in-library")
            ])
    }

    private func knowledge(_ entry: LibraryEntry) -> ImportKnowledge {
        ImportKnowledge(
            digests: ["in-library": entry.id],
            isbns: entry.book.isbn.map { [$0: entry.id] } ?? [:],
            titleKeys: [DuplicateKey.titleAuthor(for: entry.book): [entry.id]],
            formatsByBook: [entry.id: [.epub]], foldersByBook: [entry.id: entry.folder])
    }

    @Test(
        "names that differ only in + and # are two books",
        arguments: [("C Primer Plus", "C++ Primer Plus"), ("C in Depth", "C# in Depth")])
    func marksAreKept(first: String, second: String) {
        let one = candidate("a.epub", first)
        #expect(ImportPlanner.plan(candidates: [one, candidate("b.epub", second)]).newBookCount == 2)
        let plan = ImportPlanner.plan(
            candidates: [candidate("b.epub", second)], knowledge: knowledge(entry(one.book)))
        #expect(plan.newBookCount == 1)
    }

    /// The files are neighbours, and named after their titles.
    @Test("the same goes for the names of two files in one folder")
    func marksInFileNames() {
        let plan = ImportPlanner.plan(candidates: [
            candidate("C Primer Plus.epub", "C Primer Plus"), candidate("C++ Primer Plus.epub", "C++ Primer Plus"),
        ])
        #expect(plan.newBookCount == 2)
    }

    @Test("a sign in front of an issue number still makes no difference")
    func issueNumbers() {
        #expect(
            DuplicateKey.titleAuthor(title: "A Desolation #164", author: "X")
                == DuplicateKey.titleAuthor(title: "A Desolation 164", author: "X"))
    }

    @Test("two editions with an ISBN each are two books")
    func twoEditions() {
        let first = candidate("a.epub", "Dune", isbn: "9780441013593")
        let second = candidate("b.epub", "Dune", isbn: "9780340960196")
        #expect(ImportPlanner.plan(candidates: [first, second]).newBookCount == 2)
        #expect(
            ImportPlanner.plan(candidates: [second], knowledge: knowledge(entry(first.book))).newBookCount == 1)
    }

    @Test("one ISBN written as 10 and as 13 digits is one book")
    func tenAndThirteen() {
        let known = entry(candidate("a.epub", "Dune", isbn: "9780441013593").book)
        let plan = ImportPlanner.plan(
            candidates: [candidate("b.epub", "Dune (Sci-Fi)", isbn: "0-441-01359-7")],
            knowledge: knowledge(known))
        #expect(plan.skipped.map(\.reason) == [.sameISBN])
    }

    @Test("a mistyped ISBN is no proof of another edition")
    func invalidISBN() {
        let known = entry(candidate("a.epub", "Dune", isbn: "9780441013593").book)
        let plan = ImportPlanner.plan(
            candidates: [candidate("b.epub", "Dune", isbn: "9780441013590")], knowledge: knowledge(known))
        #expect(plan.skipped.map(\.reason) == [.sameTitleAndAuthor])
    }

    @Test(
        "a title or an author nobody knows joins nothing",
        arguments: [("Untitled", nil), ("Untitled", "An Author"), ("Emma", nil), ("Emma", "Unknown")]
            as [(String, String?)])
    func placeholders(title: String, author: String?) {
        let first = candidate("a.epub", title, author: author)
        let second = candidate("b.epub", title, author: author)
        #expect(ImportPlanner.plan(candidates: [first, second]).newBookCount == 2)
        #expect(
            ImportPlanner.plan(candidates: [second], knowledge: knowledge(entry(first.book))).newBookCount == 1)
    }

    /// Two entries stay two, and the files of one entry stay together, also
    /// where the title says nothing.
    @Test("Calibre's entries are kept as Calibre keeps them")
    func calibreEntries() {
        let id = UUID()
        let plan = ImportPlanner.plan(
            candidates: [
                candidate("1/a.epub", "Emma", isbn: "9780441013593"),
                candidate("2/a.epub", "Emma", isbn: "9780441013593"),
                candidate("3/a.epub", "Untitled", author: nil, id: id),
                candidate("3/b.azw3", "Untitled", author: nil, format: .azw3, id: id),
            ], matching: .identity)
        #expect(plan.newBookCount == 3)
        #expect(plan.addedFormatCount == 1)
        #expect(plan.skipped.isEmpty)
    }

    // MARK: Add Format…

    @Test("a file with a foreign name joins the book it was chosen for")
    func chosenBook() throws {
        let chosen = entry(Book(title: "Emma", authors: ["Jane Austen"]))
        let other = entry(Book(title: "Dune", authors: ["Frank Herbert"]))
        // The file says it is the other book. The person said otherwise.
        let plan = ImportPlanner.plan(
            candidates: [candidate("scan.pdf", "Dune", author: "Frank Herbert", format: .pdf)],
            knowledge: knowledge(other), addingTo: chosen)
        #expect(plan.newBookCount == 0)
        guard case .addFormat(let add)? = plan.operations.first else {
            Issue.record("expected a format to be added")
            return
        }
        #expect(add.bookID == chosen.id)
        #expect(add.folder == chosen.folder)
        #expect(add.fileName == "Emma - Jane Austen.pdf")
    }

    @Test("a second file of a format the chosen book has is skipped, and says why")
    func chosenBookHasTheFormat() {
        let chosen = entry(Book(title: "Emma", authors: ["Jane Austen"]))
        let plan = ImportPlanner.plan(
            candidates: [
                candidate("x.epub", "Something"), candidate("a.pdf", "A", format: .pdf),
                candidate("b.pdf", "B", format: .pdf),
            ],
            knowledge: knowledge(chosen), addingTo: chosen)
        #expect(plan.addedFormatCount == 1)
        #expect(plan.newBookCount == 0)
        #expect(plan.skipped.map(\.reason) == [.formatAlreadyThere, .formatAlreadyThere])
    }
}
