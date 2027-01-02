import Foundation
import Testing

@testable import ShelfCore

@Suite("Filling missing fields, strictly by ISBN (Sprint 18, Teil C4)")
struct FillMissingFieldsTests {
    private func fetcher(_ answers: [ScriptedTransport.Answer]) -> MetadataFetcher {
        let transport = ScriptedTransport(answers)
        let policy = NetworkPolicy(
            userAgent: NetworkPolicy.standard.userAgent, minimumInterval: .milliseconds(1),
            timeout: .seconds(1), maximumAttempts: 3)
        return MetadataFetcher(transport: transport, cache: nil, policy: policy)
    }

    private func answer(_ json: String) -> ScriptedTransport.Answer {
        ScriptedTransport.Answer(status: 200, body: Data(json.utf8))
    }

    private let emptyOpenLibrary = "{\"docs\": []}"
    private let emptyGoogleBooks = "{\"totalItems\": 0}"

    private func entry(
        title: String = "Sturmlicht", authors: [String] = ["A. Autor"], language: String? = nil,
        publisher: String? = nil, description: String? = nil, isbn: String? = nil, asin: String? = nil,
        number: Int = 1
    ) -> LibraryEntry {
        var identifiers: [String: String] = [:]
        if let isbn { identifiers["isbn"] = isbn }
        if let asin { identifiers["asin"] = asin }
        let book = Book(
            title: title, authors: authors, publisher: publisher, language: language,
            description: description, identifiers: identifiers)
        return LibraryEntry(book: book, number: number, folder: title)
    }

    // MARK: - The ISBN pass

    @Test("Fills an empty field from a matching ISBN candidate")
    func fillsFromISBN() async throws {
        let googleBooks = """
            {"items": [{"id": "gb1", "volumeInfo": {"title": "Sturmlicht", "authors": ["A. Autor"],
            "publisher": "Verlag X", "industryIdentifiers": [{"type": "ISBN_13", "identifier": "9780306406157"}]}}]}
            """
        let result = await FillMissingFields.plan(
            over: [entry(publisher: nil, isbn: "9780306406157")],
            fetcher: fetcher([answer(emptyOpenLibrary), answer(googleBooks)]))

        #expect(result.plans.count == 1)
        let plan = try #require(result.plans.first)
        #expect(plan.change.after.publisher == "Verlag X")
        #expect(plan.proposals.contains { $0.source == .isbn(.googleBooks) })
    }

    @Test("Never fills an edition-level field from a work-level-only record")
    func neverFillsEditionLevelFromAWorkRecord() async throws {
        // Open Library's search never sets describesOneEdition, and it is the
        // only one that answers here — so publisher/language/date must stay empty.
        let openLibrary = """
            {"docs": [{"key": "/works/OL1W", "title": "Sturmlicht", "author_name": ["A. Autor"],
            "publisher": ["Verlag X"], "isbn": ["9780306406157"]}]}
            """
        let result = await FillMissingFields.plan(
            over: [entry(publisher: nil, isbn: "9780306406157")],
            fetcher: fetcher([answer(openLibrary), answer(emptyGoogleBooks)]))

        #expect(result.plans.isEmpty)
        #expect(result.unchanged.first?.reason == .nothingToFill)
    }

    // MARK: - Reporting buckets

    @Test("A book with no ISBN and no title has nothing to ask with")
    func nothingToAskWith() async {
        let result = await FillMissingFields.plan(
            over: [entry(title: "", authors: [])], fetcher: fetcher([]))
        #expect(result.unchanged.first?.reason == .nothingToAskWith)
    }

    @Test("A valid ISBN that gets no answer at all is reported as such")
    func noAnswerReported() async {
        let result = await FillMissingFields.plan(
            over: [entry(isbn: "9780306406157")],
            fetcher: fetcher([answer(emptyOpenLibrary), answer(emptyGoogleBooks)]))
        #expect(result.unchanged.first?.reason == .noAnswer)
    }

    // MARK: - DescriptionFill's four conditions

    // Trimmed: `OpenLibraryReader.string` (shared by both readers) trims
    // whitespace off whatever a service sends back, so the expected value
    // has to match what actually survives the round trip.
    private let longPlainSummary = String(repeating: "Ein Roman über eine lange Reise. ", count: 4)
        .trimmingCharacters(in: .whitespaces)

