import Foundation
import Testing

@testable import ShelfCore

#if canImport(ObjectiveC)
    /// Undo and redo with a real `UndoManager`, the way the window uses it: the
    /// step answers at once and the write follows in a `Task`.
    @MainActor
    @Suite("Undo steps on a real undo manager")
    struct UndoStepsTests {
        /// Stands in for the library model: a value, written asynchronously.
        @MainActor private final class Model {
            var value = "old"
            let writes = PendingWrites()

            func set(_ new: String, steps: UndoSteps, manager: UndoManager) {
                steps.record(undo: value, redo: new, for: self, named: "Rename", on: manager) { model, step in
                    model.write(step)
                    return true
                }
                write(new)
            }

            private func write(_ new: String) {
                writes.enqueue { self.value = new }
            }
        }

        private func manager() -> UndoManager {
            let manager = UndoManager()
            // No run loop turns in a test, so the groups are made by hand.
            manager.groupsByEvent = false
            return manager
        }

        @Test("redo is offered the moment undo returns, and both can be pressed again and again")
        func redoAtOnce() async {
            let manager = manager()
            let steps = UndoSteps()
            let model = Model()
            manager.beginUndoGrouping()
            model.set("new", steps: steps, manager: manager)
            manager.endUndoGrouping()
            await model.writes.finish()

            for _ in 1...2 {
                manager.undo()
                #expect(manager.canRedo)
                #expect(!manager.canUndo)
                #expect(manager.redoActionName == "Rename")
                await model.writes.finish()
                #expect(model.value == "old")

                manager.redo()
                #expect(manager.canUndo)
                #expect(!manager.canRedo)
                await model.writes.finish()
                #expect(model.value == "new")
            }
        }

        @Test("a step with nothing left to act on offers no redo")
        func nothingToRedo() {
            let manager = manager()
            let steps = UndoSteps()
            let model = Model()
            manager.beginUndoGrouping()
            steps.record(undo: 1, redo: 2, for: model, named: nil, on: manager) { _, _ in false }
            manager.endUndoGrouping()
            manager.undo()
            #expect(!manager.canRedo)
        }

        @Test("changing the library takes its steps off both stacks and leaves the others")
        func dropped() async {
            let manager = manager()
            let steps = UndoSteps()
            let model = Model()
            let field = Model()
            for value in ["one", "two"] {
                manager.beginUndoGrouping()
                model.set(value, steps: steps, manager: manager)
                manager.endUndoGrouping()
            }
            manager.undo()
            #expect(manager.canUndo && manager.canRedo)

            steps.dropAll(for: model)
            #expect(!manager.canUndo)
            #expect(!manager.canRedo)

            manager.beginUndoGrouping()
            field.set("typed", steps: UndoSteps(), manager: manager)
            manager.endUndoGrouping()
            steps.dropAll(for: model)
            #expect(manager.canUndo)
        }
    }
#endif

@MainActor
@Suite("Writes one after another")
struct PendingWritesTests {
    @Test("each write starts when the one before it is done, and finish waits for all of them")
    func inOrder() async {
        let writes = PendingWrites()
        var log: [String] = []
        for number in 1...3 {
            writes.enqueue {
                log.append("start \(number)")
                await Task.yield()
                try? await Task.sleep(for: .milliseconds(5))
                log.append("end \(number)")
                // Added while somebody already waits.
                if number == 3 { writes.enqueue { log.append("late") } }
            }
        }
        await writes.finish()
        #expect(log == ["start 1", "end 1", "start 2", "end 2", "start 3", "end 3", "late"])
    }

