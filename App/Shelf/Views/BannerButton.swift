import SlateKit
import SwiftUI

/// A banner that does something when it is clicked.
///
/// A button and not a tap gesture on the banner, which is what every one of
/// them was: a gesture is out of reach of the keyboard, and VoiceOver reads the
/// text without saying that anything can be done with it.
struct BannerButton: View {
    let message: String
    var tint: Color = Slate.deny
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            SlateBanner(message, tint: tint)
        }
        .buttonStyle(.plain)
        .help(help)
    }
}
