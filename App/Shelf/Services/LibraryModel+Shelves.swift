import AppKit
import ShelfCore

/// The shelves, and which books stand on them.
extension LibraryModel {
    // MARK: Shelves

    /// The shelves, as `library.json` holds them.
    ///
    /// Derived from the descriptor rather than kept beside it: two copies of a
    /// tree are two trees that will differ, and the descriptor is the one that
    /// gets written to disk.
    var shelfTree: ShelfTree { ShelfTree(descriptor?.shelves ?? []) }

    func toggleCollapsed(_ id: UUID) {
        if collapsedShelves.contains(id) {
            collapsedShelves.remove(id)
        } else {
            collapsedShelves.insert(id)
        }
    }

    /// The rows the sidebar draws: every shelf whose parents are all open.
    var visibleShelfRows: [(shelf: Shelf, depth: Int, hasChildren: Bool)] {
        let tree = shelfTree
        var hidden: Set<UUID> = []
        return tree.inDrawnOrder().compactMap { row in
            if let parent = row.shelf.parentID, hidden.contains(parent) {
                hidden.insert(row.shelf.id)
                return nil
            }
            if collapsedShelves.contains(row.shelf.id) { hidden.insert(row.shelf.id) }
            return (row.shelf, row.depth, !tree.children(of: row.shelf.id).isEmpty)
        }
    }

    /// How many books stand on a shelf, counting the shelves inside it.
    ///
    /// Counted over the entries in memory rather than asked of the index. Every
    /// book already carries its shelves, so this is one pass over a few
    /// thousand values — measured well under a millisecond at 5 000 books — and
    /// it cannot lag behind an edit the way a cached count can. The sidebar's
    /// number is therefore right the moment a book is dropped on a shelf, which
    /// is the whole point of drawing it.
    func shelfCount(_ path: String) -> Int {
        entries.count { LibraryFilter.stands($0.book, on: path) }
    }

    func shelfCount(_ shelf: Shelf) -> Int {
        shelfTree.storedPath(of: shelf.id).map(shelfCount) ?? 0
    }

    /// Adds a shelf and answers its id, so the sidebar can put the new row
    /// straight into its rename field — the Finder's "untitled folder" gesture,
    /// and the reason there is no dialog to fill in first.
    ///
    /// `nil` when the name was refused; the reason is in `errorMessage`.
    @discardableResult
    func addShelf(named name: String, under parent: UUID? = nil) -> UUID? {
        switch ShelfEdit.add(name: name, under: parent, to: shelfTree) {
        case .failure(let why):
            errorMessage = Loc.message(for: why)
            return nil
        case .success(let made):
            // A new shelf inside a folded one would be invisible, which reads
            // as "nothing happened".
            if let parent { collapsedShelves.remove(parent) }
            guard write(ShelfStep(from: shelfTree, to: made.tree)) else { return nil }
            errorMessage = nil
            return made.id
        }
    }

    /// "New Shelf", "New Shelf 2", … – the first name that is free among the
    /// shelf's sisters, so adding two in a row is not a refusal.
    func freeShelfName(under parent: UUID?) -> String {
        let base = Loc.string("New Shelf")
        let tree = shelfTree
        if ShelfEdit.check(name: base, under: parent, in: tree) == nil { return base }
        for number in 2...99 where ShelfEdit.check(name: "\(base) \(number)", under: parent, in: tree) == nil {
            return "\(base) \(number)"
        }
        return base
    }

    /// Renames a shelf, and rewrites every book that stands on it or on one of
    /// its children.
    ///
    /// The books have to be rewritten because a stored path is only a name:
    /// nothing in `Fiction/Sci-Fi` says *which* shelf it is, so a rename that
    /// only changed `library.json` would leave every book pointing at a shelf
    /// that no longer exists — and the next rebuild would put them all back on
    /// the old one.
    func renameShelf(_ id: UUID, to name: String, undoManager: UndoManager?) {
        let before = shelfTree
        switch ShelfEdit.rename(id, to: name, in: before) {
        case .failure(let why):
            errorMessage = Loc.message(for: why)
        case .success(let after):
            apply(before, after, moving: id, actionName: Loc.string("Rename Shelf"), undoManager: undoManager)
        }
    }

    func moveShelf(_ id: UUID, under parent: UUID?, undoManager: UndoManager?) {
        let before = shelfTree
        switch ShelfEdit.move(id, under: parent, in: before) {
        case .failure(let why):
            errorMessage = Loc.message(for: why)
        case .success(let after):
            apply(before, after, moving: id, actionName: Loc.string("Move Shelf"), undoManager: undoManager)
        }
    }

    /// What a confirmation has to say before a shelf is removed: its name and
    /// how many books would come off it. **No book is deleted** — a shelf is a
    /// grouping, and removing one removes the grouping.
    func removalWarning(for id: UUID) -> (name: String, path: String, books: Int)? {
        let tree = shelfTree
        guard let shelf = tree.shelf(id), let path = tree.storedPath(of: id) else { return nil }
        return (shelf.name, path, shelfCount(path))
    }