    @Test("quitting waits for a queue that moves, and not for a write that is stuck")
    func givingUp() async {
        let writes = PendingWrites()
        #expect(await writes.finish(givingUpAfter: .seconds(5)))
        for _ in 1...5 {
            writes.enqueue { try? await Task.sleep(for: .milliseconds(5)) }
        }
        #expect(!writes.isEmpty)
        #expect(await writes.finish(givingUpAfter: .seconds(30)))
        #expect(writes.isEmpty)

        let stuck = writes.enqueue { try? await Task.sleep(for: .seconds(60)) }
        #expect(await !writes.finish(givingUpAfter: .milliseconds(50)))
        stuck.cancel()
        await writes.finish()
    }

    @Test("several changes to one book started at once all reach its metadata.opf")
    func nothingIsLost() async throws {
        let temporary = try TemporaryFolder()
        let library = Library(root: temporary.url)
        let index = try LibraryIndex(inMemory: "pending-\(UUID().uuidString)")
        let entry = LibraryEntry(book: Book(title: "Emma", authors: ["Jane Austen"]), number: 1, folder: "Emma (1)")
        try OPFDocument.write(entry.book, to: library.root.appendingPathComponent(entry.folder))
        let editor = MetadataEditor(library: library)
        let writes = PendingWrites()
        for number in 1...20 {
            let changes = [
                MetadataChange.make(from: entry.book) { $0.publisher = "Publisher \(number)" },
                MetadataChange.make(from: entry.book) { $0.coverGeneration = number },
            ]
            for change in changes {
                writes.enqueue { _ = try? await editor.apply(change, to: entry, in: index) }
            }
            await writes.finish()
            let written = try #require(try await index.entry(id: entry.id)).book
            #expect(written.publisher == "Publisher \(number)")
            #expect(written.coverGeneration == number)
        }
    }

    /// What "Fill Missing Fields…" starts for one book, and its undo: a field
    /// and a cover at once, neither waiting for the other.
    @Test("a field and a cover for the same book, 200 times, and neither is lost")
    func fieldAndCover() async throws {
        let temporary = try TemporaryFolder()
        let library = Library(root: temporary.url)
        let index = try LibraryIndex(inMemory: "pending-\(UUID().uuidString)")
        let first = LibraryEntry(book: Book(title: "Emma", authors: ["Jane Austen"]), number: 1, folder: "Emma (1)")
        let folder = library.root.appendingPathComponent(first.folder)
        try OPFDocument.write(first.book, to: folder)
        try await index.save(first)
        let editor = MetadataEditor(library: library)
        let gone = FolderDisposal { url in
            try FileManager.default.removeItem(at: url)
            return nil
        }
        let picture = Data([0xFF, 0xD8, 0xFF, 0xE0]) + Data(repeating: 0, count: 64)
        let writes = PendingWrites()
        var lost = 0
        for number in 1...200 {
            let before = try #require(try await index.entry(id: first.id))
            let change = MetadataChange.make(from: before.book) { $0.publisher = "Publisher \(number)" }
            writes.enqueue { _ = try? await editor.apply(change, to: before, in: index) }
            writes.enqueue {
                guard let current = try? await index.entry(id: first.id) else { return }
                _ = try? await CoverReplacement.commit(
                    picture, to: current, library: library, index: index, disposal: gone)
            }
            await writes.finish()
            let written = try OPFDocument.read(
                Data(contentsOf: folder.appendingPathComponent("metadata.opf")), fallbackTitle: "x"
            ).book
            if written.publisher != "Publisher \(number)" || written.coverGeneration != number { lost += 1 }
        }
        #expect(lost == 0)
    }

    /// A loop of single edits starts one write per book, and each of them asks
    /// the index for the totals and filters the whole library again.
    @Test("no command writes a list of books one edit at a time")
    func listsGoInOneBatch() throws {
        let model = try #require(
            try LocalisationTests.swiftSources().first { $0.lastPathComponent == "LibraryModel.swift" })
        let source = try String(contentsOf: model, encoding: .utf8)
        let loops = source.matches(of: #/for [^\n]* in [^\n]*\{\s*apply\(/#).map { String($0.output) }
        #expect(loops.isEmpty, "\(loops)")
    }
}
