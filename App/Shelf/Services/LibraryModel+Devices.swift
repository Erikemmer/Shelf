import AppKit
import ShelfCore

/// Saved devices, and sending books to a connected one.
extension LibraryModel {
    // MARK: Saved devices

    func savedDevice(id: UUID) -> SavedDevice? {
        savedDevices.first { $0.id == id }
    }

    @discardableResult
    func createSavedDevice(name: String) -> SavedDevice {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let device = SavedDevice(name: trimmed.isEmpty ? Loc.string("Kindle") : trimmed)
        savedDevices.append(device)
        persistSavedDevices()
        return device
    }

    func renameSavedDevice(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = savedDevices.firstIndex(where: { $0.id == id }) else { return }
        savedDevices[idx].name = trimmed
        if filter.savedDeviceID == id { filter.savedDeviceName = trimmed }
        persistSavedDevices()
    }

    func deleteSavedDevice(_ id: UUID) {
        savedDevices.removeAll { $0.id == id }
        if filter.savedDeviceID == id {
            filter.savedDeviceID = nil
            filter.savedDeviceName = nil
        }
        if syncingSavedDeviceID == id { syncingSavedDeviceID = nil }
        persistSavedDevices()
    }

    func setRemoveUnselectedOnSync(_ enabled: Bool, for deviceID: UUID) {
        guard let idx = savedDevices.firstIndex(where: { $0.id == deviceID }) else { return }
        guard savedDevices[idx].removeUnselectedOnSync != enabled else { return }
        savedDevices[idx].removeUnselectedOnSync = enabled
        persistSavedDevices()
    }

    func addBooks(_ bookIDs: [UUID], toSavedDevice deviceID: UUID) {
        guard let idx = savedDevices.firstIndex(where: { $0.id == deviceID }) else { return }
        var existing = Set(savedDevices[idx].bookIDs)
        var changed = false
        for id in bookIDs where existing.insert(id).inserted {
            savedDevices[idx].bookIDs.append(id)
            changed = true
        }
        guard changed else { return }
        persistSavedDevices()
        if filter.savedDeviceID == deviceID { applyFilter(matching: nil) }
    }

    func removeBooks(_ bookIDs: [UUID], fromSavedDevice deviceID: UUID) {
        guard let idx = savedDevices.firstIndex(where: { $0.id == deviceID }) else { return }
        let removeSet = Set(bookIDs)
        let before = savedDevices[idx].bookIDs.count
        savedDevices[idx].bookIDs.removeAll { removeSet.contains($0) }
        guard savedDevices[idx].bookIDs.count != before else { return }
        persistSavedDevices()
        if filter.savedDeviceID == deviceID { applyFilter(matching: nil) }
    }

    /// The reader a selection belongs to. Another one takes its place only when
    /// somebody says so.
    func bindSavedDevice(_ deviceID: UUID, to device: ConnectedDevice, replacing: Bool = false) {
        guard let idx = savedDevices.firstIndex(where: { $0.id == deviceID }) else { return }
        guard replacing || savedDevices[idx].deviceKey == nil else { return }
        savedDevices[idx].deviceKey = device.syncKey
        persistSavedDevices()
    }

    func recordSyncedDigests(
        _ digests: [UUID: String],
        removedBookIDs: Set<UUID>,
        for deviceID: UUID
    ) {
        guard let idx = savedDevices.firstIndex(where: { $0.id == deviceID }) else { return }
        for (bookID, digest) in digests where !digest.isEmpty {
            savedDevices[idx].syncedDigests[bookID] = digest
        }
        for bookID in removedBookIDs {
            savedDevices[idx].syncedDigests.removeValue(forKey: bookID)
        }
        persistSavedDevices()
    }

