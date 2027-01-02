import Foundation

/// Asks one question of a file: is it protected, and by what.
///
/// It exists because of a defect the Sprint 4 proof run found. The importer
/// detected DRM perfectly well and stored it, and then
/// `Library ▸ Rebuild Index from Folders` set it back to nothing: nine
/// protected files in the measuring library, nine badges, and after a rebuild
/// zero. Nothing failed and nothing was logged. The index is a cache and may be
/// thrown away at any time (ADR 0001) — so anything the index knows has to be
/// re-derivable from the folder, and the DRM flag was not.
///
/// The answer therefore comes from the **file**, every time, rather than from
/// something remembered about it. That has a second, better consequence: a file
/// whose protection is gone stops being badged, because the badge is a fact
/// about the bytes and not a note somebody once made.
///
/// It is deliberately cheap. Reading the whole book to find one flag would make
/// a rebuild of 8 000 files minutes longer, so each format is asked in the
/// narrowest way it can be asked: an EPUB for one entry in its central
/// directory, a MOBI for record 0, a PDF for the tail of the file.
public enum DRMProbe {

    /// What protects this file, or nil.
    ///
    /// Never throws. A file that cannot be read is not "protected", it is
    /// unreadable, and saying otherwise would badge every damaged download.
    public static func drm(of url: URL, format: BookFileFormat) -> DRMKind? {
        switch format {
        case .epub, .kepub:
            guard let archive = try? ZipReader(url: url) else { return nil }
            // Its presence is the whole signal. What is inside it names the
            // scheme and the key holder, and Shelf has no use for either.
            return archive.entry(at: EPUBMetadata.encryptionPath) != nil ? .adobeADEPT : nil

        case .mobi, .azw3:
            guard let data = try? Data(contentsOf: url),
                let database = try? PalmDatabase(bytes: Array(data)),
                let record0 = database.record(0),
                let header = try? MobiHeader(record0: record0)
            else { return nil }
            // EXTH 209 is the announcement; the PalmDOC encryption byte is the
            // fact. Either one is enough.
            return header.exth[MobiMetadata.EXTH.tamperProofKeys] != nil || header.encryptionType != 0
                ? .kindle : nil

        case .pdf:
            return pdfIsEncrypted(url) ? .unknown : nil

        case .cbz, .cbr:
            // A comic archive is opened; it carries no protection scheme
            // Shelf recognises. Examined, not skipped – `nil` here is a
            // real answer.
            return nil

        case .kfx:
            // The container's own announcement, and nothing else – no KFX
            // content is decoded (ADR 0011, addendum, 24 September 2026).
            // `nil` here still means either "examined and clean" or "not
            // examined"; `examined(of:format:)` is the file-level answer to
            // which one, the same split `drmIsExaminable` already draws for
            // every other format.
            if case .found = kfxClassification(of: url) { return .kfx }
            return nil
        }
    }

    /// Whether **this file** was actually asked, for the one format where
    /// that is no longer a constant of the format alone. Every other format
    /// answers `format.drmIsExaminable`, unconditionally; KFX answers by
    /// reading its own container marker, because some KFX files can now be
    /// classified and some still cannot (ADR 0011, addendum).
    public static func examined(of url: URL, format: BookFileFormat) -> Bool {
        guard format == .kfx else { return format.drmIsExaminable }
        switch kfxClassification(of: url) {
        case .found, .clean: return true
        case .notChecked: return false
        }
    }

    /// What a KFX container's own bytes say, and nothing more.
    ///
    /// Three markers, all documented in the task that asked for this and none
    /// of them found by decoding KFX content:
    /// - a `DRMION` container → protected
    /// - a KFX-ZIP holding an entry named `*.voucher` → protected
    /// - a `CONT` container (KFX's plain, non-ZIP form) → clean, because a raw
    ///   container has no ZIP entries to hold a voucher in the first place
    ///
    /// Anything else – unrecognised bytes, a KFX-ZIP with no voucher, a file
    /// that cannot be opened – is `.notChecked`. That last case matters as
    /// much as the first two: a KFX-ZIP without a voucher is not *proof* of
    /// "clean" the way a `CONT` container is, only an absence of the one
    /// signal this project knows how to read, so it stays unguessed.
    private enum KFXProtection {
        case found
        case clean
        case notChecked
    }

