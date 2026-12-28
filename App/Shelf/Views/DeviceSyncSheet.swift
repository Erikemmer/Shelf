import ShelfCore
import SlateKit
import SwiftUI

/// Syncs a `SavedDevice`'s curated book selection with a connected KOReader
/// (over the Calibre wireless protocol) or USB reader, optionally removing
/// books on the device that are no longer in the selection.
struct DeviceSyncSheet: View {
    @Environment(LibraryModel.self) private var model
    let savedDeviceID: UUID
    /// The device the sheet is about, for as long as it is there: another one
    /// that turns up meanwhile does not take its place.
    @State private var heldDevice: DeviceIdentity?
    /// What was ticked, and not only that something was. A list that changes
    /// has to be read again.
    @State private var tickedRemovals: Removals?

    private struct Removals: Equatable {
        var device: DeviceIdentity?
        var paths: [String]

        init(_ plan: DeviceSyncPlan) {
            device = plan.device
            paths = plan.removals.map(\.path)
        }
    }

    /// What "Sync Now" does: no deletion without the tick below its list.
    private func confirmed(_ plan: DeviceSyncPlan) -> DeviceSyncPlan {
        tickedRemovals == Removals(plan) ? plan : plan.withoutRemovals
    }

    private var savedDevice: SavedDevice? {
        model.savedDevice(id: savedDeviceID)
    }

    private var targetDevice: ConnectedDevice? {
        heldDevice?.device(among: model.devices.devices) ?? model.devices.preferredSyncTarget
    }

    /// What a sync would do, while none is running. Worked out once per drawing
    /// and handed to both places that need it: it compares the whole selection
    /// with every file on the device.
    private var plan: DeviceSyncPlan? {
        guard case .idle = model.devices.syncPhase, let saved = savedDevice, let target = targetDevice,
            let root = model.library?.root
        else { return nil }
        return model.devices.planSync(
            for: saved, entries: model.entries, libraryRoot: root, target: target)
    }

