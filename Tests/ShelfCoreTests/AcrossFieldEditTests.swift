import Foundation
import Testing

@testable import ShelfCore

/// Publisher, language and date typed once and written to every selected book.
///
/// Title, authors, series and description are not in this list on purpose: a
/// title typed once into twelve books is a mistake with twelve copies. These
/// three are *facts a batch of books really does share* — one publisher, one
/// language, one release day — and they follow the same rules the single-book
/// field follows, because `applyAcross` is `apply` asked once per book.
@Suite("Editing a field across a selection")
struct AcrossFieldEditTests {

    private func books() -> [Book] {
        [
            Book(title: "One", publisher: "Alpha", published: OPFDate.parse("2019-04-23"), language: "en"),
            Book(title: "Two", publisher: "Beta", published: OPFDate.parse("2019-04-23"), language: "de"),
            Book(title: "Three", publisher: "Alpha", language: "en"),
        ]
    }

    @Test("only publisher, date and language may be edited across a selection")
    func theThreeFields() {
        let allowed = BookField.allCases.filter(\.isEditableAcrossSelection)
        #expect(Set(allowed) == [.publisher, .published, .language])
    }

    @Test("a field outside the three refuses, and writes nothing")
    func otherFieldsRefuse() {
        for field in [BookField.title, .authors, .seriesName, .seriesIndex, .description] {
            #expect(field.applyAcross("Anything", to: books()) == .unchanged, "\(field.label)")
        }
    }

    @Test("a value typed over different values reaches every book that differs")
    func writesForAll() {
        guard case .changed(let edited) = BookField.publisher.applyAcross("Gamma", to: books()) else {
            Issue.record("expected a change")
            return
        }
        #expect(edited.count == 3)
        #expect(edited.allSatisfy { $0.publisher == "Gamma" })
        // Everything else is left as it was.
        #expect(edited.map(\.title) == ["One", "Two", "Three"])
        #expect(edited.map(\.language) == ["en", "de", "en"])
    }

    @Test("a book that already has the value is not rewritten")
    func skipsBooksAlreadyThere() {
        guard case .changed(let edited) = BookField.publisher.applyAcross("Alpha", to: books()) else {
            Issue.record("expected a change")
            return
        }
        #expect(edited.map(\.title) == ["Two"])
    }

    @Test("a shared value shown and left alone changes nothing")
    func sharedAndUntouched() {
        let same = [books()[0], books()[2]]
        #expect(BookField.publisher.applyAcross("Alpha", to: same) == .unchanged)
    }

    @Test("an untouched field over different values changes nothing")
    func mixedAndUntouched() {
        // The field is empty because the books differ; leaving it empty must
        // not read as "clear it".
        for field in [BookField.publisher, .language, .published] {
            #expect(field.applyAcross("", to: books()) == .unchanged, "\(field.label)")
            #expect(field.applyAcross("  \n", to: books()) == .unchanged, "\(field.label)")
        }
    }

    @Test("clearing a shared value clears it for every book")
    func clearingShared() {
        let same = [books()[0], books()[2]]
        guard case .changed(let edited) = BookField.publisher.applyAcross("", to: same) else {
            Issue.record("expected a change")
            return
        }
        #expect(edited.count == 2)
        #expect(edited.allSatisfy { $0.publisher == nil })
    }

    @Test("a date goes through the single book's parser, and a bad one reaches no book")
    func dateRules() {
        guard case .changed(let edited) = BookField.published.applyAcross("2020-02", to: books()) else {
            Issue.record("expected a change")
            return
        }
        #expect(edited.allSatisfy { $0.published == OPFDate.parse("2020-02") })

        #expect(BookField.published.applyAcross("last spring", to: books()) == .rejected(.notADate("last spring")))
    }

    @Test("language is trimmed as it is for one book")
    func languageRules() {
        guard case .changed(let edited) = BookField.language.applyAcross("  fr ", to: books()) else {
            Issue.record("expected a change")
            return
        }
        #expect(edited.allSatisfy { $0.language == "fr" })
    }

    @Test("a selection of one behaves like the single field")
    func selectionOfOne() {
        let one = books()[0]
        let single = BookField.publisher.apply("Gamma", to: one)
        guard case .changed(let expected) = single,
            case .changed(let edited) = BookField.publisher.applyAcross("Gamma", to: [one])
        else {
            Issue.record("expected changes")
            return
        }
        #expect(edited == [expected])
        var cleared = one
        cleared.publisher = nil
        #expect(BookField.publisher.applyAcross("", to: [one]) == .changed([cleared]))
    }

    @Test("an empty selection changes nothing")
    func emptySelection() {
        #expect(BookField.publisher.applyAcross("Gamma", to: []) == .unchanged)
    }

    // MARK: Written to the folder, never to a book file

    @Test("written across two books: one OPF each, the book files byte for byte")
    func writesOnlyTheOPF() async throws {
        let temporary = try TemporaryFolder()
        let index = try LibraryIndex(inMemory: #function)
        let editor = MetadataEditor(root: temporary.url)
        var entries: [LibraryEntry] = []
        var digests: [URL: String] = [:]

        for (number, book) in books().prefix(2).enumerated() {
            let relative = "Author \(number)/Title \(number)"
            let folder = temporary.url.appendingPathComponent(relative, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try OPFDocument.write(book, to: folder, unmappedMetas: [:])
            let file = folder.appendingPathComponent("book.epub")
            try Data("not an EPUB, bytes nobody may touch \(number)".utf8).write(to: file)
            digests[file] = try FileDigest.sha256(of: file, makeHasher: PortableSHA256Hasher.factory)
            let entry = LibraryEntry(book: book, number: number + 1, folder: relative)
            try await index.save(entry)
            entries.append(entry)
        }

        guard case .changed(let edited) = BookField.publisher.applyAcross("Gamma", to: entries.map(\.book))
        else {
            Issue.record("expected a change")
            return
        }
        for (entry, book) in zip(entries, edited) {
            let change = MetadataChange.make(from: entry.book) { $0 = book }
            let updated = try await editor.apply(change, to: entry, in: index)
            #expect(updated.book.publisher == "Gamma")
            let opf = temporary.url.appendingPathComponent(entry.folder)
                .appendingPathComponent(OPFDocument.fileName)
            let written = try OPFDocument.read(Data(contentsOf: opf), fallbackTitle: "x")
            #expect(written.book.publisher == "Gamma")
        }
        for (file, digest) in digests {
            #expect(try FileDigest.sha256(of: file, makeHasher: PortableSHA256Hasher.factory) == digest)
        }
    }
}
