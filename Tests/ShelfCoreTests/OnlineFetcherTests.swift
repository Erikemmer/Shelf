import Foundation
import Testing

@testable import ShelfCore
@testable import ShelfFixtures

/// What a request that never got an answer throws.
///
/// **Not `URLError`.** That type lives in `FoundationNetworking` on Linux, which
/// `ShelfCore` does not import and must not need — the core builds on Linux and
/// the tests run there. A struct of three lines costs nothing and keeps the
/// test target as portable as the target it tests.
struct NoAnswer: Error, LocalizedError {
    var errorDescription: String? { "the request did not get an answer" }
}

/// A transport that answers from a script instead of from a socket.
///
/// This is the seam the whole online feature is testable through: everything
/// above it — which URL, how often, what a 503 means, whether this was asked
/// before — is here in the core, and only the socket is in the app.
actor ScriptedTransport: MetadataTransport {
    struct Answer: Sendable {
        var status: Int
        var body: Data
        /// The request never got an answer at all.
        var silent: Bool = false
    }

    private var answers: [Answer]
    private(set) var asked: [URL] = []
    private(set) var askedAt: [ContinuousClock.Instant] = []

    init(_ answers: [Answer]) { self.answers = answers }

    func fetch(_ url: URL, userAgent: String, timeout: Duration) async throws -> (Data: Data, status: Int) {
        asked.append(url)
        askedAt.append(ContinuousClock.now)
        let answer = answers.isEmpty ? Answer(status: 200, body: Data("{}".utf8)) : answers.removeFirst()
        if answer.silent { throw NoAnswer() }
        return (answer.body, answer.status)
    }
}

@Suite("Asking the services, and behaving while doing it")
struct MetadataFetcherTests {
    private func fixture(_ name: String) throws -> Data { try OnlineFixture.data(name) }

    private func quick(
        _ answers: [ScriptedTransport.Answer], cache: ResponseCache? = nil
    ) -> (
        MetadataFetcher, ScriptedTransport
    ) {
        let transport = ScriptedTransport(answers)
        // A tenth of the shipped second, so the tests are quick and the pacing
        // is still the thing being measured.
        let policy = NetworkPolicy(
            userAgent: NetworkPolicy.standard.userAgent, minimumInterval: .milliseconds(100),
            timeout: .seconds(1), maximumAttempts: 3)
        return (MetadataFetcher(transport: transport, cache: cache, policy: policy), transport)
    }

    @Test("both services are asked about one book, and their candidates come back as one list")
    func bothServices() async throws {
        let (fetcher, transport) = quick([
            .init(status: 200, body: try fixture("openlibrary-isbn-9780132350884.json")),
            .init(status: 200, body: try fixture("googlebooks-volume-reconstructed.json")),
        ])
        let result = await fetcher.candidates(for: .isbn("9780132350884"))

        #expect(await transport.asked.count == 2)
        #expect(result.problems.isEmpty)
        #expect(Set(result.candidates.map(\.source)) == [.openLibrary, .googleBooks])
        // Both repeat the ISBN back, so both score 100 and the tie is broken by
        // the order the services are declared in — the list is the same list on
        // every run, which is what makes a candidate list something a person can
        // point at.
        #expect(result.ranked.map(\.score) == [100, 100])
        #expect(result.ranked.first?.candidate.source == .openLibrary)
    }

    /// The finding of the Sprint 6 proof run, as a test: Google Books answered
    /// **429 to all ten ISBNs** — the shared anonymous quota, exhausted before
    /// Shelf asked anything. The window must survive that quietly and still
    /// show what the other service knows (CONCEPT §9).
    @Test("a service that refuses still leaves the other service's answer")
    func oneServiceRefuses() async throws {
        let (fetcher, _) = quick([
            .init(status: 200, body: try fixture("openlibrary-isbn-9780441013593.json")),
            .init(status: 429, body: try fixture("googlebooks-quota-exceeded-429.json")),
        ])
        let result = await fetcher.candidates(for: .isbn("9780441013593"))

        #expect(result.candidates.count == 1)
        #expect(result.candidates.first?.source == .openLibrary)
        #expect(result.problems.count == 1)
        #expect(result.statusLine?.contains("429") == true)
        #expect(result.statusLine?.contains("Google Books") == true)
        #expect(result.failedSources == [.googleBooks])
        // One failure is said in full: the sentence is short and it is useful.
        #expect(result.briefProblem(result.failedSources) == result.statusLine)
    }

