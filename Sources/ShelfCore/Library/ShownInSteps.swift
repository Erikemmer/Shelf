import Foundation

/// Shows something that arrives in steps, a small picture and then the sharp
/// one, for as long as it is still wanted.
///
/// Cancelling a task does not stop a load that is under way: it comes back with
/// its picture all the same. Without the check after each `await`, a slow cover
/// of the book before replaces the one of the book on screen.
@MainActor
public func showInSteps<Value>(
    _ steps: [@MainActor () async -> Value?], show: @MainActor (Value?) -> Void
) async {
    for step in steps {
        let value = await step()
        guard !Task.isCancelled else { return }
        show(value)
    }
}