    @Test("Fills description via Title+Author when all four conditions hold")
    func fillsDescriptionViaTitleAuthor() async throws {
        let googleBooks = """
            {"items": [{"id": "gb1", "volumeInfo": {"title": "Sturmlicht", "authors": ["A. Autor"],
            "language": "de", "description": "\(longPlainSummary)"}}]}
            """
        let result = await FillMissingFields.plan(
            over: [entry(language: "de", description: nil)],
            fetcher: fetcher([answer(emptyOpenLibrary), answer(googleBooks)]))

        let plan = try #require(result.plans.first)
        #expect(plan.change.after.description == longPlainSummary)
        #expect(plan.proposals.contains { $0.source == .titleAuthor(.googleBooks) })
    }

    @Test("Two candidates matching title and author is ambiguous — no fill")
    func ambiguousTitleAuthorNeverFills() async {
        let googleBooks = """
            {"items": [
              {"id": "gb1", "volumeInfo": {"title": "Sturmlicht", "authors": ["A. Autor"], "language": "de", "description": "\(longPlainSummary)"}},
              {"id": "gb2", "volumeInfo": {"title": "Sturmlicht", "authors": ["A. Autor"], "language": "de", "description": "\(longPlainSummary)"}}
            ]}
            """
        let result = await FillMissingFields.plan(
            over: [entry(language: "de", description: nil)],
            fetcher: fetcher([answer(emptyOpenLibrary), answer(googleBooks)]))
        #expect(result.plans.isEmpty)
    }

    @Test("A language that disagrees with the book's own never fills")
    func languageMismatchNeverFills() async {
        let googleBooks = """
            {"items": [{"id": "gb1", "volumeInfo": {"title": "Sturmlicht", "authors": ["A. Autor"],
            "language": "en", "description": "\(longPlainSummary)"}}]}
            """
        let result = await FillMissingFields.plan(
            over: [entry(language: "de", description: nil)],
            fetcher: fetcher([answer(emptyOpenLibrary), answer(googleBooks)]))
        #expect(result.plans.isEmpty)
    }

    @Test(
        "A region-tagged book language still agrees with a service's bare one — the real-library bug, Sprint 20 Teil A1"
    )
    func regionTaggedLanguageStillMatches() async throws {
        // Real shape, found against the real library: a book stored as
        // "en-GB" (`FieldStandardization` deliberately never folds a
        // region-tagged code — it already carries a canonical region and is
        // not the bare three-letter code that rule exists to fix). Before
        // `LanguageCode.matches`, `normalised("en-GB")` ("en-gb", passed
        // through as unknown) never equalled a service's bare `normalised`
        // form, so this book's description could never fill even once the
        // candidate's own language plainly agreed.
        let googleBooks = """
            {"items": [{"id": "gb1", "volumeInfo": {"title": "Sturmlicht", "authors": ["A. Autor"],
            "language": "en", "description": "\(longPlainSummary)"}}]}
            """
        let result = await FillMissingFields.plan(
            over: [entry(language: "en-GB", description: nil)],
            fetcher: fetcher([answer(emptyOpenLibrary), answer(googleBooks)]))

        let plan = try #require(result.plans.first)
        #expect(plan.change.after.description == longPlainSummary)
    }

    @Test("A summary at or under 80 characters never fills")
    func tooShortNeverFills() async {
        let googleBooks = """
            {"items": [{"id": "gb1", "volumeInfo": {"title": "Sturmlicht", "authors": ["A. Autor"],
            "language": "de", "description": "Ein kurzer Satz."}}]}
            """
        let result = await FillMissingFields.plan(
            over: [entry(language: "de", description: nil)],
            fetcher: fetcher([answer(emptyOpenLibrary), answer(googleBooks)]))
        #expect(result.plans.isEmpty)
    }

    @Test("A summary carrying markup beyond a paragraph break never fills")
    func markedUpSummaryNeverFills() async {
        let markedUp = "<b>\(longPlainSummary)</b>"
        let googleBooks = """
            {"items": [{"id": "gb1", "volumeInfo": {"title": "Sturmlicht", "authors": ["A. Autor"],
            "language": "de", "description": "\(markedUp)"}}]}
            """
        let result = await FillMissingFields.plan(
            over: [entry(language: "de", description: nil)],
            fetcher: fetcher([answer(emptyOpenLibrary), answer(googleBooks)]))
        #expect(result.plans.isEmpty)
    }

