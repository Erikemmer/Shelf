import AppKit
import ShelfCore

/// The inspector's fields, for one book and for several.
extension LibraryModel {
    // MARK: Editing the text fields

    /// Why the last edit was refused, and which field refused it.
    ///
    /// Held here rather than in the view so the message survives the field
    /// losing focus — which is exactly when it appears.
    struct FieldRejection: Equatable {
        /// `BookField.rawValue`, or `identifier:<scheme>`.
        var key: String
        var message: String
    }

    /// A finished field: ⏎ or focus lost.
    ///
    /// One write per completion, which is the whole of the debouncing this
    /// sprint needs. Sprint 2a measured 5–8 ms for a write and decided a rating
    /// did not need debouncing; a text field would have written a file per
    /// keystroke, and the answer is not a timer but the right event. A timer
    /// would still write a file in the middle of a word, and it would have to
    /// be flushed before the window closed.
    ///
    /// The rules are the core's (`BookField.apply`), so nothing about what an
    /// empty value means or how authors are separated is decided here.
    ///
    /// `books` are the ones the text was typed for. The selection may have moved
    /// on by now, so it is not asked.
    func commit(_ field: BookField, _ typed: String, for books: Set<UUID>, undoManager: UndoManager?) {
        // One book at a time. A title, a series or a description typed once and
        // written to twelve books is not an edit, it is a mistake with twelve
        // copies — so the inspector draws these read-only when several books
        // are selected, and this refuses them even if something else asks.
        //
        // Publisher, language and date are the exception (`isEditableAcrossSelection`):
        // facts a batch of books really does share.
        let edited = entries.filter { books.contains($0.id) }
        if books.count > 1 {
            commitAcrossSelection(field, typed, books: edited, undoManager: undoManager)
            return
        }
        guard let entry = edited.first else { return }
        handle(
            field.apply(typed, to: entry.book), of: typed, key: field.rawValue, entry: entry,
            undoManager: undoManager)
    }

    /// A finished field with several books selected: one write per changed
    /// book, one undo step for all of them, nothing at all when the core says
    /// the field was not really edited or any book refuses the value.
    private func commitAcrossSelection(
        _ field: BookField, _ typed: String, books: [LibraryEntry], undoManager: UndoManager?
    ) {
        switch field.applyAcross(typed, to: books.map(\.book)) {
        case .unchanged:
            if fieldRejection?.key == field.rawValue { fieldRejection = nil }
        case .rejected(let why):
            refuse(typed, key: field.rawValue, message: Loc.message(for: why), books: books)
        case .changed(let edited):
            fieldRejection = nil
            let byID = Dictionary(uniqueKeysWithValues: edited.map { ($0.id, $0) })
            edit(books, actionName: Loc.core(field.label), undoManager: undoManager) { book in
                if let new = byID[book.id] { book = new }
            }
        }
    }

    func commitIdentifier(scheme: String, value: String, for books: Set<UUID>, undoManager: UndoManager?) {
        // An ISBN belongs to one edition. Twelve books with the same one would
        // be twelve duplicates of each other.
        guard books.count == 1, let entry = entries.first(where: { books.contains($0.id) }) else { return }
        handle(
            IdentifierEdit.set(scheme: scheme, value: value, in: entry.book), of: value,
            key: "identifier:\(scheme.lowercased())", entry: entry, undoManager: undoManager)
    }

    /// Adds a tag to every selected book, in one undo step.
    ///
    /// Through `TagEdit` per book, so the canonical spelling of an existing tag
    /// wins ("Sci-Fi" typed where the library says "sci-fi") and a book that
    /// already has it is left alone rather than rewritten.
    func addTag(_ name: String, undoManager: UndoManager?) {
        let books = selectedEntries
        guard !books.isEmpty else { return }
        fieldRejection = nil
        // `TagEdit.add` per book, not a canonical spelling worked out once: the
        // rule for what a tag becomes ("Sci-Fi" typed where the library says
        // "sci-fi") lives there, and a second copy of it here would be a second
        // rule. A book that already has the tag comes back `.unchanged` and is
        // not rewritten.
        let known = knownTags
        edit(books, actionName: Loc.string("Tags"), undoManager: undoManager) { book in
            if case .changed(let edited) = TagEdit.add(name, to: book, knownTags: known) {
                book = edited
            }
        }
        tagDraft = ""
    }