    @discardableResult
    func importBooksFromConnectedDevice(_ device: ConnectedDevice, into deviceID: UUID) -> Int {
        guard let idx = savedDevices.firstIndex(where: { $0.id == deviceID }) else { return 0 }
        let files = devices.files(on: device)
        let known = Set(entries.map(\.id))
        var existing = Set(savedDevices[idx].bookIDs)
        var added = 0
        for file in files {
            guard let bookID = file.bookID, known.contains(bookID) else { continue }
            if existing.insert(bookID).inserted {
                savedDevices[idx].bookIDs.append(bookID)
                added += 1
            }
            if savedDevices[idx].syncedDigests[bookID] == nil,
                let digest = devices.knownDigest(of: file, on: device)
            {
                savedDevices[idx].syncedDigests[bookID] = digest
            }
        }
        if added > 0 {
            persistSavedDevices()
            if filter.savedDeviceID == deviceID { applyFilter(matching: nil) }
        }
        return added
    }

    private func persistSavedDevices() {
        saveSettings { $0.savedDevices = savedDevices }
    }
    static let coverSideRange: ClosedRange<CGFloat> = 90...320
    static let coverSideStep: CGFloat = 30

    // MARK: Watching for devices

    /// Starts watching for devices. Called once, when the window appears: a
    /// reader plugged in before a library is open still belongs in the
    /// sidebar, and the section says so whether or not there is a library.
    func startWatchingDevices() {
        devices.start()
    }

    func stopWatchingDevices() {
        devices.stop()
    }

    // MARK: Sending books to a device

    /// The books the grid dragged onto a device.
    func sendToDevice(bookIDs: Set<UUID>, device: ConnectedDevice) {
        send(entries.filter { bookIDs.contains($0.id) }, to: device)
    }

    /// ⌘⇧S, and the device row's context menu.
    func sendSelectionToDevice(_ device: ConnectedDevice?) {
        guard let device = device ?? devices.selectedDevice else { return }
        send(selectedEntries, to: device)
    }

    private func send(_ books: [LibraryEntry], to device: ConnectedDevice) {
        guard let library, !books.isEmpty else { return }
        devices.selectedDeviceID = device.id
        Task { await devices.prepareTransfer(of: books, to: device, libraryRoot: library.root) }
    }

    /// Runs the transfer the sheet is showing.
    func runTransfer() {
        devices.runTransfer(entries: entries)
    }

    /// "Treat this volume as device…" — remembered for this session only.
    func treatVolumeAsDevice(_ volume: MountedVolume, as profileID: String) {
        if let refusal = devices.treat(volume, as: profileID, entries: entries, libraryRoot: library?.root) {
            errorMessage = refusal
        }
    }

    /// The same, through an open panel — and the only route that works for a
    /// volume the sandbox has not already let Shelf into.
    ///
    /// **Why there is a panel at all.** The app sandbox grants
    /// `files.removable-volumes` for real removable media; it does **not** cover
    /// a mounted disk image, and it is not a promise about every volume a person
    /// might plug in. Measured in Sprint 5: with the entitlement in place, the
    /// app could read a disk image's *name and free space* and could not list
    /// its directory, so a Kobo made out of an image showed "0 books" with five
    /// on it. Choosing the volume in an open panel is what the sandbox takes as
    /// permission, and it is the same act the library folder already needs.
    ///
    /// It is therefore not only the way in when no marker matches. It is also
    /// the way in when the sandbox will not let Shelf look.
    func presentDeviceVolumePanel(as profileID: String) {
        guard let profile = DeviceProfiles.profile(id: profileID) else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/Volumes", isDirectory: true)
        panel.prompt = Loc.string("Use as %@", profile.name)
        panel.message = Loc.string("Choose the volume to treat as a %@.", profile.name)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        treatVolumeAsDevice(DeviceWatcher.volume(at: url), as: profileID)
    }

    func showDeviceContents(_ device: ConnectedDevice?) {
        guard let device = device ?? devices.selectedDevice else { return }
        devices.selectedDeviceID = device.id
        isDeviceContentsSheetPresented = true
    }

    /// Opens the confirmation. Nothing is deleted until its own button is
    /// pressed (ADR 0014).
    func askToDeleteFromDevice(_ files: [DeviceFile], on device: ConnectedDevice) {
        isDeviceContentsSheetPresented = false
        devices.askToDelete(files, on: device, entries: entries)
    }

    func confirmDeleteFromDevice() {
        devices.confirmDelete(entries: entries)
    }

    /// Books that are on a connected device — the grid's badge.
    var booksOnDevice: Set<UUID> { devices.booksOnDevice }
}