    var body: some View {
        let plan = plan
        VStack(alignment: .leading, spacing: 14) {
            header
            WirelessGuestQuestion()
            if let saved = savedDevice {
                removeToggle(for: saved)
                Divider()
                content(plan)
            }
            Divider()
            footer(plan)
        }
        .padding(20)
        .frame(width: 520)
        .background(Slate.panelBackground)
        .onChange(of: targetDevice?.identity, initial: true) { _, identity in heldDevice = identity }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: targetDevice?.isWireless == true ? "wifi" : "arrow.triangle.2.circlepath")
                .font(.title2)
                .foregroundStyle(targetDevice != nil ? Slate.accent : Slate.textSecondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(Loc.string("Sync “%@”", savedDevice?.name ?? ""))
                    .font(.headline)
                    .foregroundStyle(Slate.textPrimary)
                if let target = targetDevice {
                    Text(Loc.string("Connected to %1$@ (%2$@)", target.name, model.devices.subtitle(for: target)))
                        .font(.caption)
                        .foregroundStyle(Slate.textSecondary)
                } else if let hint = model.devices.wirelessAddressHint {
                    Text(Loc.string("Waiting for KOReader at %@", hint))
                        .font(.caption)
                        .foregroundStyle(Slate.textSecondary)
                        .textSelection(.enabled)
                } else {
                    Text(Loc.string("No device connected"))
                        .font(.caption)
                        .foregroundStyle(Slate.textSecondary)
                }
            }
            Spacer()
        }
    }

    private func removeToggle(for saved: SavedDevice) -> some View {
        Toggle(
            Loc.string("Delete books on the device that are not in this selection"),
            isOn: Binding(
                get: { saved.removeUnselectedOnSync },
                set: { model.setRemoveUnselectedOnSync($0, for: saved.id) }
            )
        )
        .disabled(model.devices.syncPhase.isRunning)
        .foregroundStyle(Slate.textPrimary)
    }

    @ViewBuilder
    private func content(_ plan: DeviceSyncPlan?) -> some View {
        switch model.devices.syncPhase {
        case .uploading(let progress):
            VStack(alignment: .leading, spacing: 8) {
                ProgressView(
                    value: Double(progress.filesDone),
                    total: Double(max(1, progress.filesTotal)))
                Text(
                    progress.currentTitle.isEmpty
                        ? Loc.string("Sending books…")
                        : Loc.string("Sending “%@”…", progress.currentTitle)
                )
                .font(.caption)
                .foregroundStyle(Slate.textSecondary)
                .lineLimit(1)
                Text(Loc.string("Every file is read back off the device and checked before it counts."))
                    .font(.caption2)
                    .foregroundStyle(Slate.textSecondary)
            }
            .padding(.vertical, 12)

        case .checking(let count):
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(Loc.count("Reading %lld books back from the device…", count))
                    .foregroundStyle(Slate.textSecondary)
            }
            .padding(.vertical, 12)

        case .removing(let count):
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(Loc.count("Removing %lld unselected books…", count))
                    .foregroundStyle(Slate.textSecondary)
            }
            .padding(.vertical, 12)

        case .finished(let result):
            finished(result)

        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .font(.caption)
                .padding(.vertical, 8)

        case .idle:
            if let plan {
                planSummary(plan)
                if plan.isOtherDevice, let target = targetDevice { otherDeviceNote(target) }
                if !plan.removals.isEmpty { removalQuestion(plan) }
                if !plan.unknownFiles.isEmpty { unknownFiles(plan) }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text(Loc.string("Connect KOReader on your Kindle via Calibre Wireless to sync."))
                        .font(.subheadline)
                        .foregroundStyle(Slate.textPrimary)
                    if let hint = model.devices.wirelessAddressHint {
                        Text(Loc.string("KOReader → Tools → Calibre → Connect (%@)", hint))
                            .font(.caption)
                            .foregroundStyle(Slate.textSecondary)
                            .textSelection(.enabled)
                    }
                }
                .padding(.vertical, 10)
            }
        }
    }

    private func finished(_ result: DeviceSyncResult) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if result.failures.isEmpty {
                Label(Loc.string("Sync complete"), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(Slate.accent)
                    .font(.subheadline.weight(.medium))
            } else {
                Label(Loc.string("Sync incomplete"), systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .font(.subheadline.weight(.medium))
            }
            Text(
                Loc.string(
                    "New: %1$lld · Updated: %2$lld · Removed: %3$lld", result.sent, result.updated, result.removed)
            )
            .font(.caption)
            .foregroundStyle(Slate.textSecondary)
            if !result.failures.isEmpty {
                Text(Loc.count("%lld operations failed", result.failures.count))
                    .font(.caption)
                    .foregroundStyle(.red)
                failureList(result.failures)
            }
        }
        .padding(.vertical, 8)
    }

    /// Named, never only counted.
    private func failureList(_ failures: [TransferReport.Failure]) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(failures.enumerated()), id: \.offset) { _, failure in
                    VStack(alignment: .leading, spacing: 0) {
                        Text(failure.title).font(.caption).foregroundStyle(Slate.textPrimary)
                        Text(Loc.core(failure.message)).font(.caption2).foregroundStyle(Slate.textSecondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 160)
    }

    @ViewBuilder
    private func planSummary(_ plan: DeviceSyncPlan) -> some View {
        if plan.isUpToDate {
            Label(
                Loc.count("Everything is up to date (%lld books on device).", plan.unchangedCount),
                systemImage: "checkmark.circle"
            )
            .foregroundStyle(Slate.textPrimary)
            .padding(.vertical, 8)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 14) {
                    statBadge(Loc.string("New"), count: plan.newUploads.count)
                    statBadge(Loc.string("Update"), count: plan.updateUploads.count)
                    statBadge(Loc.string("Unchanged"), count: plan.unchangedCount)
                    if !plan.unchecked.isEmpty {
                        statBadge(Loc.string("Not checked"), count: plan.unchecked.count)
                    }
                    if !plan.removals.isEmpty {
                        statBadge(Loc.string("Delete"), count: plan.removals.count, isDestructive: true)
                    }
                }

                if !plan.unchecked.isEmpty { uncheckedNote(plan) }

                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(plan.uploads) { item in
                            HStack(spacing: 6) {
                                Image(systemName: item.isUpdate ? "arrow.clockwise" : "plus.circle")
                                    .font(.caption2)
                                    .foregroundStyle(Slate.accent)
                                Text(item.operation.title)
                                    .font(.caption)
                                    .foregroundStyle(Slate.textPrimary)
                                    .lineLimit(1)
                                Spacer()
                                Text(Loc.size(item.operation.byteSize))
                                    .font(.caption2)
                                    .foregroundStyle(Slate.textSecondary)
                            }
                        }
                        ForEach(plan.unchecked) { file in
                            Label(file.path, systemImage: "questionmark.circle")
                                .font(.caption)
                                .foregroundStyle(Slate.textSecondary)
                                .lineLimit(1)
                        }
                    }
                }
                .frame(maxHeight: 200)
            }
        }
    }

    private func otherDeviceNote(_ target: ConnectedDevice) -> some View {
        HStack(alignment: .top) {
            Text(Loc.string("This selection belongs to another reader, so nothing is deleted on “%@”.", target.name))
                .font(.caption)
                .foregroundStyle(Slate.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button(Loc.string("Use This Reader")) {
                model.bindSavedDevice(savedDeviceID, to: target, replacing: true)
            }
        }
    }

    /// Every file by its whole name, and a tick of its own (ADR 0014).
    private func removalQuestion(_ plan: DeviceSyncPlan) -> some View {
        let titles = Dictionary(model.entries.map { ($0.id, $0.book.title) }, uniquingKeysWith: { first, _ in first })
        let confirmation = DeviceDeletion.Confirmation(
            deviceName: plan.targetDeviceName, files: plan.removals, titles: titles, device: plan.device)
        return VStack(alignment: .leading, spacing: 6) {
            Text(Loc.count("Not in this selection: %lld files", plan.removals.count))
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.red)
            nameList(confirmation.lines)
            Toggle(
                Loc.string("Delete these files from the device. I have read the list."),
                isOn: Binding(
                    get: { tickedRemovals == Removals(plan) },
                    set: { tickedRemovals = $0 ? Removals(plan) : nil })
            )
            .font(.caption)
            .foregroundStyle(Slate.textPrimary)
        }
    }

    private func unknownFiles(_ plan: DeviceSyncPlan) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(Loc.count("Not from this library: %lld files. A sync never deletes them.", plan.unknownFiles.count))
                .font(.caption)
                .foregroundStyle(Slate.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            nameList(plan.unknownFiles.map(\.path))
        }
    }

    /// Never shortened: a name nobody can see is a file nobody agreed to.
    private func nameList(_ lines: [String]) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(verbatim: line)
                        .font(.caption)
                        .foregroundStyle(Slate.textPrimary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(maxHeight: 140)
    }

    /// KOReader says a book is there and not what is in it.
    private func uncheckedNote(_ plan: DeviceSyncPlan) -> some View {
        HStack(alignment: .top) {
            Text(
                Loc.string(
                    "KOReader does not say whether these books are still the same as in the library. "
                        + "Checking reads them back and takes about as long as sending them.")
            )
            .font(.caption)
            .foregroundStyle(Slate.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button(Loc.string("Check Now")) {
                model.devices.checkForSync(plan, entries: model.entries) { digests in
                    model.recordSyncedDigests(digests, removedBookIDs: [], for: savedDeviceID)
                }
            }
        }
    }

    private func statBadge(_ label: String, count: Int, isDestructive: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(count)")
                .font(.title3.weight(.semibold))
                .foregroundStyle(isDestructive ? .red : Slate.textPrimary)
            Text(label)
                .font(.caption2)
                .foregroundStyle(Slate.textSecondary)
        }
    }

    private func footer(_ plan: DeviceSyncPlan?) -> some View {
        HStack {
            if model.devices.syncPhase.isRunning {
                Button(Loc.string("Stop")) {
                    model.devices.cancelTransfer()
                }
            } else if let saved = savedDevice, let target = targetDevice,
                case .idle = model.devices.syncPhase
            {
                let selectedSet = Set(saved.bookIDs)
                let importableCount = Set(
                    model.devices.files(on: target).compactMap(\.bookID)
                ).subtracting(selectedSet).count
                if importableCount > 0 {
                    Button(Loc.count("Add %lld Books from Device", importableCount)) {
                        model.importBooksFromConnectedDevice(target, into: saved.id)
                    }
                    .help(Loc.string("Add all library books currently on this device to the selection"))
                }
            }
            Spacer()
            Button(Loc.string("Close")) {
                model.devices.resetSyncPhase()
                model.syncingSavedDeviceID = nil
            }
            .disabled(model.devices.syncPhase.isRunning)

            if let plan = plan.map(confirmed), let saved = savedDevice, let target = targetDevice {
                Button(plan.removals.isEmpty ? Loc.string("Sync Now") : Loc.string("Sync and Delete")) {
                    model.devices.runSync(
                        plan: plan,
                        entries: model.entries
                    ) { syncedDigests, removedIDs in
                        model.recordSyncedDigests(
                            syncedDigests, removedBookIDs: removedIDs, for: saved.id)
                        model.bindSavedDevice(saved.id, to: target)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(plan.hasNothingToDo)
            }
        }
    }
}