    /// A 429 is the service saying "stop". The answer to being told to stop is
    /// to stop — one request, not three.
    @Test("a refusal is not repeated")
    func noRetryForARefusal() async throws {
        let (fetcher, transport) = quick([
            .init(status: 429, body: Data("{}".utf8)),
            .init(status: 404, body: Data("{}".utf8)),
        ])
        _ = await fetcher.candidates(for: .isbn("9780441013593"))
        #expect(await transport.asked.count == 2, "one request per service, and neither repeated")
    }

    @Test("a 5xx is tried again, and the second answer counts")
    func retryForAServerError() async throws {
        let (fetcher, transport) = quick([
            .init(status: 503, body: Data()),
            .init(status: 200, body: try fixture("openlibrary-isbn-9780441013593.json")),
            .init(status: 404, body: Data("{}".utf8)),
        ])
        let result = await fetcher.candidates(for: .isbn("9780441013593"))
        #expect(await transport.asked.count == 3)
        #expect(result.candidates.count == 1)
    }

    /// The three "timeouts" in the first proof run all answered in under three
    /// seconds when asked again. A request that never got an answer is retried
    /// for the same reason a 503 is: nothing was said, so nothing was refused.
    @Test("a request that got no answer at all is tried again")
    func retryForNoAnswer() async throws {
        let (fetcher, transport) = quick([
            .init(status: 0, body: Data(), silent: true),
            .init(status: 200, body: try fixture("openlibrary-isbn-9780441013593.json")),
            .init(status: 404, body: Data("{}".utf8)),
        ])
        let result = await fetcher.candidates(for: .isbn("9780441013593"))
        #expect(await transport.asked.count == 3)
        #expect(result.candidates.count == 1)
    }

    @Test("a service that never answers gives up after three tries, with a sentence")
    func givesUp() async throws {
        let (fetcher, transport) = quick([
            .init(status: 0, body: Data(), silent: true),
            .init(status: 0, body: Data(), silent: true),
            .init(status: 0, body: Data(), silent: true),
            .init(status: 404, body: Data("{}".utf8)),
        ])
        let result = await fetcher.candidates(for: .isbn("9780441013593"))
        #expect(await transport.asked.count == 4)
        #expect(result.problems.count == 2)
        #expect(result.isEmpty)
        // Two are named rather than recited: both sentences together came to
        // 130 characters and the sidebar showed "…could not be foun…".
        #expect(result.briefProblem(result.failedSources) == "Open Library and Google Books did not answer.")
    }

    /// Two free services with no API key are two people's servers paying for
    /// Shelf's curiosity. One request per second each, and counted per service
    /// because a second between Shelf and Open Library says nothing about Shelf
    /// and Google.
    @Test("two questions to one service are spaced apart")
    func pacing() async throws {
        let (fetcher, transport) = quick([
            .init(status: 404, body: Data("{}".utf8)), .init(status: 404, body: Data("{}".utf8)),
            .init(status: 404, body: Data("{}".utf8)), .init(status: 404, body: Data("{}".utf8)),
        ])
        _ = await fetcher.candidates(for: .isbn("9780441013593"))
        _ = await fetcher.candidates(for: .isbn("9780132350884"))

        let times = await transport.askedAt
        #expect(times.count == 4)
        // The two Open Library requests are the first and the third.
        #expect(times[2] - times[0] >= .milliseconds(100))
        #expect(times[3] - times[1] >= .milliseconds(100))
    }

    @Test("a service named in skipping is not asked at all")
    func skippingAService() async throws {
        let (fetcher, transport) = quick([.init(status: 200, body: try fixture("openlibrary-isbn-9780441013593.json"))])
        let result = await fetcher.candidates(for: .isbn("9780441013593"), skipping: [.googleBooks])

        #expect(await transport.asked.count == 1, "only Open Library was asked")
        #expect(result.candidates.count == 1)
        #expect(result.skippedSources == [.googleBooks])
        #expect(result.problems.isEmpty, "a service skipped on purpose is not a failure")
    }

