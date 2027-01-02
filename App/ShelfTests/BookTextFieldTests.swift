import AppKit
import Observation
import ShelfCore
import SlateKit
import SwiftUI
import XCTest

/// The inspector's text field in a real window, typed into through AppKit: what
/// is typed goes to the book it was typed for, and is never lost.
///
/// The window is never put on screen, and nothing of the app itself runs
/// (docs/adr/0023-…).
@MainActor
final class BookTextFieldTests: XCTestCase {
    /// Two books and what the inspector would have saved to them.
    @MainActor @Observable
    final class Inspected {
        let first = UUID()
        let second = UUID()
        var titles: [UUID: String] = [:]
        var selected: UUID
        var isShown = true
        var wraps = false
        var saved: [String] = []
        @ObservationIgnored let edit = OpenEdit()

        init() {
            selected = first
            titles = [first: "Alpha", second: "Beta"]
        }

        func save(_ text: String, for book: UUID) {
            saved.append("\(text) -> \(book == first ? "first" : "second")")
            titles[book] = text
        }
    }

    struct Panel: View {
        let inspected: Inspected

        var body: some View {
            VStack {
                if inspected.isShown {
                    let book = inspected.selected
                    BookTextField(
                        books: [book], value: inspected.titles[book] ?? "", wraps: inspected.wraps,
                        edit: inspected.edit
                    ) { inspected.save($0, for: book) }
                }
                Text(verbatim: "the rest of the window")
            }
            .frame(width: 300, height: 120)
        }
    }

    private var window: NSWindow!
    private var inspected: Inspected!

    override func setUp() async throws {
        inspected = Inspected()
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 120), styleMask: [.titled, .closable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Panel(inspected: inspected))
        settle()
    }

    override func tearDown() async throws {
        window.close()
        window = nil
    }

    /// Lets SwiftUI take in what happened.
    private func settle() {
        for _ in 0..<5 { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    private func textField(in view: NSView? = nil) -> NSTextField? {
        guard let view = view ?? window.contentView else { return nil }
        if let field = view as? NSTextField, field.isEditable { return field }
        return view.subviews.lazy.compactMap { self.textField(in: $0) }.first
    }

    private func putCursorInField() throws {
        let field = try XCTUnwrap(textField(), "no text field in the window")
        XCTAssertTrue(window.makeFirstResponder(field))
        settle()
    }

    private func editor() throws -> NSTextView {
        try XCTUnwrap(window.firstResponder as? NSTextView, "the field does not have the keyboard")
    }

    private func type(_ text: String) throws {
        let editor = try editor()
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        settle()
    }

    private func leaveField() {
        window.makeFirstResponder(nil)
        settle()
    }

    func testLeavingTheFieldSaves() throws {
        try putCursorInField()
        try type("Alpha, revised")
        XCTAssertEqual(inspected.saved, [])
        leaveField()
        XCTAssertEqual(inspected.saved, ["Alpha, revised -> first"])
    }

    func testAnotherBookWithNothingTypedSavesNothing() throws {
        try putCursorInField()
        inspected.selected = inspected.second
        settle()
        leaveField()
        XCTAssertEqual(inspected.saved, [])
        XCTAssertEqual(textField()?.stringValue, "Beta")
    }

    func testTextGoesToTheBookItWasTypedFor() throws {
        try putCursorInField()
        try type("Alpha, revised")
        inspected.selected = inspected.second
        settle()
        XCTAssertEqual(inspected.saved, ["Alpha, revised -> first"])
        // The field keeps the keyboard and shows the new book, and typing on
        // is typing into that one.
        XCTAssertEqual(try editor().string, "Beta")
        try type("Beta, revised")
        leaveField()
        XCTAssertEqual(inspected.saved, ["Alpha, revised -> first", "Beta, revised -> second"])
    }

    func testHidingTheInspectorSaves() throws {
        try putCursorInField()
        try type("Alpha, revised")
        inspected.isShown = false
        settle()
        XCTAssertEqual(inspected.saved, ["Alpha, revised -> first"])
    }

    /// Quitting and closing the window do not wait for the view: the model
    /// finishes the edit itself.
    func testFinishingFromOutsideSavesAtOnceAndOnce() throws {
        try putCursorInField()
        try type("Alpha, revised")
        inspected.edit.finish()
        XCTAssertEqual(inspected.saved, ["Alpha, revised -> first"])
        settle()
        leaveField()
        XCTAssertEqual(inspected.saved, ["Alpha, revised -> first"])
    }

    func testAValueChangedOutsideShowsUnlessSomethingWasTyped() throws {
        try putCursorInField()
        inspected.titles[inspected.first] = "Undone"
        settle()
        XCTAssertEqual(try editor().string, "Undone")
        try type("Typed")
        inspected.titles[inspected.first] = "Fetched"
        settle()
        XCTAssertEqual(try editor().string, "Typed")
        leaveField()
        XCTAssertEqual(inspected.saved, ["Typed -> first"])
    }

    func testEscapePutsTheOldValueBack() throws {
        try putCursorInField()
        try type("Alpha, revised")
        try editor().doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        settle()
        leaveField()
        XCTAssertEqual(inspected.saved, [])
        XCTAssertEqual(textField()?.stringValue, "Alpha")
    }

    func testReturnSavesOnceAndKeepsTheField() throws {
        try putCursorInField()
        try type("Alpha, revised")
        try editor().doCommand(by: #selector(NSResponder.insertNewline(_:)))
        settle()
        XCTAssertEqual(inspected.saved, ["Alpha, revised -> first"])
        leaveField()
        XCTAssertEqual(inspected.saved, ["Alpha, revised -> first"])
    }

    // MARK: A long title, on more than one line

    private func wrap() {
        inspected.wraps = true
        settle()
    }

    private func press(_ key: String, code: UInt16) throws {
        let event = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
        window.sendEvent(event)
        settle()
    }

    func testALongTitleIsShownWhole() throws {
        wrap()
        let short = try XCTUnwrap(textField()).frame.height
        inspected.titles[inspected.first] = "Wenn das die Lösung ist, will ich mein Problem zurück haben"
        settle()
        XCTAssertGreaterThan(try XCTUnwrap(textField()).frame.height, short * 1.5)
    }

    func testReturnInALongTitleSavesAndBreaksNoLine() throws {
        wrap()
        try putCursorInField()
        try type("Alpha, revised")
        try press("\r", code: 36)
        XCTAssertEqual(inspected.saved, ["Alpha, revised -> first"])
        XCTAssertEqual(try editor().string, "Alpha, revised")
        leaveField()
        XCTAssertEqual(inspected.saved, ["Alpha, revised -> first"])
    }

    func testAPastedLineBreakInATitleBecomesASpace() throws {
        wrap()
        try putCursorInField()
        try type("Alpha\nrevised")
        leaveField()
        XCTAssertEqual(inspected.saved, ["Alpha revised -> first"])
    }
}
