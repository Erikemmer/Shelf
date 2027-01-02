import ShelfCore
import SlateKit
import SwiftUI

/// Ends a merge, organise or export after the book in hand. The sheet stays
/// until then, because what has been done by that time is worth saying.
struct StopRunButton: View {
    @Environment(LibraryModel.self) private var model

    var body: some View {
        Button(Loc.string("Stop")) { model.stopBookRun() }
            .keyboardShortcut(.cancelAction)
            .disabled(model.isStoppingBookRun)
    }
}

/// Above the result of a run that was stopped, which otherwise reads like one
/// that did everything.
struct StoppedRunNote: View {
    @Environment(LibraryModel.self) private var model

    var body: some View {
        if model.wasBookRunStopped {
            Text(Loc.string("Stopped. What is listed here is done, the rest is as it was."))
                .font(.callout)
                .foregroundStyle(Slate.accent)
        }
    }
}
