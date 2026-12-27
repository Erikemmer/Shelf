import ShelfCore
import SlateKit
import SwiftUI
import UniformTypeIdentifiers

/// The sidebar's *Devices* section: saved reader selections (for syncing via
/// Calibre Wireless / KOReader or USB) plus currently connected devices.
struct DevicesSection: View {
    @Environment(LibraryModel.self) private var model

    @State private var isCreatingDevice = false
    @State private var newDeviceName = ""
    @State private var renamingDevice: SavedDevice?
    @State private var renameDraft = ""
    @State private var deletingDevice: SavedDevice?

    var body: some View {
        Group {
            header
            if let name = model.devices.waitingWirelessDevice { guestRow(name) }
            if model.devices.isWirelessPortTaken {
                Text(Loc.string("KOReader cannot reach Shelf: port 9090 could not be opened. Calibre may be using it."))
                    .font(.caption2)
                    .foregroundStyle(Slate.textSecondary)
                    .padding(.horizontal, 12)
            }
            ForEach(model.savedDevices) { saved in
                savedDeviceRow(for: saved)
            }
            if model.devices.devices.isEmpty {
                if model.savedDevices.isEmpty {
                    Text(SidebarSection.devices.emptyNote)
                        .font(.caption2)
                        .foregroundStyle(Slate.textSecondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 2)
                }
                if let address = model.devices.wirelessAddressHint {
                    Text("KOReader WLAN: \(address)")
                        .font(.caption2)
                        .foregroundStyle(Slate.textSecondary)
                        .textSelection(.enabled)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 2)
                }
            } else {
                ForEach(model.devices.devices) { device in
                    row(for: device)
                }
            }
        }
        .alert(Loc.string("New Device"), isPresented: $isCreatingDevice) {
            TextField(Loc.string("Device name"), text: $newDeviceName)
            Button(Loc.string("Create")) {
                model.createSavedDevice(name: newDeviceName)
                newDeviceName = ""
            }
            Button(Loc.string("Cancel"), role: .cancel) { newDeviceName = "" }
        } message: {
            Text(Loc.string("Create a device to collect books and sync them over WLAN (KOReader) or USB."))
        }
        .alert(
            renamingDevice.map { Loc.string("Rename “%@”", $0.name) } ?? "",
            isPresented: Binding(
                get: { renamingDevice != nil },
                set: { if !$0 { renamingDevice = nil } })
        ) {
            TextField(Loc.string("Device name"), text: $renameDraft)
            Button(Loc.string("Save")) {
                if let dev = renamingDevice {
                    model.renameSavedDevice(dev.id, to: renameDraft)
                }
                renamingDevice = nil
            }
            Button(Loc.string("Cancel"), role: .cancel) { renamingDevice = nil }
        }
        .confirmationDialog(
            deletingDevice.map { Loc.string("Remove device “%@”?", $0.name) } ?? "",
            isPresented: Binding(
                get: { deletingDevice != nil },
                set: { if !$0 { deletingDevice = nil } }),
            titleVisibility: .visible
        ) {
            Button(Loc.string("Remove Device"), role: .destructive) {
                if let dev = deletingDevice { model.deleteSavedDevice(dev.id) }
                deletingDevice = nil
            }
            Button(Loc.string("Cancel"), role: .cancel) { deletingDevice = nil }
        } message: {
            Text(
                Loc.string(
                    "The books stay in your library and on your reader. Only this saved device selection is removed."))
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            SlateSidebarSection(SidebarSection.devices.title)
            Spacer(minLength: 0)
            Button {
                model.devices.setWirelessEnabled(!model.devices.isWirelessEnabled)
            } label: {
                Image(systemName: model.devices.isWirelessEnabled ? "wifi" : "wifi.slash")
                    .font(.caption2)
            }
            .buttonStyle(.plain)
            .focusable()
            .foregroundStyle(model.devices.isWirelessEnabled ? Slate.accent : Slate.textSecondary)
            .help(
                model.devices.isWirelessEnabled
                    ? Loc.string("KOReader WLAN enabled — click to turn off")
                    : Loc.string("KOReader WLAN disabled — click to turn on")
            )
            .accessibilityLabel(
                model.devices.isWirelessEnabled
                    ? Loc.string("Disable KOReader WLAN")
                    : Loc.string("Enable KOReader WLAN")
            )

            Button {
                newDeviceName = Loc.string("Kindle")
                isCreatingDevice = true
            } label: {
                Image(systemName: "plus").font(.caption2)
            }
            .buttonStyle(.plain)
            .focusable()
            .foregroundStyle(Slate.textSecondary)
            .help(Loc.string("New Device"))
            .accessibilityLabel(Loc.string("New Device"))
            .padding(.trailing, 12)
        }
    }

    /// Nothing is shown of a wireless device, and nothing sent to it, until
    /// somebody has said here that it is theirs.
    private func guestRow(_ name: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(Loc.string("“%@” wants to connect over WLAN.", name))
                .font(.caption)
                .foregroundStyle(Slate.textPrimary)
            HStack(spacing: 8) {
                Button(Loc.string("Allow")) { model.devices.allowWaitingWirelessDevice() }
                Button(Loc.string("Refuse")) { model.devices.refuseWaitingWirelessDevice() }
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }

    // MARK: Saved device row

    private func savedDeviceRow(for saved: SavedDevice) -> some View {
        let target = model.devices.preferredSyncTarget
        let isConnected = target != nil
        let isActive = model.filter.savedDeviceID == saved.id
        let bookCount = saved.bookIDs.count
        let statusText: String = {
            if let target {
                return target.isWireless ? Loc.string("Connected via WLAN") : Loc.string("Connected via USB")
            }
            return model.devices.isWirelessEnabled ? Loc.string("Offline") : Loc.string("WLAN off")
        }()

        return SlateSidebarRow(
            icon: isConnected ? "wifi" : "ipad.and.iphone",
            count: bookCount,
            isActive: isActive,
            help: Loc.string("Show selection for “%@” — drop books here to add them", saved.name),
            title: {
                VStack(alignment: .leading, spacing: 1) {
                    Text(saved.name)
                        .foregroundStyle(Slate.textPrimary)
                        .lineLimit(1)
                    Text(statusText)
                        .font(.caption2)
                        .foregroundStyle(isConnected ? Slate.accent : Slate.textSecondary)
                        .lineLimit(1)
                }
            },
            accessory: {
                Button {
                    model.devices.resetSyncPhase()
                    model.syncingSavedDeviceID = saved.id
                } label: {
                    Image(systemName: "arrow.triangle.2.circlepath").font(.caption2)
                }
                .buttonStyle(.plain)
                .foregroundStyle(isConnected ? Slate.accent : Slate.textSecondary)
                .help(Loc.string("Sync “%@”…", saved.name))
                .accessibilityLabel(Loc.string("Sync “%@”…", saved.name))
            },
            action: { _ in
                model.filter = LibraryFilter(
                    collection: .all,
                    savedDeviceID: saved.id,
                    savedDeviceName: saved.name)
            }
        )
        .dropDestination(for: String.self) { items, _ in
            let ids = items.compactMap(UUID.init(uuidString:))
            guard !ids.isEmpty else { return false }
            model.addBooks(ids, toSavedDevice: saved.id)
            return true
        }
        .contextMenu {
            Button(Loc.string("Sync “%@”…", saved.name)) {
                model.devices.resetSyncPhase()
                model.syncingSavedDeviceID = saved.id
            }
            if !model.selection.isEmpty {
                Button(Loc.string("Add Selected Books to “%@”", saved.name)) {
                    model.addBooks(Array(model.selection), toSavedDevice: saved.id)
                }
            }
            Divider()
            Toggle(
                Loc.string("Remove unselected books on sync"),
                isOn: Binding(
                    get: { saved.removeUnselectedOnSync },
                    set: { model.setRemoveUnselectedOnSync($0, for: saved.id) }
                )
            )
            Divider()
            Button(Loc.string("Rename…")) {
                renameDraft = saved.name
                renamingDevice = saved
            }
            Button(Loc.string("Remove Device…"), role: .destructive) {
                deletingDevice = saved
            }
        }
    }

    // MARK: Connected hardware/wireless device row

    private func row(for device: ConnectedDevice) -> some View {
        SlateSidebarRow(
            icon: icon(for: device),
            count: nil,
            isActive: model.devices.selectedDeviceID == device.id && model.filter.savedDeviceID == nil,
            help: Loc.string(
                "%1$@ at %2$@ — drop books here to send them", device.profile.name,
                device.isWireless ? WirelessPayloads.wirelessLabel : device.volume.url.path),
            title: {
                VStack(alignment: .leading, spacing: 1) {
                    Text(device.name)
                        .foregroundStyle(Slate.textPrimary)
                        .lineLimit(1)
                    Text(model.devices.subtitle(for: device))
                        .font(.caption2)
                        .foregroundStyle(Slate.textSecondary)
                        .lineLimit(1)
                }
            },
            accessory: {
                HStack(spacing: 6) {
                    Button {
                        model.devices.selectedDeviceID = device.id
                        model.showDeviceContents(device)
                    } label: {
                        Image(systemName: "list.bullet").font(.caption2)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Slate.textSecondary)
                    .help(Loc.string("Show What Is on “%@”…", device.name))
                    .accessibilityLabel(Loc.string("Show What Is on “%@”…", device.name))

                    Button {
                        model.devices.eject(device)
                    } label: {
                        Image(systemName: "eject.fill").font(.caption2)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Slate.textSecondary)
                    .disabled(model.devices.phase.isRunning || model.devices.syncPhase.isRunning)
                    .help(
                        model.devices.phase.isRunning
                            ? Loc.string("A transfer is running — it has to finish or be stopped first")
                            : Loc.string("Eject “%@”", device.name)
                    )
                    .accessibilityLabel(Loc.string("Eject %@", device.name))
                }
            },
            action: { _ in model.devices.selectedDeviceID = device.id }
        )
        .dropDestination(for: String.self) { items, _ in
            let ids = items.compactMap(UUID.init(uuidString:))
            guard !ids.isEmpty else { return false }
            model.sendToDevice(bookIDs: Set(ids), device: device)
            return true
        }
        .contextMenu {
            Button(Loc.string("Send Selected Books to “%@”", device.name)) { model.sendSelectionToDevice(device) }
                .disabled(model.selection.isEmpty)
            Button(Loc.string("Show What Is on “%@”…", device.name)) { model.showDeviceContents(device) }
            Divider()
            Button(Loc.string("Eject “%@”", device.name)) { model.devices.eject(device) }
                .disabled(model.devices.phase.isRunning || model.devices.syncPhase.isRunning)
            if device.wasChosenByHand {
                Button(Loc.string("Stop Treating This as a Device")) {
                    model.devices.forgetManualAssignment(for: device)
                }
            }
        }
    }

    private func icon(for device: ConnectedDevice) -> String {
        if device.isWireless { return "wifi" }
        return device.wasChosenByHand ? "externaldrive.badge.questionmark" : "ipad.and.iphone"
    }
}