    @Test("skipping every service asks nobody and still answers")
    func skippingEveryService() async {
        let (fetcher, transport) = quick([])
        let result = await fetcher.candidates(for: .isbn("9780441013593"), skipping: Set(MetadataSource.allCases))
        #expect(await transport.asked.isEmpty)
        #expect(result.isEmpty)
        #expect(result.skippedSources == Set(MetadataSource.allCases))
    }

    @Test("refusedTooManyRequests names only a service that answered 429 just now")
    func refusedTooManyRequestsNamesFreshRefusals() async {
        let (fetcher, _) = quick([
            .init(status: 200, body: Data("{\"docs\": []}".utf8)),
            .init(status: 429, body: Data("{}".utf8)),
        ])
        let result = await fetcher.candidates(for: .isbn("9780441013593"))
        #expect(result.refusedTooManyRequests == [.googleBooks])

        // A service that was skipped, not asked, never counts as "just refused" —
        // it said nothing this time, so there is nothing fresh to report.
        let (skippingFetcher, _) = quick([])
        let skipped = await skippingFetcher.candidates(for: .isbn("x"), skipping: [.googleBooks, .openLibrary])
        #expect(skipped.refusedTooManyRequests.isEmpty)
    }

    /// Two books looked up at once must not become two requests in one second.
    @Test("questions that start together are spaced apart as well")
    func pacingAtOnce() async throws {
        let (fetcher, transport) = quick([])
        await withTaskGroup(of: Void.self) { group in
            for key in ["/works/OL1W", "/works/OL2W", "/works/OL3W"] {
                group.addTask { _ = await fetcher.openLibraryWorkDescription(key: key) }
            }
        }
        let times = await transport.askedAt.sorted()
        #expect(times.count == 3)
        // A little less than the interval: the clock is read after the wait.
        #expect(times[1] - times[0] >= .milliseconds(90))
        // From the first, not the second: on a busy machine that one may have
        // been late, and the third is still on time.
        #expect(times[2] - times[0] >= .milliseconds(190))
    }

    /// The sign-in page of a hotel network says 200. Stored, it would be the
    /// answer for thirty days.
    @Test("an answer nobody can read is not kept", arguments: ["<html>Sign in</html>", "", "[1, 2"])
    func unreadableAnswersAreNotKept(body: String) async throws {
        let folder = try TemporaryFolder()
        let cache = ResponseCache(folder: folder.url)
        let (first, _) = quick([.init(status: 200, body: Data(body.utf8))], cache: cache)
        _ = await first.openLibraryWorkDescription(key: "/works/OL1W")

        let good = Data(#"{"description": "A desert planet."}"#.utf8)
        let (second, transport) = quick([.init(status: 200, body: good)], cache: cache)
        let answer = await second.openLibraryWorkDescription(key: "/works/OL1W")
        #expect(answer.description == "A desert planet.")
        #expect(await transport.asked.count == 1)
    }

    /// And one an older Shelf stored is asked for again.
    @Test("an unreadable answer already on disk is not believed")
    func unreadableAnswerOnDisk() async throws {
        let folder = try TemporaryFolder()
        let cache = ResponseCache(folder: folder.url)
        let request = try #require(MetadataEndpoint.workRequest(key: "/works/OL1W"))
        await cache.write(Data("<html>".utf8), for: request.cacheKey)
        let (fetcher, transport) = quick([], cache: cache)
        _ = await fetcher.openLibraryWorkDescription(key: "/works/OL1W")
        #expect(await transport.asked.count == 1)
    }

    @Test(
        "a key out of an answer is only ever a key",
        arguments: ["/works/OL1W/../../search", "/works/OL1W?q=x", "@example.org/", "", "/works/"])
    func keysAreChecked(key: String) {
        #expect(MetadataEndpoint.workRequest(key: key) == nil)
        #expect(MetadataEndpoint.editionByKeyRequest(key) == nil)
    }

    @Test("a real key still makes a request")
    func realKeys() {
        #expect(MetadataEndpoint.workRequest(key: "/works/OL893415W") != nil)
        #expect(MetadataEndpoint.editionByKeyRequest("OL7353617M") != nil)
    }

    @Test("an answer already on disk is not asked for again")
    func theCacheAnswers() async throws {
        let folder = try TemporaryFolder()
        let cache = ResponseCache(folder: folder.url)
        let body = try fixture("openlibrary-isbn-9780441013593.json")

        let (first, transport) = quick(
            [.init(status: 200, body: body), .init(status: 404, body: Data("{}".utf8))], cache: cache)
        _ = await first.candidates(for: .isbn("9780441013593"))
        #expect(await transport.asked.count == 2)

        let (second, again) = quick(
            [.init(status: 200, body: body), .init(status: 404, body: Data("{}".utf8))], cache: cache)
        let result = await second.candidates(for: .isbn("9780441013593"))
        // Open Library's answer came off the disk; Google's 404 was never
        // stored, so that one is asked again.
        #expect(await again.asked.count == 1)
        #expect(result.candidates.count == 1)
        #expect(await second.cacheHits == 1)
    }
}

@Suite("Manners towards somebody else's server")
struct NetworkPolicyTests {
    @Test("only a server error is worth asking again about")
    func whatIsRetried() {
        let policy = NetworkPolicy.standard
        #expect(policy.shouldRetry(status: 500))
        #expect(policy.shouldRetry(status: 503))
        #expect(!policy.shouldRetry(status: 429), "a 429 is an instruction, not a hiccup")
        #expect(!policy.shouldRetry(status: 404))
        #expect(!policy.shouldRetry(status: 200))
    }

