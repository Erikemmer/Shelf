import ShelfCore
import SlateKit
import SwiftUI

/// "“KOReader” wants to connect over WLAN." — asked in the window rather than
/// in the sidebar, whose Devices section lies below every author and can be
/// hidden altogether. Until the answer is yes, the device appears nowhere and
/// nothing can be sent to it.
struct WirelessGuestAlert: ViewModifier {
    @Environment(LibraryModel.self) private var model

    /// A window shows no alert over its own sheet. The sync sheet is the one
    /// that says "Waiting for KOReader", so it asks by itself.
    private var guest: WirelessAdmission.Guest? {
        model.syncingSavedDeviceID == nil ? model.devices.waitingWirelessDevice : nil
    }

    func body(content: Content) -> some View {
        content.alert(
            guest.map { WirelessGuestQuestion.title(for: $0) } ?? "",
            isPresented: Binding(get: { guest != nil }, set: { _ in }), presenting: guest
        ) { guest in
            Button(Loc.string("Allow")) { model.devices.allowWirelessDevice(guest) }
            Button(Loc.string("Refuse"), role: .cancel) { model.devices.refuseWirelessDevice(guest) }
        } message: { _ in
            Text(WirelessGuestQuestion.advice)
        }
    }
}

/// The same question inside a sheet, which would cover the alert.
struct WirelessGuestQuestion: View {
    @Environment(LibraryModel.self) private var model

    static func title(for guest: WirelessAdmission.Guest) -> String {
        Loc.string("“%@” wants to connect over WLAN.", guest.name)
    }

    static var advice: String {
        Loc.string("Shelf will send it the books you choose. Only allow a device you have just connected yourself.")
    }

    var body: some View {
        if let guest = model.devices.waitingWirelessDevice {
            VStack(alignment: .leading, spacing: 6) {
                Text(Self.title(for: guest))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Slate.textPrimary)
                Text(Self.advice)
                    .font(.caption)
                    .foregroundStyle(Slate.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button(Loc.string("Refuse")) { model.devices.refuseWirelessDevice(guest) }
                    Button(Loc.string("Allow")) { model.devices.allowWirelessDevice(guest) }
                }
            }
        }
    }
}
