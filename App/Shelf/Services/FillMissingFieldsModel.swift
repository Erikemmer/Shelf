import Foundation
import Observation
import ShelfCore

/// "Fill Missing Fields…" — Teil C4. Unlike `OnlineMetadataModel`'s
/// one-book-at-a-time walk, this runs `FillMissingFields.plan` across many
/// books in one pass and shows one combined, previewed, undoable result. See
/// the ADR 0015 addendum for why a combined preview built entirely from
/// `MetadataMerge`'s own field-trust rules is not the "automatic bulk match"
/// that ADR's own rule 5 rules out.
@Observable
@MainActor
final class FillMissingFieldsModel {
    enum Phase: Equatable {
        static func == (one: Phase, other: Phase) -> Bool {
            switch (one, other) {
            case (.choosingSource, .choosingSource): return true
            case (.readingCalibre, .readingCalibre): return true
            case (.searching(let a, let b), .searching(let c, let d)): return a == c && b == d
            case (.ready, .ready): return true
            case (.done(let a, let b), .done(let c, let d)): return a == c && b == d
            default: return false
            }
        }
        /// Teil B4: before anything is asked, a choice — search online only,
        /// or choose a Calibre library first, which then runs ahead of it.
        case choosingSource
        case readingCalibre
        case searching(done: Int, total: Int)
        case ready(FillMissingFields.Result)
        case done(booksFilled: Int, coversFilled: Int)
    }

    private(set) var phase: Phase? = .choosingSource
    /// Apply was pressed and is not through. Until the covers are loaded
    /// nothing of it is on the disk.
    private(set) var isApplying = false
    private(set) var calibreLibrary: CalibreLibrary?
    /// What choosing a Calibre folder said, shown once and then out of the
    /// way — never blocking the online-only path a person can still take.
    private(set) var calibreMessage: String?
    private let fetcher: MetadataFetcher
    /// Loads a picture's bytes. Handed in, so the model can be tested without a
    /// network.
    private let loadImage: @Sendable (URL) async throws -> Data
    private let libraryRoot: URL
    /// What the open sheet is waiting for: a Calibre library being read, the
    /// search, or the writing with its cover downloads. One at a time.
    @ObservationIgnored private var running: Task<Void, Never>?

    init(
        fetcher: MetadataFetcher, libraryRoot: URL, loadImage: @escaping @Sendable (URL) async throws -> Data
    ) {
        self.fetcher = fetcher
        self.libraryRoot = libraryRoot
        self.loadImage = loadImage
    }

    /// Back to the first question, with nothing running. Called when the sheet
    /// opens, so that it never shows the run before, and when it closes, so
    /// that nothing goes on asking two services for a preview nobody will see.
    func reset() {
        running?.cancel()
        running = nil
        isApplying = false
        phase = .choosingSource
        calibreLibrary = nil
        calibreMessage = nil
    }

    /// Runs one step of the sheet and forgets the one before it. **Every step
    /// checks `Task.isCancelled` after each `await`** before it touches `phase`:
    /// by then the sheet may be closed and open again.
    private func start(_ step: @escaping @MainActor () async -> Void) {
        running?.cancel()
        isApplying = false
        running = Task { await step() }
    }

    /// Waits for the step that is running, for a test.
    func finishRunning() async { await running?.value }

    func chooseCalibreSource(_ folder: URL) {
        start { await self.readCalibre(folder) }
    }

    /// The Apply button. `write` is the library's part and is cancelled with the
    /// sheet as long as it is still loading covers.
    func apply(_ write: @escaping @MainActor () async -> Void) {
        start {
            await write()
            // Cancelled means another step, or none, has set this since.
            if !Task.isCancelled { self.isApplying = false }
        }
        isApplying = true
    }

