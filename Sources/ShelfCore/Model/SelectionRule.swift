import Foundation

/// Which books the selection means, where the answer is a rule and not a look
/// at the screen.
public enum SelectionRule {
    /// What a book's context menu acts on: the whole selection when the clicked
    /// book is in it, and otherwise the clicked book and nothing else, whatever
    /// is selected.
    public static func menuTarget(clicked: UUID, selection: Set<UUID>) -> Set<UUID> {
        selection.contains(clicked) ? selection : [clicked]
    }

    /// How many books ↑ and ↓ move by. A table has one per row, however many
    /// columns the grid had when it was last on screen.
    public static func rowStep(mode: LibraryViewSettings.Mode, gridColumns: Int) -> Int {
        mode == .table ? 1 : max(1, gridColumns)
    }

    /// Which book is selected when the selected one leaves the window: the one
    /// that moves up into its place, or the last one when there is none behind
    /// it.
    public static func afterRemoving(_ gone: UUID, from visible: [UUID]) -> UUID? {
        guard let place = visible.firstIndex(of: gone) else { return visible.first }
        let left = visible.filter { $0 != gone }
        return left.isEmpty ? nil : left[min(place, left.count - 1)]
    }

    /// Every selected book, and the one of them that is being looked at: the
    /// inspector shows it, the arrow keys go on from it, and ⇧-click selects
    /// from there.
    public struct Selection: Equatable, Sendable {
        public var books: Set<UUID>
        public var current: UUID?

        public init(books: Set<UUID>, current: UUID?) {
            self.books = books
            self.current = current
        }

        /// One book, or none.
        public init(only book: UUID?) {
            self.init(books: book.map { [$0] } ?? [], current: book)
        }
    }

    /// A click, with whatever was held down.
    ///
    /// ⇧ extends from the current book, ⌘ adds or removes one, neither replaces
    /// the selection — the three gestures every list on this platform has. The
    /// clicked book becomes the current one in all three cases, because
    /// clicking a book while holding ⌘ is still a statement about which book
    /// you mean. Only a book that ⌘ takes out cannot be it.
    public static func clicking(
        _ book: UUID, extending: Bool, toggling: Bool, in visible: [UUID], from old: Selection
    ) -> Selection {
        if extending, let current = old.current,
            let from = visible.firstIndex(of: current), let to = visible.firstIndex(of: book)
        {
            return Selection(books: Set(visible[min(from, to)...max(from, to)]), current: book)
        }
        guard toggling else { return Selection(only: book) }
        guard old.books.contains(book), old.books.count > 1 else {
            return Selection(books: old.books.union([book]), current: book)
        }
        let left = old.books.subtracting([book])
        guard old.current == book else { return Selection(books: left, current: old.current) }
        // `left.first` only when none of them is on screen.
        return Selection(books: left, current: next(after: book, among: left, in: visible) ?? left.first)
    }

    /// The selected book that comes after `gone` on screen, or the last one
    /// when there is none behind it.
    private static func next(after gone: UUID, among left: Set<UUID>, in visible: [UUID]) -> UUID? {
        afterRemoving(gone, from: visible.filter { $0 == gone || left.contains($0) })
    }

    /// The whole selection at once — what a table's own selection binding sets.
    ///
    /// The current book is kept if it is still in there, and otherwise it is
    /// whichever of the selected books comes first on screen: the inspector has
    /// to show one of the books that are selected, not one that is not.
    public static func replacing(with books: Set<UUID>, in visible: [UUID], from old: Selection) -> Selection {
        if let current = old.current, books.contains(current) { return Selection(books: books, current: current) }
        return Selection(books: books, current: visible.first(where: books.contains) ?? books.first)
    }

    /// A book has left the window. The one that was being looked at gives way to
    /// another selected one, or to its neighbour when it was the only one.
    public static func removing(_ book: UUID, from visible: [UUID], selected old: Selection) -> Selection {
        let left = old.books.subtracting([book])
        guard old.current == book else { return Selection(books: left, current: old.current) }
        if let other = next(after: book, among: left, in: visible) { return Selection(books: left, current: other) }
        return Selection(only: afterRemoving(book, from: visible))
    }
}
