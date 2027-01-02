import Foundation

/// The text that is being typed into a field of the inspector right now.
///
/// A field is saved when it is finished, by ⏎ or by losing the keyboard, and
/// for a long time the field itself was the only thing that knew what was in
/// it. So text was lost whenever the field went away first (⌘I, closing the
/// window, quitting), and it went to the wrong book when the selection moved
/// under it, because "save" meant "save to whatever is selected now".
///
/// This is the one place outside the field that knows. `save` is fixed when
/// the edit begins and names its book, and anything about to change the ground
/// under a field calls `finish` first. At most one edit is open: there is one
/// keyboard.
@MainActor
public final class OpenEdit {
    private struct Edit {
        let field: UUID
        let original: String
        var draft: String
        let save: @MainActor (String) -> Void
    }

    private var edit: Edit?

    public init() {}

    /// Whether a field has the keyboard, typed into or not.
    public var isOpen: Bool { edit != nil }

    /// Whether finishing would save something.
    public var isTouched: Bool { edit.map { $0.draft != $0.original } ?? false }

    /// Whether this field holds text that is not saved yet.
    public func isTouched(_ field: UUID) -> Bool { edit?.field == field && isTouched }

    /// A field got the keyboard. Another field's edit is finished first,
    /// because SwiftUI does not promise that the old one hears of it before the
    /// new one does. The same field again keeps the edit it has.
    public func begin(_ field: UUID, value: String, save: @escaping @MainActor (String) -> Void) {
        guard edit?.field != field else { return }
        finish()
        edit = Edit(field: field, original: value, draft: value, save: save)
    }

    /// The text changed. Begins the edit when there is none: a field that was
    /// finished from outside can keep the keyboard and be typed in again.
    public func type(
        _ draft: String, into field: UUID, value: String, save: @escaping @MainActor (String) -> Void
    ) {
        begin(field, value: value, save: save)
        edit?.draft = draft
    }

    /// Saves what was typed, if anything was, and closes the edit.
    public func finish() {
        guard let finished = edit else { return }
        // Closed first: saving changes the library, and what hears of that may
        // ask again.
        edit = nil
        if finished.draft != finished.original { finished.save(finished.draft) }
    }

    /// The same, for a field that only wants to finish its own edit.
    public func finish(_ field: UUID) {
        if edit?.field == field { finish() }
    }

    /// Escape: closes the edit and saves nothing.
    public func discard(_ field: UUID) {
        if edit?.field == field { edit = nil }
    }
}
