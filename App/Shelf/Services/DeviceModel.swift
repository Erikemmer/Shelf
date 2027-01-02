import AppKit
import Foundation
import Observation
import ShelfCore

/// The state of the Devices section: what is plugged in, what is on it, and how
/// far a transfer has got.
///
/// Its own model rather than part of `LibraryModel`, for the same reason
/// `ImportModel` is: a transfer survives the sheet being closed and reopened,
/// and a device appearing has nothing to do with the library's own state.
///
/// **Everything it decides, it decides in the core.** This type owns the
/// waiting, the tasks and the AppKit calls; which profile a volume is, what may
/// be sent to it, what each file is called there and what the confirmation says
/// are all `ShelfCore` values, tested without a device.
@MainActor
@Observable
final class DeviceModel {

    enum Phase: Equatable {
        case idle
        /// Working out what would be sent. Nothing is written.
        case planning
        case ready(TransferPlan)
        case running(TransferRunner.Progress)
        case finished(TransferReport)

        var isRunning: Bool {
            if case .running = self { return true }
            return false
        }
    }

    private(set) var devices: [ConnectedDevice] = []
    /// Which one the sheet and the menu items act on. The first one, until
    /// somebody clicks another.
    var selectedDeviceID: String?
    /// Book files found on each device, already matched to the library.
    private(set) var filesByDevice: [String: [DeviceFile]] = [:]
    /// What a Kobo says about how far its owner has read. Read only.
    private(set) var readingByDevice: [String: KoboReadingState.Reading] = [:]
    /// Every library book that is on any connected device — the grid's badge.
    private(set) var booksOnDevice: Set<UUID> = []

    private(set) var phase: Phase = .idle
    private(set) var errorMessage: String?
    /// Which books the pending transfer is for. Kept because the sheet is
    /// opened before the plan exists.
    private(set) var pendingTitles: [String] = []
    /// The device the send sheet is about. Not the selected one: that changes
    /// by itself when a device goes.
    private(set) var transferTarget: ConnectedDevice?

    var isSendSheetPresented = false
    var isDeleteSheetPresented = false
    /// What the delete confirmation will say, built in the core.
    private(set) var deleteConfirmation: DeviceDeletion.Confirmation?
    private(set) var deleteOutcome: DeviceDeletion.Outcome?
    /// Over Wi-Fi this takes a moment, and the sheet has to say so.
    private(set) var isDeleting = false

    /// Volumes the user vouched for by hand: path → profile id. Kept for the
    /// life of the session only — a card that is not a reader this time may be
    /// one next time, and Shelf does not carry a claim about somebody's USB
    /// stick across launches.
    private(set) var manualAssignments: [String: String] = [:]

    /// Where KOReader finds this Mac, for typing in by hand. Only while the
    /// port is really open.
    private(set) var wirelessAddressHint: String?
    /// The port could not be opened — Calibre listens on the same one.
    private(set) var isWirelessPortTaken = false
    /// The device that asks to be let in. The whole of it and not only its
    /// name, so that the answer is about the one that was shown.
    private(set) var waitingWirelessDevice: WirelessAdmission.Guest?
    /// Several were refused, and nobody new is asked about any more.
    private(set) var hasStoppedAskingWireless = false

    private static let wirelessEnabledKey = "wirelessServerEnabled"
    /// Whether Shelf listens for KOReader on the local network (TCP 9090 + UDP discovery).
    private(set) var isWirelessEnabled = WirelessAdmission.isEnabled(
        stored: UserDefaults.standard.object(forKey: wirelessEnabledKey) as? Bool)

    @ObservationIgnored private let watcher = DeviceWatcher()
    @ObservationIgnored private let wirelessServer = WirelessDeviceServer()
    @ObservationIgnored private var transferTask: Task<Void, Never>?
    @ObservationIgnored private var manifests: [String: DeviceManifest] = [:]
    @ObservationIgnored private var lastEntries: [LibraryEntry] = []
    /// Of several looks at the devices the newest counts. An older one was
    /// matched to books that may belong to a library that is closed.
    @ObservationIgnored private let looks = LibrarySession()