    /// Bytes enough for the longest marker (`DRMION`) plus the ZIP local-file
    /// signature, read once.
    private static let kfxHeaderBytes = 8

    private static func kfxClassification(of url: URL) -> KFXProtection {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return .notChecked }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: kfxHeaderBytes), !header.isEmpty else {
            return .notChecked
        }

        if header.starts(with: Data("DRMION".utf8)) { return .found }
        if header.starts(with: Data("CONT".utf8)) { return .clean }

        // ZIP local-file-header signature (`PK\x03\x04`) or the empty-archive
        // end-of-central-directory one (`PK\x05\x06`) – a KFX-ZIP either has
        // at least one entry or is a package with none, and both start the
        // file with one of these four bytes.
        let zipSignatures: [[UInt8]] = [[0x50, 0x4B, 0x03, 0x04], [0x50, 0x4B, 0x05, 0x06]]
        guard zipSignatures.contains(where: { header.starts(with: $0) }),
            let archive = try? ZipReader(url: url)
        else { return .notChecked }

        return archive.entries.contains { $0.path.lowercased().hasSuffix(".voucher") } ? .found : .notChecked
    }

    /// How much of a PDF is read at a time looking for `/Encrypt`: its end, and
    /// what the end points to. Reading the whole of a 400 MB scan to answer one
    /// question is what this number exists to avoid.
    static let pdfTailBytes = 8 * 1024
    /// The same for the section `startxref` names. More, because the trailer
    /// there comes after a table of 20 bytes for every object it lists.
    private static let pdfSectionBytes = 64 * 1024

    /// Whether a PDF declares an `/Encrypt` dictionary.
    ///
    /// **A heuristic, and named as one.** An encrypted PDF names `/Encrypt` in
    /// its trailer. That is at the end of the file, or — in one prepared for the
    /// web, and in one with a cross-reference stream — at the offset the last
    /// `startxref` gives. The app layer asks PDFKit instead at import time and
    /// PDFKit's answer is the one stored. This is the rebuild's answer, and the
    /// rebuild runs where PDFKit may not exist.
    ///
    /// Erring towards "not protected" is deliberate: a badge that is missing is
    /// a smaller wrong than a badge on a file that is perfectly readable.
    static func pdfIsEncrypted(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }

        guard let size = try? handle.seekToEnd(), size > 0 else { return false }
        let start = size > UInt64(pdfTailBytes) ? size - UInt64(pdfTailBytes) : 0
        let tail = text(in: handle, from: start, count: pdfTailBytes)
        if tail.contains("/Encrypt") { return true }

        guard let marker = tail.range(of: "startxref", options: .backwards),
            let offset = UInt64(
                tail[marker.upperBound...].drop(while: \.isWhitespace).prefix(while: \.isNumber)),
            offset < start
        else { return false }
        let section = text(in: handle, from: offset, count: pdfSectionBytes)
        // What follows the dictionary is the book's own content, where the word
        // means nothing.
        let ends = ["stream", "startxref"].compactMap { section.range(of: $0)?.lowerBound }
        return section[..<(ends.min() ?? section.endIndex)].contains("/Encrypt")
    }

    /// Decoded leniently: the bytes may hold anything, what is looked for in
    /// them is ASCII.
    private static func text(in handle: FileHandle, from offset: UInt64, count: Int) -> String {
        guard (try? handle.seek(toOffset: offset)) != nil, let data = try? handle.read(upToCount: count)
        else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}