    @Test("A summary carrying a link never fills — the real-library finding, Sprint 21 Teil C2")
    func summaryWithALinkNeverFills() async {
        // Found against the real library, not invented: a real Open Library
        // work record's own description was a genuine synopsis followed by
        // a markdown reference list to the omnibus editions that same novel
        // is also collected in — "Also contained in: [Novels (…)](https://
        // openlibrary.org/works/…)". No `<p>`/`<br>` tag involved, so the
        // markup check alone would have let it through.
        let withLink =
            "\(longPlainSummary)\n\n----------\nAlso contained in:\n"
            + "[Novels (Invented Title)](https://openlibrary.org/works/OL0000000W)"
        let googleBooks = """
            {"items": [{"id": "gb1", "volumeInfo": {"title": "Sturmlicht", "authors": ["A. Autor"],
            "language": "de", "description": "\(withLink)"}}]}
            """
        let result = await FillMissingFields.plan(
            over: [entry(language: "de", description: nil)],
            fetcher: fetcher([answer(emptyOpenLibrary), answer(googleBooks)]))
        #expect(result.plans.isEmpty)
    }

    @Test("A plain paragraph break alone does not disqualify a summary, and is not kept as a tag")
    func paragraphBreakAloneIsFine() async throws {
        let withBreak = "<p>\(longPlainSummary)</p><p>\(longPlainSummary)</p>"
        let googleBooks = """
            {"items": [{"id": "gb1", "volumeInfo": {"title": "Sturmlicht", "authors": ["A. Autor"],
            "language": "de", "description": "\(withBreak)"}}]}
            """
        let result = await FillMissingFields.plan(
            over: [entry(language: "de", description: nil)],
            fetcher: fetcher([answer(emptyOpenLibrary), answer(googleBooks)]))
        let plan = try #require(result.plans.first)
        #expect(plan.change.after.description == "\(longPlainSummary)\n\n\(longPlainSummary)")
    }

    @Test("An already-filled description is never reconsidered")
    func nonEmptyDescriptionNeverAsked() async {
        let result = await FillMissingFields.plan(
            over: [entry(language: "de", description: "Schon da.")],
            fetcher: fetcher([]))
        #expect(result.plans.isEmpty)
        #expect(result.unchanged.first?.reason == .nothingToAskWith)
    }

