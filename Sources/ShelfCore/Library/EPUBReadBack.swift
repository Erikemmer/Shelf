import Foundation

/// The check between "written" and "trusted": what a finished EPUB has to hold
/// before the original is displaced for it (ADR 0021, addendum of 28 December
/// 2026).
extension EPUBFileReplacement {
    /// What the plan said the file would hold afterwards.
    public struct Expectation: Equatable, Sendable {
        /// The fields it set. One that is `nil` was to be left alone.
        public var fields: EPUBOPFPatch.Fields
        /// The ones that had no place in the file (`EPUBOPFPatch.Result`), so
        /// they are not expected to have changed.
        public var unwritten: [String]
        /// The new cover's bytes, or `nil` when the cover was to stay.
        public var cover: Data?

        public init(fields: EPUBOPFPatch.Fields, unwritten: [String], cover: Data?) {
            self.fields = fields
            self.unwritten = unwritten
            self.cover = cover
        }
    }

    /// Compares `written` with the archive it was made from. Never the window's
    /// reader, never a second implementation: the same `EPUBMetadata` an import
    /// trusts – but **without its fallback title**, which would answer for a
    /// file that no longer says anything.
    ///
    /// Without an expectation only the shape is asked for: a title, an author
    /// and a cover wherever the original had one.
    static func verify(_ written: ZipReader, against original: ZipReader, expecting: Expectation?) throws {
        let opfPath = try readableOPF(in: written)
        let before = EPUBMetadata.read(original, fallbackTitle: "")
        let after = EPUBMetadata.read(written, fallbackTitle: "")

        guard before.book.title.isEmpty || !after.book.title.isEmpty else {
            throw Refusal.readBackFailed("no title read back")
        }
        guard before.book.authors.isEmpty || !after.book.authors.isEmpty else {
            throw Refusal.readBackFailed("the author did not come back")
        }
        guard before.cover == nil || after.cover != nil else {
            throw Refusal.readBackFailed("the cover did not come back")
        }

        guard let expecting else { return }
        try verifyFields(before: before.book, after: after.book, expecting: expecting)
        guard after.cover == expecting.cover ?? before.cover else {
            throw Refusal.readBackFailed("the cover is not the planned one")
        }
        var mayDiffer: Set<String> = [opfPath]
        if expecting.cover != nil, let coverPath = declaredCover(in: written, opfPath: opfPath) {
            mayDiffer.insert(coverPath)
        }
        try verifyOtherParts(written, against: original, exceptFor: mayDiffer)
    }

    // MARK: The fields

    private static func verifyFields(before: Book, after: Book, expecting: Expectation) throws {
        let fields = expecting.fields
        func check(_ name: String, _ planned: String?, _ before: String?, _ after: String?) throws {
            let wanted = expecting.unwritten.contains(name) ? before : planned ?? before
            guard comparable(after) == comparable(wanted) else {
                throw Refusal.readBackFailed("\(name) is not what was planned")
            }
        }
        try check("title", fields.title, before.title, after.title)
        try check("language", fields.language, before.language, after.language)
        try check("publisher", fields.publisher, before.publisher, after.publisher)
        try check("description", fields.description, before.description, after.description)
        try check("date", day(fields.published), day(before.published), day(after.published))
        guard after.authors.map(comparable) == (fields.authors ?? before.authors).map(comparable) else {
            throw Refusal.readBackFailed("the authors are not what was planned")
        }
        guard after.tags == before.tags, after.series == before.series,
            fields.identifiers != nil || after.identifiers == before.identifiers
        else {
            throw Refusal.readBackFailed("a field that was not to be written has changed")
        }
    }

    /// Two texts that mean the same to a reader: runs of white space count once,
    /// and what XML cannot carry was left out on writing.
    private static func comparable(_ text: String?) -> String {
        let carried = (text ?? "").unicodeScalars.filter(OPFDocument.isAllowed)
        return String(String.UnicodeScalarView(carried))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The day only: a file may say "1813" where Shelf writes a full date.
    private static func day(_ date: Date?) -> String? {
        date.map { String(OPFDate.render($0).prefix(10)) }
    }

    // MARK: Everything else

    private static func readableOPF(in archive: ZipReader) throws -> String {
        var warnings: [String] = []
        guard let path = EPUBMetadata.opfPath(in: archive, warnings: &warnings),
            let data = try? archive.data(at: path, limit: ZipReader.textLimit), (try? XMLTree.parse(data)) != nil
        else { throw Refusal.readBackFailed("the package file cannot be read") }
        return path
    }

    private static func declaredCover(in archive: ZipReader, opfPath: String) -> String? {
        guard let data = try? archive.data(at: opfPath, limit: ZipReader.textLimit), let root = try? XMLTree.parse(data)
        else { return nil }
        return OPFDocument.declaredCoverPath(root).map { EPUBMetadata.resolve($0, relativeTo: opfPath) }
    }

    /// Every other part is there, byte for byte, and nothing has joined it.
    private static func verifyOtherParts(
        _ written: ZipReader, against original: ZipReader, exceptFor mayDiffer: Set<String>
    ) throws {
        let before = original.entries.filter { !mayDiffer.contains($0.path) }
        let after = written.entries.filter { !mayDiffer.contains($0.path) }
        guard before.map(\.path) == after.map(\.path), before.map(\.nameBytes) == after.map(\.nameBytes)
        else {
            throw Refusal.readBackFailed("the parts of the book are not the same ones")
        }
        for (old, new) in zip(before, after) {
            guard old.crc32 == new.crc32, old.uncompressedSize == new.uncompressedSize,
                try original.compressedData(for: old) == written.compressedData(for: new)
            else { throw Refusal.readBackFailed("\(old.path) has changed") }
        }
    }
}
