import Foundation

/// The commands that move book folders, or write the index, by themselves.
/// Any two of them at once would each work from what the other is changing.
public enum LibraryWork: CaseIterable, Sendable {
    case rebuild, importing, organize, merge, bookFileWrite, orphans
}

/// What the window has open or going, and what may therefore begin.
///
/// Two questions, because every one of these commands has two moments: opening
/// it reads the library and makes a plan, and its button carries the plan out.
/// A disabled menu item is not enough: a folder can be dropped, a banner
/// clicked, a context menu opened, and a sheet's button is still there when
/// something else has begun behind it.
public struct LibraryOccupancy: Sendable {
    /// Every command with its sheet on screen, or in any step.
    public var open: Set<LibraryWork>
    /// Whether one of them is past its button, or the library is still loading.
    public var isRunning: Bool

    public init(open: Set<LibraryWork> = [], isRunning: Bool = false) {
        self.open = open
        self.isRunning = isRunning
    }

    /// Whether a command may be opened. Not beside another one, and not a
    /// second time over itself: that would replace the progress of a run with
    /// a new plan.
    public var mayOpen: Bool { open.isEmpty && !isRunning }

    /// Whether the plan `work` is showing may be carried out.
    public func mayRun(_ work: LibraryWork) -> Bool {
        !isRunning && open.subtracting([work]).isEmpty
    }
}
