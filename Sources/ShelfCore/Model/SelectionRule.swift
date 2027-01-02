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
}