    func removeTag(_ name: String, undoManager: UndoManager?) {
        edit(selectedEntries, actionName: Loc.string("Tags"), undoManager: undoManager) { book in
            book.tags.removeAll { $0 == name }
        }
    }

    /// Turns one outcome into a change, a message, or nothing at all.
    private func handle(
        _ outcome: BookFieldOutcome, of typed: String, key: String, entry: LibraryEntry,
        undoManager: UndoManager?
    ) {
        switch outcome {
        case .unchanged:
            // Not an error and not a write. Clearing the note is right: the
            // field now holds something acceptable.
            if fieldRejection?.key == key { fieldRejection = nil }
        case .rejected(let why):
            refuse(typed, key: key, message: Loc.message(for: why), books: [entry])
        case .changed(let edited):
            fieldRejection = nil
            apply(
                MetadataChange.make(from: entry.book) { $0 = edited }, to: entry,
                undoManager: undoManager)
        }
    }

    /// Says why a value was not saved: under the field while it still shows
    /// these books, and in the banner once it does not. There the text is gone
    /// with the field, so the banner repeats it.
    private func refuse(_ typed: String, key: String, message: String, books: [LibraryEntry]) {
        if isInspectorShown, selection == Set(books.map(\.id)) {
            fieldRejection = FieldRejection(key: key, message: message)
            return
        }
        let name = books.count == 1 ? books[0].book.title : Loc.count("%lld books", books.count)
        errorMessage = Loc.string("“%1$@” was not saved for %2$@: %3$@", typed, name, message)
    }

    /// Whether a field should show a note, and what it says.
    func rejection(for key: String) -> String? {
        fieldRejection?.key == key ? fieldRejection?.message : nil
    }

    // MARK: The tag field

    /// Every tag in the library, which is what completion is drawn from. The
    /// sidebar's facets already hold them, so this is not a second query.
    var knownTags: [String] { tagFacets.map(\.name) }

    func updateTagDraft(_ text: String) {
        tagDraft = text
    }

    var tagCompletions: [String] {
        // Excluding what *every* selected book already has: a tag only some of
        // them carry is still worth offering, because adding it is what
        // finishes the job.
        TagEdit.completions(
            for: tagDraft, among: knownTags,
            excluding: AcrossBooks.sharedTags(selectedEntries.map(\.book)))
    }

    // MARK: What a selection of several books shows

    /// The value every selected book shows, or `nil` for "Mixed".
    func sharedText(_ field: BookField) -> String? {
        field.sharedText(across: selectedEntries.map(\.book))
    }

    /// The same, told apart into a value, "none of them has one" and "Mixed" —
    /// which is what a row that is only read needs (`SharedValue`).
    func sharedValue(_ field: BookField) -> SharedValue {
        field.sharedValue(across: selectedEntries.map(\.book))
    }

    /// The rating every selected book has, or `nil` when they differ.
    var sharedStars: Int? { AcrossBooks.sharedStars(selectedEntries.map(\.book)) }

    var sharedReadStatus: Bool? { AcrossBooks.sharedReadStatus(selectedEntries.map(\.book)) }

    /// Tags on every selected book — removing one of these acts on all of them.
    var sharedTags: [String] { AcrossBooks.sharedTags(selectedEntries.map(\.book)) }

    /// Tags on some of them. Drawn apart from the shared ones, or removing one
    /// would quietly do nothing to most of the books.
    var mixedTags: [String] { AcrossBooks.mixedTags(selectedEntries.map(\.book)) }

    var sharedShelves: [String] { AcrossBooks.sharedShelves(selectedEntries.map(\.book)) }

    var mixedShelves: [String] { AcrossBooks.mixedShelves(selectedEntries.map(\.book)) }

    func focusTagField() {
        // The inspector has to be open for its tag field to take focus, and T
        // is a reasonable way to ask for both at once.
        isInspectorShown = true
        // The tag field lives in the inspector and owns its own focus state,
        // so the window's binding has to let go or SwiftUI is being asked for
        // two focused fields again.
        focusTarget = .elsewhere
        focusRequest += 1
        focusTagFieldRequest += 1
    }
}
