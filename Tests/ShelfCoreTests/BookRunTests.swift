import Foundation
import Testing

@testable import ShelfCore

/// A run over many books that a person can stop. What went wrong in the app:
/// "Cancel" closed the sheet, the work went on, and the next progress update
/// opened the sheet again.
@MainActor
@Suite("Stopping a run between two books")
struct BookRunTests {

    /// Long, because the main actor can be busy with other tests for seconds.
    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(60)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
    }

    @Test("stop reaches the work, and what it had finished is handed over")
    func stops() async {
        let run = BookRun()
        var seen = 0
        var result: Int?
        run.start { report -> Int in
            var finished = 0
            while !Task.isCancelled {
                finished += 1
                report(finished)
                try? await Task.sleep(for: .milliseconds(5))
            }
            return finished
        } progress: {
            seen = $0
        } finish: {
            result = try? $0.get()
        }
        #expect(run.isRunning)
        await waitUntil { seen >= 1 }
        run.stop()
        #expect(run.isStopping)
        await waitUntil { !run.isRunning }

        #expect((result ?? 0) >= 1)
        #expect(!run.isStopping)
    }

    @Test("no progress arrives after the end")
    func nothingAfterTheEnd() async {
        let run = BookRun()
        var log: [String] = []
        run.start { report in
            for book in 0..<200 { report(book) }
        } progress: { _ in
            log.append("progress")
        } finish: { _ in
            log.append("end")
        }
        await waitUntil { !run.isRunning }
        for _ in 0..<20 { await Task.yield() }
        #expect(log.last == "end")
        #expect(log.filter { $0 == "end" }.count == 1)
    }

    @Test("quitting stops the run and waits for the book in hand, but not for ever")
    func stopAndWait() async {
        let run = BookRun()
        run.start { (_: @Sendable (Int) -> Void) in
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
        } progress: { _ in
        } finish: { _ in
        }
        #expect(await run.stopAndWait(atMost: .seconds(60)))
        #expect(!run.isRunning)
        #expect(await run.stopAndWait(atMost: .zero))

        run.start { (_: @Sendable (Int) -> Void) in
            // Deaf to being stopped, like a disk that no longer answers.
            await Task.detached { try? await Task.sleep(for: .seconds(2)) }.value
        } progress: { _ in
        } finish: { _ in
        }
        #expect(await !run.stopAndWait(atMost: .milliseconds(50)))
        await waitUntil { !run.isRunning }
    }
}
