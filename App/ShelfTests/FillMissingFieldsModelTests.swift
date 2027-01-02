import Foundation
import ShelfCore
import XCTest

/// What the "Fill Missing Fields…" sheet shows when it is closed, opened again
/// and closed in the middle. The services are a stand-in; nothing is asked.
@MainActor
final class FillMissingFieldsModelTests: XCTestCase {
    /// Answers every question with nothing, and only when it is let go.
    private actor SlowService: MetadataTransport {
        private(set) var asked = 0
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private var isOpen = false

        func fetch(_ url: URL, userAgent: String, timeout: Duration) async throws -> (Data: Data, status: Int) {
            asked += 1
            if !isOpen { await withCheckedContinuation { waiting.append($0) } }
            return (Data("{}".utf8), 200)
        }

        func open() {
            isOpen = true
            waiting.forEach { $0.resume() }
            waiting = []
        }

        func waitUntilAsked() async {
            while asked == 0 { try? await Task.sleep(for: .milliseconds(2)) }
        }
    }

    private let service = SlowService()

    private func model() -> FillMissingFieldsModel {
        let policy = NetworkPolicy(
            userAgent: "test", minimumInterval: .milliseconds(1), timeout: .seconds(1), maximumAttempts: 1)
        return FillMissingFieldsModel(
            fetcher: MetadataFetcher(transport: service, policy: policy),
            libraryRoot: FileManager.default.temporaryDirectory,
            loadImage: { _ in throw CancellationError() })
    }

    private let books = (1...4).map { number in
        LibraryEntry(
            book: Book(title: "Emma", authors: ["Jane Austen"], identifiers: ["isbn": "9780306406157"]),
            number: number, folder: "Emma (\(number))")
    }

    func testOpeningAgainStartsAtTheBeginning() async {
        let model = model()
        await service.open()
        model.begin(over: books)
        await model.finishRunning()
        guard case .ready = model.phase else { return XCTFail("\(String(describing: model.phase))") }
        model.markDone(booksFilled: 1, coversFilled: 0)

        model.reset()
        XCTAssertEqual(model.phase, .choosingSource)
    }

    func testClosingStopsTheSearchAndItsResultIsDropped() async {
        let model = model()
        model.begin(over: books)
        await service.waitUntilAsked()
        model.reset()
        XCTAssertEqual(model.phase, .choosingSource)

        await service.open()
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(model.phase, .choosingSource)
        // The questions of the book it was at, and none about the other three.
        let asked = await service.asked
        XCTAssertLessThanOrEqual(asked, 4)
    }

    func testASearchStartedAfterACancelledOneIsNotDisturbedByIt() async {
        let model = model()
        model.begin(over: books)
        await service.waitUntilAsked()
        model.reset()
        model.begin(over: [])
        await model.finishRunning()
        await service.open()
        try? await Task.sleep(for: .milliseconds(100))
        guard case .ready(let result) = model.phase else { return XCTFail("\(String(describing: model.phase))") }
        XCTAssertTrue(result.unchanged.isEmpty)
    }

    func testClosingStopsTheWritingBeforeItWrites() async {
        let model = model()
        var wrote = false
        model.apply {
            _ = await model.fetchCovers(for: self.books)
            guard !Task.isCancelled else { return }
            wrote = true
        }
        await service.waitUntilAsked()
        model.reset()
        await service.open()
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(wrote)
    }

    /// The library must not be changed while this is true: nothing of the
    /// preview is on the disk before its covers are loaded.
    func testApplyingLastsUntilTheWritingIsThrough() async {
        let model = model()
        var wasApplying = false
        model.apply { wasApplying = model.isApplying }
        XCTAssertTrue(model.isApplying)
        await model.finishRunning()
        XCTAssertTrue(wasApplying)
        XCTAssertFalse(model.isApplying)

        model.apply { try? await Task.sleep(for: .seconds(30)) }
        XCTAssertTrue(model.isApplying)
        model.reset()
        XCTAssertFalse(model.isApplying)
    }
}