    /// Teil B4: "Calibre-Bibliothek als Quelle wählen…". `folder` is
    /// whatever the person chose in the Open panel — the human way, never a
    /// path guessed or remembered. Only ever read, and only once its own
    /// availability check (`CalibreSourceAvailability`) says the file is
    /// fully local: choosing a cloud-sync placeholder never starts a
    /// download, it says so and leaves the online-only path open.
    private func readCalibre(_ folder: URL) async {
        phase = .readingCalibre
        switch CalibreSourceAvailability.status(ofMetadataDB: folder) {
        case .missing:
            calibreMessage = Loc.string(
                "%@ holds no metadata.db, so it is not a Calibre library.", folder.lastPathComponent)
            phase = .choosingSource
            return
        case .placeholder:
            calibreMessage = Loc.string(
                "metadata.db in %@ is not fully downloaded. Shelf does not open a placeholder file, "
                    + "and did not start a download.", folder.lastPathComponent)
            phase = .choosingSource
            return
        case .available:
            break
        }

        let cache = Self.calibreCacheDirectory
        let outcome = await Task.detached(priority: .userInitiated) { () -> Result<CalibreLibrary, any Error> in
            Result { try CalibreReader().read(folder: folder, cacheDirectory: cache) }
        }.value
        guard !Task.isCancelled else { return }

        switch outcome {
        case .failure:
            calibreMessage = Loc.string("Could not read %@ as a Calibre library.", folder.lastPathComponent)
            phase = .choosingSource
        case .success(let library):
            calibreLibrary = library
            calibreMessage = Loc.count("Calibre library chosen: %lld book(s)", library.books.count)
            phase = .choosingSource
        }
    }

    /// Never under `~/Documents`, which is synced — the same rule and the
    /// same folder `ImportModel.calibreCacheDirectory` already uses.
    private static var calibreCacheDirectory: URL {
        let url = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Caches/Shelf")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Runs the ISBN pass and the description exception across every entry,
    /// reporting progress as it goes — a real library at one request per
    /// second per service can take minutes. Calibre, when chosen, is asked
    /// first for every book (`FillMissingFields.plan`'s own priority rule).
    func begin(over entries: [LibraryEntry]) {
        phase = .searching(done: 0, total: entries.count)
        start {
            // The numbers arrive through a stream, not each in a task of its
            // own: one of those could land after the result, or after a reset,
            // and turn the sheet back into a progress bar.
            let (steps, report) = AsyncStream.makeStream(of: Int.self, bufferingPolicy: .bufferingNewest(1))
            async let search = self.plan(over: entries, reporting: report)
            for await done in steps {
                guard !Task.isCancelled else { break }
                self.phase = .searching(done: done, total: entries.count)
            }
            let result = await search
            guard !Task.isCancelled else { return }
            self.phase = .ready(result)
        }
    }

    private func plan(
        over entries: [LibraryEntry], reporting report: AsyncStream<Int>.Continuation
    ) async -> FillMissingFields.Result {
        defer { report.finish() }
        return await FillMissingFields.plan(
            over: entries, fetcher: fetcher, calibreLibrary: calibreLibrary,
            progress: { done, _ in report.yield(done) })
    }

    func markDone(booksFilled: Int, coversFilled: Int) {
        phase = .done(booksFilled: booksFilled, coversFilled: coversFilled)
    }

    /// The covers this run would also fetch: every entry lacking one
    /// (`CoverFile.booksWithACover`, the same folder-truth query the sidebar's
    /// "Missing Cover" collection uses — never a raw filename guess) that also
    /// has a valid ISBN. Computed alongside the field plan so the preview
    /// names both before either writes anything.
    func coverGaps(among entries: [LibraryEntry]) -> [LibraryEntry] {
        let withCovers = CoverFile.booksWithACover(in: libraryRoot, entries: entries)
        return entries.filter { !withCovers.contains($0.id) && MetadataQuery.about($0.book).map(isISBN) == true }
    }

    private func isISBN(_ query: MetadataQuery) -> Bool {
        if case .isbn = query { return true }
        return false
    }

    /// Fetches and prepares a cover for each gap, ISBN only — never a
    /// Title+Author guess at which picture belongs to which edition. Skips a
    /// book with no candidate, no cover URL, or bytes that are not a picture
    /// at all (`CoverImage.prepare`, the same check `Set Cover…` applies); the
    /// count in `.done` is only ever what actually landed.
    func fetchCovers(for gaps: [LibraryEntry]) async -> [(entry: LibraryEntry, data: Data)] {
        var found: [(entry: LibraryEntry, data: Data)] = []
        for entry in gaps {
            guard !Task.isCancelled else { break }
            guard let url = await FillMissingFields.coverURL(for: entry.book, fetcher: fetcher) else { continue }
            guard let raw = try? await loadImage(url) else { continue }
            guard case .success(let prepared) = CoverImage.prepare(raw) else { continue }
            found.append((entry, prepared))
        }
        return found
    }
}
