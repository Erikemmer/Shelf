import ShelfCore
import SlateKit
import SwiftUI

/// An editable value that belongs to a book: `SlateEditableBlock` and
/// `SlateEditableRow` to look at, with one difference that needs a field of
/// Shelf's own.
///
/// SlateKit's field keeps what is typed to itself until it loses the keyboard.
/// It cannot be asked to finish, and it cannot tell that the book behind it is
/// a different one, so text could be saved to the wrong book or not at all
/// (SlateKit 0.4.1, to which Shelf is pinned). This one hands every change to
/// `OpenEdit`, which the model can finish at any time.
///
/// - ⏎ or losing the keyboard finishes the field; in a field of several lines
///   ⏎ is a line break. Escape puts the old value back.
/// - A field that `wraps` shows a long value on several lines, but the value
///   stays one line: ⏎ finishes it, and a pasted line break becomes a space.
/// - When the book changes under it, the old book gets what was typed and the
///   field shows the new book's value. It keeps the keyboard, so the next key
///   is still text and not one of the window's single-key commands.
/// - A value changed from outside, by an undo say, replaces what the field
///   shows unless something has been typed.
struct BookTextField: View {
    /// The books the value belongs to, one or a whole selection.
    let books: Set<UUID>
    let value: String
    var placeholder: String = ""
    var alignment: TextAlignment = .leading
    var isMultiline = false
    var wraps = false
    var lineLimit = 6
    var font: Font = .callout
    let edit: OpenEdit
    /// Must name `books` itself, not "the selected book": it is called when the
    /// selection may have moved on.
    let onCommit: @MainActor (String) -> Void

    @State private var field = UUID()
    @State private var draft = ""
    @State private var hasAppeared = false
    @State private var isHovered = false
    @FocusState private var isFocused: Bool

    var body: some View {
        input
            .font(font)
            .foregroundStyle(Slate.textPrimary)
            .textFieldStyle(.plain)
            .multilineTextAlignment(alignment)
            .focused($isFocused)
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(background)
            .onHover { isHovered = $0 }
            .onAppear {
                // Not in `init`: a `@State` set there is discarded on the next
                // body pass.
                guard !hasAppeared else { return }
                hasAppeared = true
                draft = value
            }
            .onChange(of: books) { _, _ in show(value) }
            .onChange(of: value) { _, new in
                if !edit.isTouched(field) { show(new) }
            }
            .onChange(of: isFocused) { _, focused in
                if focused { begin(with: value) } else { edit.finish(field) }
            }
            .onDisappear { edit.finish(field) }
            .onExitCommand {
                edit.discard(field)
                draft = value
                isFocused = false
            }
            .accessibilityLabel(Text(placeholder))
    }

    @ViewBuilder
    private var input: some View {
        let prompt = placeholder.isEmpty ? nil : Text(placeholder).foregroundStyle(Slate.textSecondary)
        if isMultiline {
            TextField(placeholder, text: typed, prompt: prompt, axis: .vertical)
                .lineLimit(1...lineLimit)
        } else if wraps {
            TextField(placeholder, text: typed, prompt: prompt, axis: .vertical)
                .lineLimit(1...lineLimit)
                .onSubmit(submit)
                // A vertical field takes ⏎ for a line break.
                .onKeyPress(.return) {
                    submit()
                    return .handled
                }
        } else {
            TextField(placeholder, text: typed, prompt: prompt)
                .onSubmit(submit)
        }
    }

    private func submit() {
        edit.finish(field)
        // The keyboard stays. What is in the field now is what a further change
        // is measured against.
        begin(with: draft)
    }

    /// The draft, telling `OpenEdit` about each key as it is typed rather than
    /// a view update later: ⌘Q can come in between.
    private var typed: Binding<String> {
        Binding(
            get: { draft },
            set: { typed in
                let new = wraps ? typed.replacingOccurrences(of: "\n", with: " ") : typed
                // SwiftUI also writes the same text back when the keyboard
                // arrives or leaves. That is not typing.
                guard new != draft else { return }
                edit.type(new, into: field, value: draft, save: onCommit)
                draft = new
            })
    }

    /// Shows another value, and measures further typing against it.
    private func show(_ new: String) {
        edit.finish(field)
        draft = new
        if isFocused { begin(with: new) }
    }

    private func begin(with text: String) {
        edit.begin(field, value: text, save: onCommit)
    }

    // MARK: The look, which is SlateKit's

    /// Visible as a field only while it matters: focused, or under the pointer.
    private var background: some View {
        RoundedRectangle(cornerRadius: Slate.cornerRadius)
            .fill(fill)
            .overlay {
                RoundedRectangle(cornerRadius: Slate.cornerRadius)
                    .strokeBorder(isFocused ? Slate.accent.opacity(0.8) : Color.clear, lineWidth: 1)
            }
    }

    private var fill: Color {
        if isFocused { return Color.white.opacity(0.10) }
        if isHovered { return Color.white.opacity(0.05) }
        return .clear
    }
}

/// A name on the left and a `BookTextField` on the right, sized like
/// `SlateValueRow` so the two can sit in one column.
struct BookTextRow: View {
    let name: String
    let books: Set<UUID>
    let value: String
    var placeholder: String = ""
    var help: String?
    let edit: OpenEdit
    let onCommit: @MainActor (String) -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(name)
                .foregroundStyle(Slate.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
                // The field beside it carries the same word as its own name.
                .accessibilityHidden(true)
            Spacer(minLength: 4)
            BookTextField(
                books: books, value: value, placeholder: placeholder, alignment: .trailing, edit: edit,
                onCommit: onCommit
            )
            .accessibilityLabel(Text(name))
        }
        .font(.callout)
        .help(help ?? name)
    }
}
