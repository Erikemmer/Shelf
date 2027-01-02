import Foundation

/// Where a book's cover comes from, for an import that has not run yet.
///
/// Not the picture itself. A plan is held until its sheet is closed, and five
/// thousand covers in memory are a gigabyte and more. The runner reads each one
/// when it writes the book (`ImportRunner`).
public enum CoverSource: Equatable, Sendable {
    /// Out of the book file.
    case bookFile
    /// A picture lying beside the book, or in its Calibre folder.
    case file(URL)

    /// The picture, or `nil` when it cannot be read.
    ///
    /// `readBook` is the caller's reader for the format: PDF and CBR need
    /// Apple's frameworks, which this package must not import.
    func data(
        bookFile: URL, format: BookFileFormat, readBook: ImportReading.FileReading
    ) -> Data? {
        switch self {
        case .bookFile: return readBook(bookFile, format).cover
        case .file(let url): return try? Data(contentsOf: url)
        }
    }

    /// Whether the file starts like a picture Shelf knows. Only its first bytes
    /// are read.
    static func isPicture(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let start = (try? handle.read(upToCount: 16)) ?? Data()
        return CoverFile.fileExtension(for: start) != nil
    }
}