    func removeShelf(_ id: UUID, undoManager: UndoManager?) {
        let before = shelfTree
        let after = ShelfEdit.remove(id, from: before)
        let affected = entries.filter { entry in
            ShelfEdit.pathsAfterRemoving(id, from: entry.book.shelves, in: before) != entry.book.shelves
        }
        let changes = affected.map { entry in
            (
                entry,
                MetadataChange.make(from: entry.book) {
                    $0.shelves = ShelfEdit.pathsAfterRemoving(id, from: $0.shelves, in: before)
                }
            )
        }
        commitShelfChange(
            tree: after, previousTree: before, changes: changes, actionName: Loc.string("Delete Shelf"),
            undoManager: undoManager)
    }

    /// A rename or a move: the tree changes, and every book whose path changed
    /// is rewritten with it.
    func apply(
        _ before: ShelfTree, _ after: ShelfTree, moving id: UUID, actionName: String,
        undoManager: UndoManager?
    ) {
        let changes =
            entries
            .compactMap { entry -> (LibraryEntry, MetadataChange)? in
                let moved = ShelfEdit.pathsAfterMoving(
                    id, from: entry.book.shelves, before: before, after: after)
                guard moved != entry.book.shelves else { return nil }
                return (entry, MetadataChange.make(from: entry.book) { $0.shelves = moved })
            }
        commitShelfChange(
            tree: after, previousTree: before, changes: changes, actionName: actionName,
            undoManager: undoManager)
    }

    /// The tree and the books it moved, as one thing on the undo stack.
    ///
    /// One ⌘Z has to put both back. Undoing the tree without the books would
    /// leave the books on a shelf that is there again under a different name;
    /// undoing the books without the tree would leave them pointing at a shelf
    /// that is not.
    private func commitShelfChange(
        tree: ShelfTree, previousTree: ShelfTree, changes: [(LibraryEntry, MetadataChange)],
        actionName: String, undoManager: UndoManager?
    ) {
        // The books only if the tree was saved: they would name a shelf that is
        // gone with the next start.
        let step = ShelfStep(from: previousTree, to: tree)
        guard write(step) else { return }
        undoManager?.beginUndoGrouping()
        record(undo: step.reversed, redo: step, named: nil, on: undoManager) { model, _, step in
            model.write(step)
        }
        let named = Self.actionName(actionName, books: changes.count)
        beginBatch(changes, actionName: named, undoManager: undoManager)
        undoManager?.setActionName(named)
        undoManager?.endUndoGrouping()
        errorMessage = nil
    }

    /// A change to the shelves as what it changes, not as the tree it leads to:
    /// an import may add shelves between the step and its ⌘Z (`ShelfEdit.carry`).
    private struct ShelfStep: Sendable {
        var from: ShelfTree
        var to: ShelfTree
        var reversed: ShelfStep { ShelfStep(from: to, to: from) }
    }

    /// `library.json` first, then the index — the same order as everything
    /// else, because the file is the truth and the index is a cache of it.
    ///
    /// The index's turn comes in the same line as the books' writes, so that a
    /// renamed shelf is there before the first book that stands on it is saved.
    /// Answers whether the file was written.
    private func write(_ step: ShelfStep) -> Bool {
        guard var descriptor, let library, let index else { return false }
        do {
            descriptor = try library.update(descriptor) {
                $0.shelves = ShelfEdit.carry(from: step.from, to: step.to, into: $0.shelfTree).shelves
            }
        } catch {
            show(error, doing: Loc.string("save the shelves"))
            return false
        }
        self.descriptor = descriptor
        let written = descriptor.shelves
        pendingWrites.enqueue {
            // As they are when this has its turn: a rebuild before it may have
            // added a shelf that only the books remembered.
            let now = self.index === index ? self.descriptor?.shelves : nil
            do {
                try await index.saveShelves(now ?? written)
            } catch {
                self.show(error, doing: Loc.string("save the shelves"))
            }
        }
        return true
    }

    // MARK: Putting books on shelves

    /// Adds books to a shelf. One undo step for however many books it is.
    func addToShelf(_ shelfID: UUID, books: [LibraryEntry], undoManager: UndoManager?) {
        guard let path = shelfTree.storedPath(of: shelfID) else { return }
        edit(books, actionName: Loc.string("Add to Shelf"), undoManager: undoManager) { book in
            guard !book.shelves.contains(path) else { return }
            book.shelves = (book.shelves + [path]).sorted()
        }
    }

    func removeFromShelf(_ path: String, books: [LibraryEntry], undoManager: UndoManager?) {
        edit(books, actionName: Loc.string("Remove from Shelf"), undoManager: undoManager) { book in
            book.shelves.removeAll { $0 == path }
        }
    }

    /// One edit across any number of books, as one thing on the undo stack.
    ///
    /// The shape every multiple-selection action uses: build a change per book,
    /// skip the ones it changes nothing for, and write the lot as one batch,
    /// named for how many books it touched — "Add to Shelf (12 books)" says
    /// what ⌘Z is about to undo.
    func edit(
        _ books: [LibraryEntry], actionName: String, undoManager: UndoManager?,
        _ change: (inout Book) -> Void
    ) {
        let changes = books.compactMap { entry -> (LibraryEntry, MetadataChange)? in
            let made = MetadataChange.make(from: entry.book, change)
            return made.isEmpty ? nil : (entry, made)
        }
        beginBatch(
            changes, actionName: Self.actionName(actionName, books: changes.count), undoManager: undoManager)
    }

    /// "Rating", or "Rating (12 books)": what ⌘Z is about to undo.
    static func actionName(_ name: String, books: Int) -> String {
        books > 1 ? Loc.string("%1$@ (%2$@)", name, Loc.count("%lld books", books)) : name
    }
}
