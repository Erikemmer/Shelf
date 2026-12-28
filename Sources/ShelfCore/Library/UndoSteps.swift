// `UndoManager` exists in Apple's Foundation only; the Linux build has no
// window to undo in.
#if canImport(ObjectiveC)
    import Foundation

    /// Puts steps on a window's `UndoManager`, and takes them off again.
    ///
    /// **Redo is why this is a type.** `UndoManager` files a step under redo only
    /// while it is still inside the undo call. A step registered from a `Task`
    /// comes too late and lands on the undo stack: ⇧⌘Z does nothing and ⌘Z goes
    /// back and forth. `record` registers the way back itself, before it returns,
    /// so a caller cannot get that wrong; only the write may be asynchronous.
    @MainActor
    public final class UndoSteps {
        /// Weak: a window's undo manager goes when the window goes.
        private let managers = NSHashTable<UndoManager>.weakObjects()

        public init() {}

        /// One step with no built-in way forward again. The caller registers the
        /// redo itself, synchronously, from inside `step`.
        public func register<Target: AnyObject & Sendable>(
            for target: Target, named name: String?, on manager: UndoManager?,
            _ step: @escaping @MainActor (Target) -> Void
        ) {
            guard let manager else { return }
            managers.add(manager)
            manager.registerUndo(withTarget: target) { target in
                // `UndoManager` calls this on the thread that registered it,
                // which is the main thread; nothing here hops queues.
                MainActor.assumeIsolated { step(target) }
            }
            if let name { manager.setActionName(name) }
        }

        /// A step and its opposite, for as many ⌘Z and ⇧⌘Z as anybody presses.
        ///
        /// `perform` starts the write and answers whether there was anything to
        /// act on; without that, no redo is offered for a step that did nothing.
        public func record<Target: AnyObject & Sendable, Step: Sendable>(
            undo: Step, redo: Step, for target: Target, named name: String?, on manager: UndoManager?,
            perform: @escaping @MainActor (Target, Step) -> Bool
        ) {
            register(for: target, named: name, on: manager) { [weak self, weak manager] target in
                guard perform(target, undo) else { return }
                self?.record(
                    undo: redo, redo: undo, for: target, named: name, on: manager, perform: perform)
            }
        }

        /// Takes every step of a target off every stack it was put on: its
        /// library is no longer the one that is open.
        public func dropAll(for target: AnyObject) {
            for manager in managers.allObjects { manager.removeAllActions(withTarget: target) }
        }
    }
#endif
