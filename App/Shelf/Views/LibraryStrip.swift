import SlateKit
import SwiftUI

/// How the controls above the books share the width there is.
///
/// Its own view, without the model, so that a test can give it a width and ask
/// whether it fits (ADR 0023). It has to: a strip wider than its column pushes
/// the whole window out on both sides, and the sidebar and the inspector lose
/// their text at the edges.
struct LibraryStrip<Mode: View, Sort: View, Device: View, Size: View, Search: View>: View {
    let title: String
    @ViewBuilder let mode: Mode
    @ViewBuilder let sort: Sort
    @ViewBuilder let device: Device
    @ViewBuilder let coverSize: Size
    @ViewBuilder let search: Search

    var body: some View {
        HStack(spacing: 12) {
            mode.frame(width: 72)
            sort.frame(minWidth: 110, maxWidth: 150)
            // The words go before anything is pushed out of the window. The
            // symbols keep the whole sentence as their help and their name.
            ViewThatFits(in: .horizontal) {
                device.labelStyle(.titleAndIcon)
                device.labelStyle(.iconOnly)
            }
            .lineLimit(1)
            .layoutPriority(1)
            Spacer(minLength: 8)
            Text(title)
                .font(.callout)
                .foregroundStyle(Slate.textSecondary)
                .lineLimit(1)
                // Otherwise it is a bare word in the middle of a strip full of
                // controls, and nothing says it is what the window is showing.
                .accessibilityLabel(Loc.string("Showing"))
                .accessibilityValue(title)
            Spacer(minLength: 8)
            coverSize.frame(minWidth: 60, maxWidth: 110)
            search.frame(minWidth: 120, maxWidth: 200)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Slate.panelBackground)
    }
}

/// The two things to do with the reader that is connected.
struct DeviceButtons: View {
    let name: String
    let bookCount: Int
    let isWireless: Bool
    let canSend: Bool
    let show: () -> Void
    let send: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: show) {
                Label(
                    "\(Loc.string("On “%@”", name)) (\(bookCount))",
                    systemImage: isWireless ? "wifi" : "ipad.and.iphone")
            }
            .buttonStyle(.bordered)
            .help(Loc.string("Show What Is on “%@”…", name))

            Button(action: send) {
                Label(Loc.string("Send to “%@”", name), systemImage: "paperplane.fill")
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canSend)
            .help(Loc.string("Send Selected Books to “%@”", name))
        }
        .controlSize(.small)
    }
}
