import AppKit
import SwiftUI
import XCTest

/// The strip above the books fits into its column. A strip that does not makes
/// the window cut off the text at its left and right edge.
@MainActor
final class LibraryStripTests: XCTestCase {
    /// What is left for the middle column in the smallest window: 1100 points
    /// less the sidebar, the inspector and the two lines between them.
    private static let narrowest: CGFloat = 1_100 - Theme.sidebarWidth - Theme.inspectorWidth - 2

    @MainActor private final class Measured {
        var strip: CGFloat = 0
        var device: CGFloat = 0
    }

    private func measure(width: CGFloat, device name: String?) -> Measured {
        let measured = Measured()
        let strip = LibraryStrip(title: "In keinem Regal") {
            Color.gray
        } sort: {
            Menu("Hinzugefügt ↓") { Button("Titel") {} }.menuStyle(.borderlessButton)
        } device: {
            if let name {
                DeviceButtons(name: name, bookCount: 387, isWireless: true, canSend: true, show: {}, send: {})
                    .background(Self.reader { measured.device = $0 })
            }
        } coverSize: {
            Slider(value: .constant(0.5))
        } search: {
            TextField("Suchen", text: .constant(""))
        }
        .background(Self.reader { measured.strip = $0 })
        .frame(width: width, height: 60)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 60), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: strip)
        for _ in 0..<5 { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        window.close()
        return measured
    }

    private static func reader(_ note: @escaping (CGFloat) -> Void) -> some View {
        GeometryReader { geometry in
            Color.clear
                .onAppear { note(geometry.size.width) }
                .onChange(of: geometry.size.width) { _, new in note(new) }
        }
    }

    func testFitsTheSmallestWindow() {
        XCTAssertEqual(measure(width: Self.narrowest, device: nil).strip, Self.narrowest, accuracy: 0.5)
    }

    func testFitsTheSmallestWindowWithAReaderConnected() {
        let measured = measure(width: Self.narrowest, device: "PocketBook InkPad Color 3")
        XCTAssertEqual(measured.strip, Self.narrowest, accuracy: 0.5)
        XCTAssertGreaterThan(measured.device, 40, "the two buttons are still there")
    }

    /// The window Erik had open, 1244 points wide.
    func testFitsAnOrdinaryWindowWithAReaderConnected() {
        XCTAssertEqual(measure(width: 742, device: "PocketBook InkPad Color 3").strip, 742, accuracy: 0.5)
    }

    func testTheButtonsKeepTheirWordsWhereThereIsRoom() {
        let measured = measure(width: 1_400, device: "PocketBook InkPad Color 3")
        XCTAssertEqual(measured.strip, 1_400, accuracy: 0.5)
        XCTAssertGreaterThan(measured.device, 250)
    }
}
