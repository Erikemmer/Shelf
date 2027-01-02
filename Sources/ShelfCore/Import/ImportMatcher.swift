import Foundation

/// Decides which book a file belongs to, if any: one in the library, or one
/// this very import has already planned.
///
/// A wrong yes costs more than a wrong no. A file taken for a duplicate is not
/// imported, and nobody looks for it; a book that arrives twice stands in the
/// "Duplicates" collection. So a title counts only where nothing speaks against
/// it (ADR 0002, decision 7).
struct ImportMatcher {
    struct Match {
        var id: UUID
        var folder: String
        var title: String?
        var reason: SkippedImport.Reason
    }

    private struct Planned {
        var id: UUID
        var folder: String
        var title: String
        var edition: String?

        var match: Match { Match(id: id, folder: folder, title: title, reason: .duplicateWithinImport) }
    }

    private let knowledge: ImportKnowledge
    private let matching: ImportPlanner.Matching
    /// The library's ISBNs in one spelling, so that an ISBN-10 finds its 13.
    private let bookByISBN: [String: UUID]
    /// Only valid ones: a mistyped number is no evidence that two books differ.
    private let editionsByBook: [UUID: Set<String>]

    private var plannedByID: [UUID: Planned] = [:]
    private var plannedByISBN: [String: Planned] = [:]
    private var plannedByTitle: [String: [Planned]] = [:]
    /// Which book each *stem* in each source folder has become.
    private var plannedBySibling: [String: Planned] = [:]

    init(knowledge: ImportKnowledge, matching: ImportPlanner.Matching) {
        self.knowledge = knowledge
        self.matching = matching
        var books: [String: UUID] = [:]
        var editions: [UUID: Set<String>] = [:]
        // Sorted, so that two runs over the same library decide alike.
        for (isbn, id) in knowledge.isbns.sorted(by: { $0.key < $1.key }) {
            let edition = Self.edition(isbn)
            books[edition ?? isbn] = books[edition ?? isbn] ?? id
            if let edition { editions[id, default: []].insert(edition) }
        }
        bookByISBN = books
        editionsByBook = editions
    }

    /// Identity first, then the file's neighbours, then the ISBN, then the
    /// title: from what is known to what is likely.
    func match(for candidate: ImportCandidate, siblingKey: String?) -> Match? {
        let book = candidate.book
        // A UUID is an identity, not a guess. It is what makes a resumed Calibre
        // import rejoin its own books rather than making second copies of them.
        if let folder = knowledge.foldersByBook[book.id] {
            return Match(id: book.id, folder: folder, title: nil, reason: .sameBook)
        }
        if let planned = plannedByID[book.id] { return planned.match }
        guard matching == .evidence else { return nil }

        // `Emma - Jane Austen.epub` and `.pdf` in one folder are one book even
        // when the PDF carries no metadata at all, which no rule below can see.
        // Two files somebody put side by side under one name are a statement
        // about them, where a matching title is a guess (CONCEPT §7.2).
        if let siblingKey, let planned = plannedBySibling[siblingKey] { return planned.match }
        return matchByISBN(book) ?? matchByTitle(book)
    }

    /// Takes note of a book the import is going to create.
    mutating func willCreate(_ book: Book, in folder: String, siblingKey: String?) {
        let planned = Planned(
            id: book.id, folder: folder, title: book.title, edition: book.isbn.flatMap(Self.edition))
        plannedByID[book.id] = planned
        if let isbn = book.isbn { plannedByISBN[planned.edition ?? isbn] = planned }
        if let key = Self.titleKey(for: book) { plannedByTitle[key, default: []].append(planned) }
        if let siblingKey { plannedBySibling[siblingKey] = planned }
    }

    /// A file that belongs to a book takes its neighbours with it, even when it
    /// is skipped itself: a second copy of the EPUB the library already has
    /// still says which book the PDF beside it belongs to.
    mutating func didMatch(_ match: Match, siblingKey: String?) {
        guard let siblingKey else { return }
        plannedBySibling[siblingKey] = Planned(id: match.id, folder: match.folder, title: match.title ?? "")
    }

    // MARK: The evidence

    private func matchByISBN(_ book: Book) -> Match? {
        guard let isbn = book.isbn else { return nil }
        let key = Self.edition(isbn) ?? isbn
        if let planned = plannedByISBN[key] { return planned.match }
        return bookByISBN[key].map { inLibrary($0, reason: .sameISBN) }
    }

    /// Only an unambiguous match counts. Two books with the same title and
    /// author are a mess Shelf must not make worse by picking one of them
    /// (ADR 0002, decision 9).
    private func matchByTitle(_ book: Book) -> Match? {
        guard let key = Self.titleKey(for: book) else { return nil }
        let edition = book.isbn.flatMap(Self.edition)
        if let planned = plannedByTitle[key], planned.count == 1,
            !Self.differ(edition, planned[0].edition.map { [$0] })
        {
            return planned[0].match
        }
        guard let ids = knowledge.titleKeys[key], ids.count == 1,
            !Self.differ(edition, editionsByBook[ids[0]])
        else { return nil }
        return inLibrary(ids[0], reason: .sameTitleAndAuthor)
    }

    private func inLibrary(_ id: UUID, reason: SkippedImport.Reason) -> Match {
        Match(id: id, folder: knowledge.foldersByBook[id] ?? "", title: nil, reason: reason)
    }

    /// Whether both sides name an edition, and not the same one. One side
    /// without an ISBN says nothing.
    private static func differ(_ edition: String?, _ others: Set<String>?) -> Bool {
        guard let edition, let others, !others.isEmpty else { return false }
        return !others.contains(edition)
    }

    /// A valid ISBN as its ISBN-13, or `nil`.
    private static func edition(_ isbn: String) -> String? {
        ISBNStandardization.standardized(isbn)
    }

    /// The key two books are compared by, or `nil` for a book whose title or
    /// author is not really known: two files called "Untitled" have nothing in
    /// common but that.
    static func titleKey(for book: Book) -> String? {
        guard let author = book.authors.first,
            !placeholderAuthors.contains(DuplicateKey.fold(author)),
            !placeholderTitles.contains(DuplicateKey.fold(book.title))
        else { return nil }
        return DuplicateKey.titleAuthor(for: book)
    }

    private static let placeholderTitles: Set<String> = [
        "", "untitled", "unknown", "ohne titel", "unbenannt", "unbekannt",
    ]
    private static let placeholderAuthors: Set<String> = [
        "", "unknown", "unknown author", "unbekannt", "unbekannter autor",
    ]
}
