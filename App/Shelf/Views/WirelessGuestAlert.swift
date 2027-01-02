import SlateKit
import SwiftUI

/// "“KOReader” wants to connect over WLAN." — asked in the window rather than
/// in the sidebar, whose Devices section lies below every author and can be
/// hidden altogether. Until the answer is yes, the device appears nowhere and
/// nothing can be sent to it.
struct WirelessGuestAlert: ViewModifier {
    @Environment(LibraryModel.self) private var model

    func body(content: Content) -> some View {
        content.alert(
            model.devices.waitingWirelessDevice.map { Loc.string("“%@” wants to connect over WLAN.", $0) } ?? "",
            isPresented: Binding(get: { model.devices.waitingWirelessDevice != nil }, set: { _ in })
        ) {
            Button(Loc.string("Allow")) { model.devices.allowWaitingWirelessDevice() }
            Button(Loc.string("Refuse"), role: .cancel) { model.devices.refuseWaitingWirelessDevice() }
        } message: {
            Text(
                Loc.string(
                    "Shelf will send it the books you choose. Only allow a device you have just connected yourself."))
        }
    }
}
