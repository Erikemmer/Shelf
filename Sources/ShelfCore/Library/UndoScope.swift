import Foundation

/// Which library an undo step belongs to, and what it may act on when ⌘Z is
/// finally pressed.
///
/// A step can be old. Since it was registered the folder may have been
/// organised, the book merged or given another format, or another library
/// opened. So a step keeps the *change* and the book's id, and the entry — the
/// folder, the format list — is looked up in what is open now.
public struct UndoScope: Equatable, Sendable {
    private let library: Library

    public init(library: Library) {
        self.library = library
    }

    /// Whether the library that is open is the one the step was made in.
    public func covers(_ open: Library?) -> Bool { open == library }

    /// Today's entry for a book, or `nil` when the step has nothing left to
    /// act on: another library is open, or the book is gone.
    public func entry(_ id: UUID, open: Library?, among entries: [LibraryEntry]) -> LibraryEntry? {
        guard covers(open) else { return nil }
        return entries.first { $0.id == id }
    }

    /// A batch with every entry replaced by today's, and the books that are
    /// gone left out. In the order the step had.
    public func current(
        _ changes: [(entry: LibraryEntry, change: MetadataChange)], open: Library?,
        among entries: [LibraryEntry]
    ) -> [(entry: LibraryEntry, change: MetadataChange)] {
        guard covers(open) else { return [] }
        // A dictionary, because a batch can be as long as the library.
        let today = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return changes.compactMap { old in today[old.entry.id].map { (entry: $0, change: old.change) } }
    }
}
