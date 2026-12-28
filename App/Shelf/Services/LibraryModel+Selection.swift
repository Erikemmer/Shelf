import AppKit
import ShelfCore

/// Which books are selected, and what is done with them outside Shelf.
extension LibraryModel {
    // MARK: Selection

    var selectedEntry: LibraryEntry? {
        guard let selectedBookID else { return nil }
        return visible.first { $0.id == selectedBookID } ?? entries.first { $0.id == selectedBookID }
    }

    var selectedIndex: Int? {
        guard let selectedBookID else { return nil }
        return visible.firstIndex { $0.id == selectedBookID }
    }

    /// The books an action applies to, in the order they are on screen.
    ///
    /// `visible` first so a rating applied to twelve books happens in the order
    /// somebody sees them, and `entries` afterwards for a book the filter has
    /// since hidden — a selection outliving a filter change is better than an
    /// action silently skipping part of it.
    var selectedEntries: [LibraryEntry] {
        guard !selection.isEmpty else { return [] }
        var found = visible.filter { selection.contains($0.id) }
        if found.count < selection.count {
            let missing = selection.subtracting(found.map(\.id))
            found += entries.filter { missing.contains($0.id) }
        }
        return found
    }

    /// Whether more than one book is selected — what the inspector asks before
    /// it decides between a value and "Mixed".
    var hasMultipleSelection: Bool { selection.count > 1 }

    func select(_ entry: LibraryEntry) {
        selectedBookID = entry.id
    }

    /// A click, with whatever was held down (`SelectionRule.clicking`).
    func select(_ entry: LibraryEntry, extending: Bool, toggling: Bool) {
        take(
            SelectionRule.clicking(
                entry.id, extending: extending, toggling: toggling, in: visible.map(\.id), from: wholeSelection))
    }

    /// The whole selection at once — what a table's own selection binding sets.
    func replaceSelection(_ ids: Set<UUID>) {
        guard ids != selection else { return }
        take(SelectionRule.replacing(with: ids, in: visible.map(\.id), from: wholeSelection))
    }

    func selectAll() {
        guard !visible.isEmpty else { return }
        let all = visible.map(\.id)
        take(SelectionRule.replacing(with: Set(all), in: all, from: wholeSelection))
    }

    var wholeSelection: SelectionRule.Selection {
        SelectionRule.Selection(books: selection, current: selectedBookID)
    }

    /// The current book first: its own `didSet` means "one book is selected
    /// now", which is right for an arrow key and wrong for a ⇧-click.
    func take(_ new: SelectionRule.Selection) {
        selectedBookID = new.current
        selection = new.books
    }

    func selectNext() {
        move(by: 1)
    }

    func selectPrevious() {
        move(by: -1)
    }

    func selectRowBelow() {
        move(by: SelectionRule.rowStep(mode: viewMode, gridColumns: gridColumns))
    }

    func selectRowAbove() {
        move(by: -SelectionRule.rowStep(mode: viewMode, gridColumns: gridColumns))
    }

    func selectFirst() {
        selectedBookID = visible.first?.id
    }

    func selectLast() {
        selectedBookID = visible.last?.id
    }

    func move(by offset: Int) {
        guard !visible.isEmpty else { return }
        noteInteraction()
        let current = selectedIndex ?? 0
        let next = min(max(current + offset, 0), visible.count - 1)
        selectedBookID = visible[next].id
    }

    func selectionChanged() {
        warmVisible()
    }

    // MARK: Actions on the selection

    /// Shows one of a book's files in the Finder – the file, not the folder.
    func revealInFinder(_ format: BookFormat, of entry: LibraryEntry) {
        guard let library else { return }
        let url = library.root
            .appendingPathComponent(entry.folder, isDirectory: true)
            .appendingPathComponent(format.fileName)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// Hands one particular file to whatever reads it. Shelf is not a reader
    /// (CONCEPT §1); the file is opened and never modified.
    func open(_ format: BookFormat, of entry: LibraryEntry) {
        guard let library else { return }
        let url = library.root
            .appendingPathComponent(entry.folder, isDirectory: true)
            .appendingPathComponent(format.fileName)
        NSWorkspace.shared.open(url)
    }

    func revealSelectedInFinder() {
        if let selectedEntry { revealInFinder(selectedEntry) }
    }

    func revealInFinder(_ entry: LibraryEntry) {
        guard let library else { return }
        let folder = library.root.appendingPathComponent(entry.folder, isDirectory: true)
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: folder.path)
    }

    /// Opens the book in whatever app the system uses for its format.
    ///
    /// Shelf is not a reader (CONCEPT §1), so this hands the file to Books,
    /// Preview or whatever the user prefers. The file is opened, never modified.
    func openSelectedInDefaultApp() {
        guard let library, let entry = selectedEntry, let format = entry.preferredFormat else { return }
        let url = library.root
            .appendingPathComponent(entry.folder, isDirectory: true)
            .appendingPathComponent(format.fileName)
        NSWorkspace.shared.open(url)
    }

    /// Quick Look over the selected book (␣).
    ///
    /// The *first* of a multiple selection: a space bar over twenty books is a
    /// question about one of them. What it shows is `QuickLookPreview`'s
    /// decision — the file itself for a PDF or a comic, the cover already on
    /// disk for an EPUB or a MOBI, which macOS cannot preview at all.
    func quickLookSelection() {
        guard let library, let entry = selectedEntry else { return }
        QuickLookPreview.shared.toggle(entry, in: library)
    }
}
