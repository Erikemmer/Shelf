import AppKit
import ShelfCore

/// What is going on in the library, and what may begin beside it.
extension LibraryModel {
    // MARK: What may begin now

    /// Whether something is moving or writing books, or working out how to, and
    /// would go on in whatever library is open when it is done.
    var isWritingBooks: Bool {
        if isRebuilding || isImportRunning { return true }
        // Pressed, and still loading covers: leaving now would drop them
        // without a word.
        if fillMissingFields?.isApplying == true || onlineMetadata?.isFetchingCover == true { return true }
        // A run whose sheet is gone. An export only reads what it leaves.
        if bookRun.isRunning, exportPhase == nil { return true }
        switch organizePhase {
        case .planning, .running: return true
        case .ready, .done, nil: break
        }
        switch mergePhase {
        case .planning, .running: return true
        case .ready, .done, nil: break
        }
        switch epubWritePhase {
        case .planning, .running: return true
        case .ready, .done, nil: return false
        }
    }

    /// Asked by everything that opens or closes a library. A folder dropped on
    /// the Dock icon comes past every disabled menu item, so it says why not.
    func mayLeaveLibrary() -> Bool {
        guard let library, isWritingBooks else { return true }
        errorMessage = Loc.string(
            "Shelf is still working on the books of “%@”. Wait until it is done, or stop it, and "
                + "try again.", library.name)
        return false
    }

    /// What is open or going in this library (`LibraryOccupancy`).
    private var occupancy: LibraryOccupancy {
        var open: Set<LibraryWork> = []
        if isRebuilding { open.insert(.rebuild) }
        if isImportSheetPresented || isImportRunning || importModel?.phase.isBusy == true {
            open.insert(.importing)
        }
        if organizePhase != nil { open.insert(.organize) }
        if mergePhase != nil { open.insert(.merge) }
        if epubWritePhase != nil { open.insert(.bookFileWrite) }
        if isOrphanSheetPresented { open.insert(.orphans) }
        return LibraryOccupancy(
            open: open, isRunning: isLoading || isRebuilding || isImportRunning || bookRun.isRunning)
    }

    /// For the menu items of the commands that move books or write the index.
    var isChangingBooks: Bool { !occupancy.mayOpen }

    /// Asked by every one of those commands before it opens anything.
    func mayOpen() -> Bool { occupancy.mayOpen || refuseAsBusy() }

    /// Asked again by the button that carries a plan out.
    func mayRun(_ work: LibraryWork) -> Bool { occupancy.mayRun(work) || refuseAsBusy() }

    private func refuseAsBusy() -> Bool {
        errorMessage = Loc.string(
            "“%@” is busy with something else. Finish or close that first, and try again.", library?.name ?? "")
        return false
    }

    // MARK: Stopping a run between two books

    func stopBookRun() {
        bookRun.stop()
        isStoppingBookRun = bookRun.isStopping
    }

    func endBookRun() {
        wasBookRunStopped = bookRun.isStopping
        isStoppingBookRun = false
    }
}