    // MARK: Watching

    func start() {
        wirelessServer.onStateChanged = { [weak self] in
            guard let self else { return }
            self.readWirelessState()
            Task { @MainActor in await self.refresh() }
        }
        if isWirelessEnabled { wirelessServer.start() }
        readWirelessState()
        watcher.start { [weak self] in
            guard let self else { return }
            Task { @MainActor in await self.refresh() }
        }
        Task { await refresh() }
    }

    func setWirelessEnabled(_ enabled: Bool) {
        guard isWirelessEnabled != enabled else { return }
        isWirelessEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.wirelessEnabledKey)
        if enabled { wirelessServer.start() } else { wirelessServer.stop() }
        readWirelessState()
        Task { await refresh() }
    }

    private func readWirelessState() {
        isWirelessPortTaken = wirelessServer.state == .failed
        waitingWirelessDevice = wirelessServer.waitingGuest
        hasStoppedAskingWireless = wirelessServer.hasStoppedAsking
        wirelessAddressHint =
            wirelessServer.state == .listening
            ? WirelessDeviceServer.localIPv4Address().map { "\($0):\(WirelessDiscovery.defaultTCPPort)" }
            : nil
    }

    func allowWirelessDevice(_ guest: WirelessAdmission.Guest) { wirelessServer.allowGuest(guest) }
    func refuseWirelessDevice(_ guest: WirelessAdmission.Guest) { wirelessServer.refuseGuest(guest) }

    /// After the port could not be opened. Nothing tries again by itself.
    func retryWireless() {
        guard isWirelessEnabled else { return }
        wirelessServer.start()
        readWirelessState()
    }

    func stop() {
        watcher.stop()
        wirelessServer.stop()
        transferTask?.cancel()
    }

    /// Reads the mounted volumes again and, for each reader, what is on it.
    ///
    /// The library's own entries are passed in rather than held: they are
    /// `LibraryModel`'s and they change for reasons that have nothing to do
    /// with devices.
    func refresh(entries: [LibraryEntry] = []) async {
        looks.begin()
        if !entries.isEmpty { lastEntries = entries }
        let effectiveEntries = entries.isEmpty ? lastEntries : entries
        let manual = manualAssignments
        let mounted = await looks.result(of: {
            await Task.detached(priority: .userInitiated) {
                DeviceWatcher.connectedDevices(manual: manual)
            }.value
        })
        guard var found = mounted else { return }
        if let wireless = wirelessServer.connectedClient?.device {
            found.append(wireless)
        }
        devices = found
        if selectedDeviceID == nil || !found.contains(where: { $0.id == selectedDeviceID }) {
            selectedDeviceID = found.first?.id
        }
        if !effectiveEntries.isEmpty || !found.isEmpty {
            await readContents(of: found, entries: effectiveEntries)
        }
    }

    /// The library is being closed: no book of it is on any device now, and the
    /// next look must not match against its books.
    func forgetLibrary() {
        looks.begin()
        lastEntries = []
        booksOnDevice = []
    }

    /// The listing, the manifest and — on a Kobo — the reading positions.
    ///
    /// Off the main actor: walking a 32 GB card and copying a database is not
    /// window work, and a reader plugged in while somebody is scrolling must
    /// not stutter the grid.
    private func readContents(of found: [ConnectedDevice], entries: [LibraryEntry]) async {
        let cache = Self.cacheDirectory
        let wirelessClient = wirelessServer.connectedClient
        let reading = Task.detached(priority: .utility) {
            () -> ([String: [DeviceFile]], [String: DeviceManifest], [String: KoboReadingState.Reading]) in
            var files: [String: [DeviceFile]] = [:]
            var manifests: [String: DeviceManifest] = [:]
            var readings: [String: KoboReadingState.Reading] = [:]
            for device in found {
                if device.isWireless {
                    let records = wirelessClient?.device.id == device.id ? (wirelessClient?.records ?? []) : []
                    let matched = WirelessDeviceMatching.matchedFiles(from: records, to: entries)
                    files[device.id] = matched
                    manifests[device.id] = WirelessDeviceMatching.manifest(
                        for: matched, records: records, entries: entries)
                    continue
                }
                let manifest = DeviceManifest.read(fromVolume: device.volume.url, deviceID: device.profile.id)
                manifests[device.id] = manifest
                files[device.id] = DeviceContents.matched(
                    DeviceContents.list(on: device), to: entries, manifest: manifest,
                    profile: device.profile)
                // Only where the profile says there is something to read, and
                // never as anything but a read (CONCEPT §8.1).
                if device.profile.readBack == .kobo {
                    readings[device.id] = try? KoboReadingState().read(
                        volume: device.volume.url, cacheDirectory: cache)
                }
            }
            return (files, manifests, readings)
        }
        guard let result = await looks.result(of: { await reading.value }) else { return }

        filesByDevice = result.0
        manifests = result.1
        readingByDevice = result.2
        booksOnDevice = Set(result.0.values.flatMap { DeviceContents.booksOnDevice($0) })
    }

    /// Where the copy of a device's database goes. Never under `~/Documents`,
    /// which is synced.
    static var cacheDirectory: URL {
        let url = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Caches/Shelf")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: Asking it things

    var selectedDevice: ConnectedDevice? {
        devices.first { $0.id == selectedDeviceID } ?? devices.first
    }

    /// Something is being written to or deleted from a device. One at a time:
    /// each of them ends by writing the device's manifest, and the later one
    /// would put back what the earlier one had taken out.
    var isBusy: Bool { phase.isRunning || syncPhase.isRunning || isDeleting }

    func device(id: String) -> ConnectedDevice? { devices.first { $0.id == id } }

    /// Exactly the device something was asked about, looked at again now — or
    /// nothing, and then nothing is written or deleted anywhere.
    private func stillConnected(_ identity: DeviceIdentity?) -> ConnectedDevice? {
        guard let device = identity?.device(among: devices) else { return nil }
        if device.isWireless { return wirelessServer.connectedClient?.device.id == device.id ? device : nil }
        let now = ConnectedDevice(volume: DeviceWatcher.volume(at: device.volume.url), profile: device.profile)
        return now.identity == identity ? device : nil
    }

    private static func goneMessage(_ identity: DeviceIdentity?) -> String {
        Loc.string("“%@” is no longer connected. Nothing was changed on any device.", identity?.name ?? "")
    }

    /// The digest of a file as it was read off the device, if it ever was.
    func knownDigest(of file: DeviceFile, on device: ConnectedDevice) -> String? {
        manifests[device.id]?.entry(at: file.path)?.sha256
    }

    func files(on device: ConnectedDevice) -> [DeviceFile] { filesByDevice[device.id] ?? [] }

    /// How a device describes itself in the sidebar: "12 books · 4.2 GB free".
    func subtitle(for device: ConnectedDevice) -> String {
        var parts: [String] = []
        let count = files(on: device).count
        parts.append(Loc.count("%lld books", count))
        if let free = device.volume.freeBytes { parts.append(Loc.string("%@ free", Loc.size(free))) }
        return parts.joined(separator: " · ")
    }

    /// What a Kobo says about one book of the library, or nothing.
    func reading(of bookID: UUID) -> KoboReadingState.Book? {
        for device in devices where device.profile.readBack == .kobo {
            guard let reading = readingByDevice[device.id],
                let file = files(on: device).first(where: { $0.bookID == bookID })
            else { continue }
            if let book = reading.book(at: file.path) { return book }
        }
        return nil
    }

    // MARK: Treating a volume as a device by hand

    /// "Treat this volume as device…" — the way in when no marker matches
    /// (CONCEPT §8.1). It is remembered for this session and no longer.
    ///
    /// Not the disk a library is on: its books would be listed as the reader's,
    /// and a sync would offer to delete them. Returns why not, for the window.
    func treat(
        _ volume: MountedVolume, as profileID: String, entries: [LibraryEntry], libraryRoot: URL?
    ) -> String? {
        if DeviceDetection.isLibraryDisk(volume.url, openLibrary: libraryRoot) {
            return Loc.string("“%@” holds a library, so Shelf does not treat it as a device.", volume.name)
        }
        manualAssignments[volume.url.path] = profileID
        selectedDeviceID = volume.url.path
        Task { await refresh(entries: entries) }
        return nil
    }

    func forgetManualAssignment(for device: ConnectedDevice) {
        manualAssignments.removeValue(forKey: device.volume.url.path)
        Task { await refresh() }
    }

    // MARK: Sending

    /// Works out what would be sent. **Nothing is written.**
    func prepareTransfer(of entries: [LibraryEntry], to device: ConnectedDevice, libraryRoot: URL) async {
        guard !isBusy else { return }
        errorMessage = nil
        pendingTitles = entries.map(\.book.title)
        phase = .planning
        transferTarget = device
        isSendSheetPresented = true

        let known = manifests[device.id]
        let candidates = entries.map {
            TransferCandidate(
                entry: $0, folder: libraryRoot.appendingPathComponent($0.folder, isDirectory: true))
        }
        let probe: DeviceFileProbe =
            device.isWireless
            ? .none
            : .onVolume(device.volume.url, makeHasher: SHA256Hasher.factory)
        let (plan, manifest) = await Task.detached(priority: .userInitiated) {
            let manifest = known ?? Self.readManifest(of: device)
            let plan = TransferPlanner.plan(
                candidates: candidates, device: device, manifest: manifest, onDevice: probe)
            return (plan, manifest)
        }.value

        // Not over one that was written while this was being worked out.
        if manifests[device.id] == nil { remember(manifest, of: device) }
        phase = .ready(plan)
    }

    /// Copies what the plan names, onto the device it was made for, verifying
    /// every file there.
    func runTransfer(entries: [LibraryEntry]) {
        guard case .ready(let plan) = phase, !plan.isEmpty, !isBusy else { return }
        guard let device = stillConnected(plan.device) else {
            errorMessage = Self.goneMessage(plan.device)
            return
        }
        guard plan.fits(freeBytes: device.volume.freeBytes) else {
            errorMessage =
                Loc.string(
                    "Not enough room on “%1$@”: %2$@ needed, %3$@ free. Nothing was copied.",
                    device.name, Loc.size(plan.requiredBytes),
                    Loc.size(device.volume.freeBytes ?? 0))
            return
        }

        let manifest = manifests[device.id] ?? DeviceManifest(deviceID: device.profile.id)
        phase = .running(
            TransferRunner.Progress(
                filesDone: 0, filesTotal: plan.fileCount, bytesDone: 0, bytesTotal: plan.totalBytes,
                currentTitle: ""))

        // Built here rather than inline, so it captures `self` weakly once.
        // Nested inside the task's own `[weak self]` it would be a second
        // capture of the first one, which Swift 6 refuses.
        let onProgress: @Sendable (TransferRunner.Progress) -> Void = { [weak self] progress in
            guard let self else { return }
            Task { @MainActor in
                guard self.phase.isRunning else { return }
                self.phase = .running(progress)
            }
        }

        transferTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if device.isWireless {
                do {
                    let entriesByID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
                    let report = try await self.wirelessServer.sendBooks(
                        plan, entriesByID: entriesByID, progress: onProgress)
                    self.phase = .finished(report)
                    await self.refresh()
                } catch {
                    self.errorMessage = Self.describe(error, device: device)
                    self.phase = .ready(plan)
                }
                return
            }

            let runner = TransferRunner(makeHasher: SHA256Hasher.factory)
            do {
                // `run` is not actor-isolated, so it leaves the main actor of
                // its own accord: the hashing and the copying happen on the
                // cooperative pool while this task waits here, and only the
                // progress and the result come back to the window.
                let outcome = try await runner.run(
                    .init(device: device, plan: plan, manifest: manifest), progress: onProgress)
                let volume = device.volume.url
                let report = outcome.report
                // Writing to the card is not window work either.
                await Task.detached { try? report.append(toVolume: volume) }.value

                self.remember(outcome.manifest, of: device)
                self.phase = .finished(outcome.report)
                await self.refresh()
            } catch {
                self.errorMessage = Self.describe(error, device: device)
                self.phase = .ready(plan)
            }
        }
    }

    /// Stops a running transfer. What has already been verified stays on the
    /// device and in its manifest; nothing half-written is left behind.
    func cancelTransfer() {
        transferTask?.cancel()
    }

    func closeSendSheet() {
        isSendSheetPresented = false
        if !phase.isRunning { phase = .idle }
    }

    static func describe(_ error: any Error, device: ConnectedDevice) -> String {
        if case TransferRunner.Failure.notEnoughSpace(let needed, let available) = error {
            return Loc.string(
                "Not enough room on “%1$@”: %2$@ needed, %3$@ free. Nothing was copied.", device.name,
                Loc.size(needed), Loc.size(available))
        }
        if error is WirelessFailure {
            return Loc.string("The connection to “%@” was lost.", device.name)
        }
        return (error as NSError).localizedDescription
    }

    // MARK: Deleting on the device

    /// Builds the confirmation. **Nothing is deleted here** — this only writes
    /// the sentence and the list of names (ADR 0014).
    func askToDelete(_ files: [DeviceFile], on device: ConnectedDevice, entries: [LibraryEntry]) {
        guard !files.isEmpty, !isBusy else { return }
        var titles: [UUID: String] = [:]
        for entry in entries { titles[entry.id] = entry.book.title }
        deleteOutcome = nil
        deleteConfirmation = DeviceDeletion.Confirmation(
            deviceName: device.name, files: files, titles: titles, device: device.identity)
        isDeleteSheetPresented = true
    }

    /// Only ever reached from the confirmation's own button.
    func confirmDelete(entries: [LibraryEntry]) {
        guard let confirmation = deleteConfirmation, !isBusy else { return }
        deleteConfirmation = nil
        guard let device = confirmation.device?.device(among: devices) else {
            deleteOutcome = DeviceDeletion.Outcome(refusing: confirmation.files, because: .deviceGone)
            return
        }
        // Set before the first wait, so nothing else can begin in between.
        isDeleting = true
        Task {
            self.deleteOutcome = await self.remove(confirmation.files, from: device)
            self.isDeleting = false
            await self.refresh()
        }
    }

    /// Takes files off a device, for the question and for a sync alike. Never
    /// throws: not known to be deleted is not deleted, and is said per file.
    private func remove(_ files: [DeviceFile], from device: ConnectedDevice) async -> DeviceDeletion.Outcome {
        guard device.isWireless else { return await removeOverUSB(files, from: device) }
        guard stillConnected(device.identity) != nil else {
            return DeviceDeletion.Outcome(refusing: files, because: .deviceGone)
        }
        let paths = files.map(\.path)
        do {
            return try await wirelessServer.deleteBooks(paths)
        } catch {
            let reason = Self.describe(error, device: device)
            return DeviceDeletion.Outcome(
                failed: Dictionary(paths.map { ($0, reason) }, uniquingKeysWith: { first, _ in first }))
        }
    }

    /// Off the main actor: two hundred files on a slow card take their time. The
    /// device is looked at again there too, right before the first deletion.
    private func removeOverUSB(_ files: [DeviceFile], from device: ConnectedDevice) async -> DeviceDeletion.Outcome {
        let known = manifests[device.id]
        let (outcome, manifest) = await Task.detached(priority: .userInitiated) {
            () -> (DeviceDeletion.Outcome, DeviceManifest?) in
            let volume = device.volume.url
            let now = ConnectedDevice(volume: DeviceWatcher.volume(at: volume), profile: device.profile)
            guard now.identity == device.identity else {
                return (DeviceDeletion.Outcome(refusing: files, because: .deviceGone), nil)
            }
            var manifest = known ?? Self.readManifest(of: device)
            let outcome = DeviceDeletion.delete(files, fromVolume: volume, manifest: &manifest)
            try? manifest.write(toVolume: volume)
            return (outcome, manifest)
        }.value
        if let manifest { remember(manifest, of: device) }
        return outcome
    }

    private nonisolated static func readManifest(of device: ConnectedDevice) -> DeviceManifest {
        guard !device.isWireless else { return DeviceManifest(deviceID: device.profile.id) }
        return DeviceManifest.read(fromVolume: device.volume.url, deviceID: device.profile.id)
    }

    /// Only while that very device is there: it may have been pulled out while
    /// the work ran, and another card be mounted at the same path.
    private func remember(_ manifest: DeviceManifest, of device: ConnectedDevice) {
        guard device.identity.device(among: devices) != nil else { return }
        manifests[device.id] = manifest
    }

    func closeDeleteSheet() {
        isDeleteSheetPresented = false
        deleteConfirmation = nil
        deleteOutcome = nil
    }

    // MARK: Ejecting

    /// Never while a transfer is running (CONCEPT §8.4). The check is here
    /// rather than in the menu item, so every route to ejecting has it.
    func eject(_ device: ConnectedDevice) {
        guard !isBusy else {
            errorMessage = Loc.string("“%@” is being written to. Stop the transfer first.", device.name)
            return
        }
        if device.isWireless {
            wirelessServer.disconnect()
            Task { await refresh() }
            return
        }
        do {
            try DeviceWatcher.eject(device.volume.url)
            Task { await refresh() }
        } catch {
            errorMessage = Loc.string(
                "“%1$@” could not be ejected: %2$@", device.name,
                (error as NSError).localizedDescription)
        }
    }

    enum SyncPhase: Equatable {
        case idle
        case checking(Int)
        case uploading(TransferRunner.Progress)
        case removing(Int)
        case finished(DeviceSyncResult)
        case failed(String)

        var isRunning: Bool {
            switch self {
            case .checking, .uploading, .removing: return true
            default: return false
            }
        }
    }

    private(set) var syncPhase: SyncPhase = .idle

    /// Best connected target for a saved device sync: prefers a connected
    /// KOReader wireless session, falling back to the selected USB device.
    var preferredSyncTarget: ConnectedDevice? {
        devices.first(where: \.isWireless) ?? selectedDevice
    }

    func planSync(
        for savedDevice: SavedDevice,
        entries: [LibraryEntry],
        libraryRoot: URL,
        target: ConnectedDevice
    ) -> DeviceSyncPlan {
        let files = filesByDevice[target.id] ?? []
        let manifest = manifests[target.id] ?? DeviceManifest(deviceID: target.profile.id)
        return DeviceSyncPlanner.plan(
            savedDevice: savedDevice,
            entries: entries,
            libraryRoot: libraryRoot,
            connectedDevice: target,
            filesOnDevice: files,
            manifest: manifest)
    }

    /// Reads the books back whose contents nobody knows, so the next plan can
    /// say whether they are still the library's. Only on request: it takes as
    /// long as sending them.
    func checkForSync(
        _ plan: DeviceSyncPlan, entries: [LibraryEntry], onCompleted: @escaping ([UUID: String]) -> Void
    ) {
        guard !isBusy, !plan.unchecked.isEmpty else { return }
        guard let device = stillConnected(plan.device) else {
            syncPhase = .failed(Self.goneMessage(plan.device))
            return
        }
        syncPhase = .checking(plan.unchecked.count)
        transferTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let found = try await self.wirelessServer.contents(of: plan.unchecked.map(\.path))
                let pairs = plan.unchecked.compactMap { file -> (UUID, String)? in
                    guard let id = file.bookID, let contents = found[file.path] else { return nil }
                    return (id, contents.sha256)
                }
                onCompleted(Dictionary(pairs, uniquingKeysWith: { first, _ in first }))
                await self.refresh(entries: entries)
                self.syncPhase = .idle
            } catch {
                self.syncPhase = .failed(Self.describe(error, device: device))
            }
        }
    }

    func runSync(
        plan: DeviceSyncPlan,
        entries: [LibraryEntry],
        onCompleted: (([UUID: String], Set<UUID>) -> Void)? = nil
    ) {
        guard !isBusy else { return }
        guard let device = stillConnected(plan.device) else {
            syncPhase = .failed(Self.goneMessage(plan.device))
            return
        }

        let uploadPlan = plan.transferPlan
        let removals = plan.removals

        if !uploadPlan.isEmpty && !uploadPlan.fits(freeBytes: device.volume.freeBytes) {
            syncPhase = .failed(
                Loc.string(
                    "Not enough room on “%1$@”: %2$@ needed, %3$@ free. Nothing was copied.",
                    device.name, Loc.size(uploadPlan.requiredBytes),
                    Loc.size(device.volume.freeBytes ?? 0)))
            return
        }

        let onProgress: @Sendable (TransferRunner.Progress) -> Void = { [weak self] progress in
            guard let self else { return }
            Task { @MainActor in
                guard self.syncPhase.isRunning else { return }
                self.syncPhase = .uploading(progress)
            }
        }

        syncPhase =
            uploadPlan.isEmpty
            ? .removing(removals.count)
            : .uploading(
                TransferRunner.Progress(
                    filesDone: 0, filesTotal: uploadPlan.fileCount,
                    bytesDone: 0, bytesTotal: uploadPlan.totalBytes,
                    currentTitle: ""))

        transferTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let report =
                    uploadPlan.isEmpty
                    ? nil : try await self.uploadForSync(plan, to: device, entries: entries, progress: onProgress)
                // "Stop" stops: before this, a run stopped while it was still
                // copying went on to delete.
                let deletion =
                    Task.isCancelled || removals.isEmpty
                    ? DeviceDeletion.Outcome() : await self.removeForSync(removals, from: device)
                let result = DeviceSyncResult(
                    plan: plan, sentPaths: Set(report?.sent.map(\.path) ?? []),
                    failures: report?.failures ?? [], deletion: deletion)
                onCompleted?(result.syncedDigests, result.removedBookIDs)
                await self.refresh()
                self.syncPhase = .finished(result)
            } catch {
                self.syncPhase = .failed(Self.describe(error, device: device))
            }
        }
    }

    private func uploadForSync(
        _ plan: DeviceSyncPlan, to device: ConnectedDevice, entries: [LibraryEntry],
        progress: @escaping @Sendable (TransferRunner.Progress) -> Void
    ) async throws -> TransferReport {
        if device.isWireless {
            return try await wirelessServer.sendBooks(
                plan.transferPlan, entriesByID: Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) }),
                replacing: Set(plan.updateUploads.map(\.operation.destinationPath)), progress: progress)
        }
        let manifest = manifests[device.id] ?? DeviceManifest(deviceID: device.profile.id)
        let outcome = try await TransferRunner(makeHasher: SHA256Hasher.factory).run(
            .init(device: device, plan: plan.transferPlan, manifest: manifest), progress: progress)
        remember(outcome.manifest, of: device)
        return outcome.report
    }

    private func removeForSync(_ files: [DeviceFile], from device: ConnectedDevice) async -> DeviceDeletion.Outcome {
        syncPhase = .removing(files.count)
        return await remove(files, from: device)
    }

    func resetSyncPhase() {
        if !syncPhase.isRunning { syncPhase = .idle }
    }

    func dismissError() { errorMessage = nil }
}