    @Test("the wait between tries widens")
    func backoff() {
        let policy = NetworkPolicy.standard
        #expect(policy.backoff(afterAttempt: 1) == .seconds(1))
        #expect(policy.backoff(afterAttempt: 2) == .seconds(2))
        #expect(policy.backoff(afterAttempt: 3) == .seconds(4))
    }

    /// The only thing that leaves this Mac is the ISBN or the title being
    /// looked up. The User-Agent says who is asking and nothing about whom it
    /// is asking for.
    @Test("the user agent names the project and nothing about the person")
    func userAgent() {
        let agent = NetworkPolicy.standard.userAgent
        #expect(agent.hasPrefix("Shelf"))
        #expect(agent.contains("github.com/Erikemmer/Shelf"))
        #expect(!agent.contains("@"))
        #expect(!agent.contains("0.1.0"), "the version is the running app's, not the first one's")
    }
}

@Suite("The answers kept on disk")
struct ResponseCacheTests {
    @Test("what was written comes back, and what was never written does not")
    func roundTrip() async throws {
        let folder = try TemporaryFolder()
        let cache = ResponseCache(folder: folder.url)
        await cache.write(Data("{\"docs\":[]}".utf8), for: "openlibrary-abc")

        #expect(await cache.read("openlibrary-abc") == Data("{\"docs\":[]}".utf8))
        #expect(await cache.read("openlibrary-nothing") == nil)
        #expect(await cache.size() > 0)
    }

    @Test("an answer older than the cache allows is not used")
    func staleAnswers() async throws {
        let folder = try TemporaryFolder()
        let cache = ResponseCache(folder: folder.url, maximumAge: 0)
        await cache.write(Data("{}".utf8), for: "openlibrary-abc")
        #expect(await cache.read("openlibrary-abc") == nil)
    }

    @Test("clearing removes the answers and leaves the folder")
    func clearing() async throws {
        let folder = try TemporaryFolder()
        let cache = ResponseCache(folder: folder.url)
        await cache.write(Data("{}".utf8), for: "openlibrary-abc")
        await cache.clear()

        #expect(await cache.read("openlibrary-abc") == nil)
        #expect(FileManager.default.fileExists(atPath: folder.url.path))
    }

    /// A cache that cannot be written is not an error: the lookup worked, and
    /// the only cost is asking again next time.
    @Test("a folder that cannot be made costs nothing")
    func unwritable() async throws {
        let cache = ResponseCache(folder: URL(fileURLWithPath: "/dev/null/nowhere"))
        await cache.write(Data("{}".utf8), for: "x")
        #expect(await cache.read("x") == nil)
    }
}

@Suite("An answer has a size limit")
struct LimitedBodyTests {
    private func bytes(_ count: Int) -> AsyncStream<UInt8> {
        AsyncStream { stream in
            for _ in 0..<count { stream.yield(7) }
            stream.finish()
        }
    }

    @Test("up to the limit it is read, beyond it is refused")
    func limit() async throws {
        #expect(try await LimitedBody.collect(bytes(100), limit: 100).count == 100)
        await #expect(throws: LimitedBody.TooLarge.self) {
            _ = try await LimitedBody.collect(bytes(101), limit: 100)
        }
    }
}
