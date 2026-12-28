import ShelfCore
import SwiftUI

/// The question a damaged `library.json` leads to. Nothing in the library has
/// been written when it appears; "Repair" is what allows it.
struct LibraryRepairDialog: ViewModifier {
    @Environment(LibraryModel.self) private var model

    func body(content: Content) -> some View {
        content.confirmationDialog(
            question, isPresented: isAsking, titleVisibility: .visible, presenting: model.pendingRepair
        ) { library in
            Button(Loc.string("Repair Library")) {
                model.pendingRepair = nil
                Task { await model.repair(library) }
            }
            Button(Loc.string("Cancel"), role: .cancel) { model.pendingRepair = nil }
        } message: { library in
            Text(explanation(for: library))
        }
    }

    private var isAsking: Binding<Bool> {
        Binding(
            get: { model.pendingRepair != nil },
            set: { if !$0 { model.pendingRepair = nil } })
    }

    private var question: String {
        guard let library = model.pendingRepair else { return "" }
        return Loc.string("Repair “%@”?", library.name)
    }

    private func explanation(for library: Library) -> String {
        let intro = Loc.string(
            "The file library.json in this library is damaged. Your books are safe. Shelf keeps the "
                + "damaged file and rebuilds the index from the book folders.")
        let source =
            LibraryRepair.hasUsableBackup(library)
            ? Loc.string("The settings and shelves come from the version before the last change.")
            : Loc.string(
                "There is no earlier version. Shelves that hold books come back from the books; empty "
                    + "shelves, the names of custom columns, corrected sort names and saved devices are lost.")
        return [intro, source].joined(separator: " ")
    }
}