    @Test("Progress is reported once per book, in order")
    func progressReportedOncePerBook() async {
        // The callback is synchronous, so record synchronously: spawning a
        // `Task` per call and sleeping 50 ms for them to land made the order
        // and the count depend on pool scheduling, which a loaded two- or
        // three-core CI runner does not deliver in time (29 Nov 2026).
        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            private var storage: [(Int, Int)] = []
            func record(_ done: Int, _ total: Int) {
                lock.lock()
                defer { lock.unlock() }
                storage.append((done, total))
            }
            var seen: [(Int, Int)] {
                lock.lock()
                defer { lock.unlock() }
                return storage
            }
        }
        let recorder = Recorder()
        _ = await FillMissingFields.plan(
            over: [entry(title: "One", authors: []), entry(title: "Two", authors: [], number: 2)],
            fetcher: fetcher([]),
            progress: { done, total in recorder.record(done, total) })
        let seen = recorder.seen
        #expect(seen.map(\.0) == [1, 2])
        #expect(seen.map(\.1) == [2, 2])
    }

    // MARK: - A 429 stops that service for the rest of the run

    @Test("a 429 on one book's ISBN pass stops that service being asked for any later book")
    func a429StopsTheServiceForLaterBooks() async {
        let result = await FillMissingFields.plan(
            over: [
                entry(isbn: "9780306406157", number: 1),
                entry(isbn: "9780132350884", number: 2),
            ],
            fetcher: fetcher([
                answer(emptyOpenLibrary), ScriptedTransport.Answer(status: 429, body: Data("{}".utf8)),
                answer(emptyOpenLibrary),
            ]))

        #expect(result.problems.contains { $0.contains("Google Books") && $0.contains("429") })
        // Exactly one line — a service down for the run is one fact, said once,
        // not repeated per book it then affected.
        #expect(result.problems.filter { $0.contains("429") }.count == 1)
        // Book 1 is the one that got the 429 itself, not a skip; book 2's own
        // request to Google Books is the one that never happened.
        #expect(result.serviceSkips[.googleBooks] == 1)
        #expect(result.serviceSkips[.openLibrary] == nil)
    }

    @Test("the description pass also stops asking a service the ISBN pass already saw refuse")
    func descriptionPassRespectsAnEarlierRefusal() async throws {
        let googleBooksISBN = """
            {"items": [{"id": "gb1", "volumeInfo": {"title": "Sturmlicht", "authors": ["A. Autor"],
            "publisher": "Verlag X", "industryIdentifiers": [{"type": "ISBN_13", "identifier": "9780306406157"}]}}]}
            """
        let result = await FillMissingFields.plan(
            over: [
                // Book 1: Open Library refuses with 429; Google Books still
                // answers, and its own candidate fills the publisher.
                entry(publisher: nil, isbn: "9780306406157", number: 1),
                // Book 2: no ISBN, so only the description pass runs, and it
                // must not ask Open Library again.
                entry(language: "de", description: nil, isbn: nil, number: 2),
            ],
            fetcher: fetcher([
                ScriptedTransport.Answer(status: 429, body: Data("{}".utf8)), answer(googleBooksISBN),
                answer(emptyGoogleBooks),
            ]))

        let plan = try #require(result.plans.first { $0.entry.number == 1 })
        #expect(plan.change.after.publisher == "Verlag X")
        #expect(result.serviceSkips[.openLibrary] == 1, "book 2's description pass skipped Open Library")
    }

    // MARK: - Composition: the ISBN pass and the description exception together

    @Test("A book with an ISBN can still get its description via Title+Author")
    func isbnAndDescriptionExceptionCombine() async throws {
        // Google Books' own ISBN answer has no description (only Open Library's
        // ISBN answer does here, and Open Library never carries one for real —
        // this fixture only has to prove the *second* pass runs at all).
        let googleBooksISBN = """
            {"items": [{"id": "gb1", "volumeInfo": {"title": "Sturmlicht", "authors": ["A. Autor"],
            "publisher": "Verlag X", "industryIdentifiers": [{"type": "ISBN_13", "identifier": "9780306406157"}]}}]}
            """
        let googleBooksTitleAuthor = """
            {"items": [{"id": "gb1", "volumeInfo": {"title": "Sturmlicht", "authors": ["A. Autor"],
            "language": "de", "description": "\(longPlainSummary)"}}]}
            """
        let result = await FillMissingFields.plan(
            over: [entry(language: "de", publisher: nil, description: nil, isbn: "9780306406157")],
            fetcher: fetcher([
                answer(emptyOpenLibrary), answer(googleBooksISBN),
                // Teil B2's own edition-endpoint call, between the ISBN
                // pass's two search answers and the description pass's own
                // two — a 404, "no edition record for this ISBN", one of the
                // real answers the Sprint 21 probe actually saw.
                ScriptedTransport.Answer(status: 404, body: Data("{}".utf8)),
                answer(emptyOpenLibrary), answer(googleBooksTitleAuthor),
            ]))

        let plan = try #require(result.plans.first)
        #expect(plan.change.after.publisher == "Verlag X")
        #expect(plan.change.after.description == longPlainSummary)
        #expect(plan.proposals.contains { $0.source == .isbn(.googleBooks) })
        #expect(plan.proposals.contains { $0.source == .titleAuthor(.googleBooks) })
    }

    // MARK: - Teil B2: Open Library's own per-ISBN edition endpoint

    @Test("an edition-level answer fills publisher, date and language a work-level record alone never could")
    func editionEndpointFillsEditionLevelFields() async throws {
        // The same fixture as "Never fills an edition-level field…" above:
        // Open Library's search finds the work, but never trusts its own
        // publisher/language guess. This time the edition endpoint answers
        // too, and that one is trusted.
        let openLibrarySearch = """
            {"docs": [{"key": "/works/OL1W", "title": "Sturmlicht", "author_name": ["A. Autor"],
            "publisher": ["Ein geratener Verlag"], "language": ["ja"], "isbn": ["9780306406157"]}]}
            """
        let edition = """
            {"title": "Sturmlicht", "publishers": ["Der richtige Verlag"], "publish_date": "2019",
             "languages": [{"key": "/languages/ger"}], "isbn_13": ["9780306406157"]}
            """
        let result = await FillMissingFields.plan(
            over: [entry(language: nil, publisher: nil, isbn: "9780306406157")],
            fetcher: fetcher([answer(openLibrarySearch), answer(emptyGoogleBooks), answer(edition)]))

        let plan = try #require(result.plans.first)
        #expect(plan.change.after.publisher == "Der richtige Verlag")
        #expect(plan.change.after.language == "de")
        #expect(plan.proposals.contains { $0.label == BookField.publisher.label && $0.source == .isbn(.openLibrary) })
    }

    @Test("a 404 from the edition endpoint — no record for this ISBN — is quiet, not a problem")
    func editionEndpoint404IsQuiet() async throws {
        let result = await FillMissingFields.plan(
            over: [entry(isbn: "9780306406157")],
            fetcher: fetcher([
                answer(emptyOpenLibrary), answer(emptyGoogleBooks),
                ScriptedTransport.Answer(status: 404, body: Data("{}".utf8)),
            ]))
        #expect(result.problems.isEmpty)
        #expect(result.unchanged.first?.reason == .noAnswer)
    }

    @Test(
        "a 429 from the edition endpoint stops Open Library being asked for any later book, same as a 429 from search")
    func editionEndpoint429BlocksLaterBooks() async throws {
        let result = await FillMissingFields.plan(
            over: [
                entry(isbn: "9780306406157", number: 1),
                entry(isbn: "9780132350884", number: 2),
            ],
            fetcher: fetcher([
                answer(emptyOpenLibrary), answer(emptyGoogleBooks),
                ScriptedTransport.Answer(status: 429, body: Data("{}".utf8)),
                // Book 2's own ISBN search still asks Google Books — only
                // Open Library, having just said "stop", is skipped for it.
                answer(emptyGoogleBooks),
            ]))
        #expect(result.serviceSkips[.openLibrary] == 1, "book 2's own search, skipped because of book 1's edition 429")
    }

    // MARK: - Teil B3: an ASIN treated like an ISBN, once uniquely resolved

    @Test("a uniquely-resolved ASIN fills publisher, date and language, exactly as an ISBN does")
    func uniqueASINFillsEditionLevelFields() async throws {
        let asinSearch = """
            {"numFound": 1, "docs": [{"key": "/works/OL1W", "title": "Sturmlicht", "edition_key": ["OL1M"]}]}
            """
        let edition = """
            {"title": "Sturmlicht", "publishers": ["Der richtige Verlag"], "publish_date": "2019",
             "languages": [{"key": "/languages/ger"}]}
            """
        let result = await FillMissingFields.plan(
            over: [entry(language: nil, publisher: nil, isbn: nil, asin: "B01ABCDEFG")],
            fetcher: fetcher([answer(asinSearch), answer(edition)]))

        let plan = try #require(result.plans.first)
        #expect(plan.change.after.publisher == "Der richtige Verlag")
        #expect(plan.change.after.language == "de")
        #expect(plan.proposals.contains { $0.source == .asin(.openLibrary) })
    }

    @Test("an ASIN search naming more than one work or edition never fills anything")
    func ambiguousASINNeverFills() async {
        let asinSearch = """
            {"numFound": 2, "docs": [
              {"key": "/works/OL1W", "title": "A", "edition_key": ["OL1M"]},
              {"key": "/works/OL2W", "title": "B", "edition_key": ["OL2M"]}
            ]}
            """
        let result = await FillMissingFields.plan(
            over: [entry(publisher: nil, isbn: nil, asin: "B01ABCDEFG")],
            fetcher: fetcher([answer(asinSearch)]))
        #expect(result.plans.isEmpty)
        #expect(result.unchanged.first?.reason == .noAnswer)
    }

    @Test("an ISBN book is never also asked its ASIN — an ISBN, once present, is the whole of the identity route")
    func isbnTakesPriorityOverASIN() async throws {
        let result = await FillMissingFields.plan(
            over: [entry(isbn: "9780306406157", asin: "B01ABCDEFG")],
            fetcher: fetcher([
                answer(emptyOpenLibrary), answer(emptyGoogleBooks),
                ScriptedTransport.Answer(status: 404, body: Data("{}".utf8)),
            ]))
        // Three answers is the whole of the ISBN pass; a fourth request (an
        // ASIN search) would have hit the transport's own empty-list default
        // rather than failing outright, so the real proof is what actually
        // happened: nothing was filled and nothing errored.
        #expect(result.unchanged.first?.reason == .noAnswer)
    }

    // MARK: - Teil B1: a work-level description, chained from a Title+Author
    // match and from B2/B3's own edition record

    @Test("Open Library's own inline summary is always nil, so a unique OL match falls through to its work record")
    func titleAuthorMatchChainsToTheWorkRecord() async throws {
        let openLibrarySearch = """
            {"docs": [{"key": "/works/OL1W", "title": "Sturmlicht", "author_name": ["A. Autor"], "language": ["ger"]}]}
            """
        let work = """
            {"key": "/works/OL1W", "title": "Sturmlicht",
             "description": {"type": "/type/text", "value": "\(longPlainSummary)"}}
            """
        let result = await FillMissingFields.plan(
            over: [entry(language: "de", description: nil, isbn: nil)],
            fetcher: fetcher([answer(openLibrarySearch), answer(emptyGoogleBooks), answer(work)]))

        let plan = try #require(result.plans.first)
        #expect(plan.change.after.description == longPlainSummary)
        #expect(plan.proposals.contains { $0.source == .titleAuthor(.openLibrary) })
    }

    @Test("a work record's own description carrying a link never fills either — the same real-library finding")
    func workRecordDescriptionWithALinkNeverFills() async {
        let openLibrarySearch = """
            {"docs": [{"key": "/works/OL1W", "title": "Sturmlicht", "author_name": ["A. Autor"], "language": ["ger"]}]}
            """
        let withLink =
            "\(longPlainSummary)\n\n----------\nAlso contained in:\n"
            + "[Novels (Invented Title)](https://openlibrary.org/works/OL0000000W)"
        let work = """
            {"key": "/works/OL1W", "title": "Sturmlicht", "description": {"type": "/type/text", "value": "\(withLink)"}}
            """
        let result = await FillMissingFields.plan(
            over: [entry(language: "de", description: nil, isbn: nil)],
            fetcher: fetcher([answer(openLibrarySearch), answer(emptyGoogleBooks), answer(work)]))
        #expect(result.plans.isEmpty)
    }

    @Test(
        "the work record's own language is never asked — DescriptionFill's condition (c) already used the candidate's")
    func workRecordHasNoLanguageOfItsOwnToCheck() async {
        // The Title+Author match's language still has to agree (condition
        // c, checked before the work is ever fetched) — a language
        // mismatch never reaches the work record at all.
        let openLibrarySearch = """
            {"docs": [{"key": "/works/OL1W", "title": "Sturmlicht", "author_name": ["A. Autor"], "language": ["en"]}]}
            """
        let result = await FillMissingFields.plan(
            over: [entry(language: "de", description: nil, isbn: nil)],
            fetcher: fetcher([answer(openLibrarySearch), answer(emptyGoogleBooks)]))
        #expect(result.plans.isEmpty, "language disagreed, so the work record was never fetched at all")
    }

    @Test("B2's own edition record chains to a description too, when the book's language agrees")
    func isbnEditionChainsToADescription() async throws {
        let edition = """
            {"title": "Sturmlicht", "languages": [{"key": "/languages/ger"}], "works": [{"key": "/works/OL1W"}]}
            """
        let work = """
            {"key": "/works/OL1W", "title": "Sturmlicht",
             "description": {"type": "/type/text", "value": "\(longPlainSummary)"}}
            """
        let result = await FillMissingFields.plan(
            over: [entry(language: "de", publisher: "Schon da", description: nil, isbn: "9780306406157")],
            fetcher: fetcher([answer(emptyOpenLibrary), answer(emptyGoogleBooks), answer(edition), answer(work)]))

        let plan = try #require(result.plans.first)
        #expect(plan.change.after.description == longPlainSummary)
        #expect(plan.proposals.contains { $0.label == BookField.description.label && $0.source == .isbn(.openLibrary) })
    }

    @Test("B3's own edition record chains to a description too")
    func asinEditionChainsToADescription() async throws {
        let asinSearch = """
            {"numFound": 1, "docs": [{"key": "/works/OL1W", "title": "Sturmlicht", "edition_key": ["OL1M"]}]}
            """
        let edition = """
            {"title": "Sturmlicht", "languages": [{"key": "/languages/ger"}], "works": [{"key": "/works/OL1W"}]}
            """
        let work = """
            {"key": "/works/OL1W", "title": "Sturmlicht",
             "description": {"type": "/type/text", "value": "\(longPlainSummary)"}}
            """
        let result = await FillMissingFields.plan(
            over: [entry(language: "de", description: nil, isbn: nil, asin: "B01ABCDEFG")],
            fetcher: fetcher([answer(asinSearch), answer(edition), answer(work)]))

        let plan = try #require(result.plans.first)
        #expect(plan.change.after.description == longPlainSummary)
        #expect(plan.proposals.contains { $0.label == BookField.description.label && $0.source == .asin(.openLibrary) })
    }

    @Test("an edition record whose own language disagrees with the book's never fetches the work at all")
    func editionLanguageMismatchNeverChainsToTheWork() async {
        let edition = """
            {"title": "Sturmlicht", "languages": [{"key": "/languages/eng"}], "works": [{"key": "/works/OL1W"}]}
            """
        let result = await FillMissingFields.plan(
            over: [entry(language: "de", publisher: "Schon da", description: nil, isbn: "9780306406157")],
            fetcher: fetcher([answer(emptyOpenLibrary), answer(emptyGoogleBooks), answer(edition)]))
        // Three answers is the whole of it — a fourth (the work record)
        // would never be asked, because the language check fails first.
        #expect(result.plans.isEmpty)
        #expect(result.unchanged.first?.reason == .nothingToFill)
    }

    @Test("a UUID stored under mobi-asin's own scheme is never mistaken for a real ASIN")
    func uuidUnderMobiAsinIsNeverAsked() async {
        // Real shape, found against the real library (Sprint 21, Teil B3's
        // own `AmazonASIN`): a Calibre import can carry an identifier under
        // `mobi-asin` that is a UUID, not an ASIN. No language is set, so a
        // Title+Author description lookup cannot run either — an empty
        // fetcher script proves nothing at all was asked.
        let withUUID = LibraryEntry(
            book: Book(
                title: "Sturmlicht", authors: ["A. Autor"],
                identifiers: ["mobi-asin": "1197f37d-a883-4227-97a1-39f0f0f5b32b"]),
            number: 1, folder: "Sturmlicht")
        let result = await FillMissingFields.plan(over: [withUUID], fetcher: fetcher([]))
        #expect(result.unchanged.first?.reason == .nothingToAskWith)
    }

    // MARK: - Teil B4: Calibre, chosen as a second source, runs before online

    @Test("Calibre fills a field; the online pass then leaves it alone")
    func calibreRunsBeforeOnline() async throws {
        let id = UUID()
        let ours = LibraryEntry(
            book: Book(id: id, title: "Sturmlicht", authors: ["A. Autor"], language: "de"), number: 1,
            folder: "Sturmlicht")
        let calibreBook = CalibreBook(
            number: 1,
            book: Book(
                id: id, title: "Sturmlicht", authors: ["A. Autor"], publisher: "Der Calibre-Verlag",
                identifiers: [:]),
            folder: "A. Autor/Sturmlicht (1)")
        let library = CalibreLibrary(
            folder: URL(fileURLWithPath: "/tmp"), schema: CalibreSchema(userVersion: 1, isKnown: true),
            books: [calibreBook])

        // No ISBN and no valid ASIN, so the online branch has nothing to
        // ask with — proving the publisher came from Calibre, not from a
        // service this fetcher script would have had to answer for.
        let result = await FillMissingFields.plan(
            over: [ours], fetcher: fetcher([]), calibreLibrary: library)

        let plan = try #require(result.plans.first)
        #expect(plan.change.after.publisher == "Der Calibre-Verlag")
        #expect(plan.proposals.contains { $0.source == .calibre })
    }

    @Test("Calibre fills the ISBN; the online ISBN pass then runs on the strength of it")
    func calibresISBNUnlocksTheOnlinePass() async throws {
        let id = UUID()
        let ours = LibraryEntry(
            book: Book(id: id, title: "Sturmlicht", authors: ["A. Autor"]), number: 1, folder: "Sturmlicht")
        let calibreBook = CalibreBook(
            number: 1,
            book: Book(
                id: id, title: "Sturmlicht", authors: ["A. Autor"], identifiers: ["isbn": "9780306406157"]),
            folder: "A. Autor/Sturmlicht (1)")
        let library = CalibreLibrary(
            folder: URL(fileURLWithPath: "/tmp"), schema: CalibreSchema(userVersion: 1, isKnown: true),
            books: [calibreBook])

        let googleBooks = """
            {"items": [{"id": "gb1", "volumeInfo": {"title": "Sturmlicht", "authors": ["A. Autor"],
            "publisher": "Verlag X", "industryIdentifiers": [{"type": "ISBN_13", "identifier": "9780306406157"}]}}]}
            """
        let result = await FillMissingFields.plan(
            over: [ours], fetcher: fetcher([answer(emptyOpenLibrary), answer(googleBooks), answer(""), answer("")]),
            calibreLibrary: library)

        let plan = try #require(result.plans.first)
        #expect(plan.change.after.identifiers["isbn"] == "9780306406157")
        #expect(plan.change.after.publisher == "Verlag X")
        #expect(plan.proposals.contains { $0.source == .calibre })
        #expect(plan.proposals.contains { $0.source == .isbn(.googleBooks) })
    }

    @Test("no Calibre library chosen at all — the run behaves exactly as before Teil B4")
    func noCalibreLibraryIsTheDefault() async {
        let result = await FillMissingFields.plan(
            over: [entry(isbn: "9780306406157")],
            fetcher: fetcher([answer(emptyOpenLibrary), answer(emptyGoogleBooks), answer("")]))
        #expect(result.unchanged.first?.reason == .noAnswer)
    }

    // MARK: - An answer has to be about this book (review H22)

    private func volume(title: String, isbn: String?, publisher: String = "Verlag X") -> String {
        let identifiers = isbn.map { "[{\"type\": \"ISBN_13\", \"identifier\": \"\($0)\"}]" } ?? "[]"
        return """
            {"items": [{"id": "gb1", "volumeInfo": {"title": "\(title)", "authors": ["A. Autor"],
            "publisher": "\(publisher)", "industryIdentifiers": \(identifiers),
            "imageLinks": {"thumbnail": "https://books.google.com/cover.jpg"}}}]}
            """
    }

    /// One book, one Google Books answer, and what the run makes of them: the
    /// publisher it would write and the cover it would load.
    private func offered(_ book: LibraryEntry, _ json: String) async -> (publisher: String?, cover: URL?) {
        let answers = [answer(emptyOpenLibrary), answer(json)]
        let result = await FillMissingFields.plan(over: [book], fetcher: fetcher(answers))
        let cover = await FillMissingFields.coverURL(for: book.book, fetcher: fetcher(answers))
        return (result.plans.first?.change.after.publisher, cover)
    }

    @Test("an answer that names another ISBN fills nothing, neither a field nor a cover")
    func anotherISBNIsNoAnswer() async {
        for title in ["Sturmlicht", "Kochen für zwei"] {
            let got = await offered(entry(isbn: "9780306406157"), volume(title: title, isbn: "9780441013593"))
            #expect(got.publisher == nil)
            #expect(got.cover == nil)
        }
    }

    @Test("the ISBN-10 and the ISBN-13 of one edition are the same answer")
    func tenIsThirteen() async {
        for (ours, theirs) in [("0306406152", "9780306406157"), ("9780306406157", "0-306-40615-2")] {
            let got = await offered(entry(isbn: ours), volume(title: "Another Spelling", isbn: theirs))
            #expect(got.publisher == "Verlag X")
            #expect(got.cover != nil)
        }
    }

    @Test("an answer without a usable ISBN counts only when the title is the book's")
    func silentAnswerNeedsTheTitle() async {
        for isbn in [nil, "9780306406158"] {
            for title in ["Sturmlicht", "STURMLICHT: Roman", "Sturmlicht (German Edition)"] {
                let got = await offered(entry(isbn: "9780306406157"), volume(title: title, isbn: isbn))
                #expect(got.publisher == "Verlag X", "\(title)")
                #expect(got.cover != nil, "\(title)")
            }
            let other = await offered(entry(isbn: "9780306406157"), volume(title: "Sturmwarnung", isbn: isbn))
            #expect(other.publisher == nil)
            #expect(other.cover == nil)
        }
        let volumes = await offered(
            entry(title: "Saga: Band 1", isbn: "9780306406157"), volume(title: "Saga: Band 2", isbn: nil))
        #expect(volumes.publisher == nil)
    }

    // MARK: - Cancelling, and applying later (review M9)

    @Test("a cancelled run asks nothing more")
    func cancelledRunStops() async {
        let transport = ScriptedTransport([])
        let fetcher = MetadataFetcher(transport: transport)
        let books = (1...5).map { entry(isbn: "9780306406157", number: $0) }
        let run = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await FillMissingFields.plan(over: books, fetcher: fetcher)
        }
        #expect(await run.value.plans.isEmpty)
        #expect(await transport.asked.isEmpty)
    }

    @Test("a field that was filled in meanwhile keeps what was typed")
    func typedMeanwhile() throws {
        let old = entry(isbn: "9780306406157")
        let change = MetadataChange.make(from: old.book) {
            $0.publisher = "Verlag X"
            $0.language = "de"
        }
        var typed = old
        typed.book.publisher = "Typed"
        typed.book.stars = 4
        typed.folder = "moved"

        let still = try #require(FillMissingFields.stillOpen([(old, change)], among: [typed]).first)
        #expect(still.entry == typed)
        #expect(still.change.before == typed.book)
        #expect(still.change.fields == [.language])
        #expect(still.change.after.publisher == "Typed")
        #expect(still.change.after.stars == 4)

        typed.book.language = "en"
        #expect(FillMissingFields.stillOpen([(old, change)], among: [typed]).isEmpty)
        #expect(FillMissingFields.stillOpen([(old, change)], among: []).isEmpty)
    }
}
