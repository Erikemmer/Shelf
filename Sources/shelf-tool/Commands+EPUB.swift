import Foundation
import ShelfCore
import ShelfFixtures

/// Writing into an EPUB, proven on copies.
extension Commands {

    // MARK: epub-roundtrip

    /// The strict round trip (`docs/adr/0021-…`) against EPUBs nobody here
    /// wrote: read with `ZipReader`, every entry carried forward through
    /// `EPUBArchiveWriter` unchanged, written out, read again. `<folder>` is
    /// only ever read; the round-tripped copy is the only thing written, and
    /// it goes to `<output folder>`, never back over the original.
    static func epubRoundtrip(_ arguments: [String]) throws {
        guard arguments.count >= 2 else {
            print("usage: shelf-tool epub-roundtrip <folder> <output folder>")
            exit(2)
        }
        let folder = URL(fileURLWithPath: (arguments[0] as NSString).expandingTildeInPath, isDirectory: true)
        let output = URL(fileURLWithPath: (arguments[1] as NSString).expandingTildeInPath, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        let names =
            (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?
            .filter { $0.lowercased().hasSuffix(".epub") }.sorted() ?? []
        guard !names.isEmpty else {
            print("no .epub files in \(folder.path)")
            exit(2)
        }

        var allOK = true
        for name in names {
            let source = folder.appendingPathComponent(name)
            do {
                let before = try Data(contentsOf: source)
                let originalArchive = try ZipReader(data: before)
                let rewritten = try EPUBArchiveWriter.entries(rewriting: originalArchive)
                let after = try EPUBArchiveWriter.archive(rewritten)
                try after.write(to: output.appendingPathComponent(name))
                let roundTripped = try ZipReader(data: after)

                let ok = try Self.verifyRoundtrip(original: originalArchive, roundTripped: roundTripped, name: name)
                let deflated = originalArchive.files.filter { $0.method == .deflate }.count
                print(
                    "\(name): \(before.count) bytes before, \(after.count) bytes after, "
                        + "\(originalArchive.entries.count) entries, \(deflated) deflated, "
                        + "\(ok ? "identical ✓" : "MISMATCH")")
                allOK = allOK && ok
            } catch {
                print("\(name): FAILED – \(error)")
                allOK = false
            }
        }
        if !allOK { exit(1) }
    }

    /// Every entry the same path, the same decompressed bytes, and the same
    /// method – a DEFLATEd entry that came back stored would round-trip
    /// "successfully" by every other measure and still be the bug this
    /// writer exists to not have.
    private static func verifyRoundtrip(original: ZipReader, roundTripped: ZipReader, name: String) throws -> Bool {
        guard original.entries.map(\.path) == roundTripped.entries.map(\.path) else {
            print("  \(name): entry names differ")
            return false
        }
        var ok = true
        for entry in original.files {
            guard let rewrittenEntry = roundTripped.entry(at: entry.path) else { continue }
            if rewrittenEntry.method != entry.method {
                print("  \(name): \(entry.path) changed method (\(entry.method) → \(rewrittenEntry.method))")
                ok = false
            }
            if try original.data(for: entry) != (try roundTripped.data(for: rewrittenEntry)) {
                print("  \(name): \(entry.path) payload differs")
                ok = false
            }
        }
        return ok
    }

    // MARK: epub-metadata-patch

    /// The strict round trip, but with a real metadata change: title,
    /// authors and publisher patched via `EPUBOPFPatch`, proving Sprint
    /// 10's sharper claim — exactly one entry of the archive differs
    /// afterwards, and it reads back as what was written — against real
    /// books, not only synthetic ones.
    static func epubMetadataPatch(_ arguments: [String]) throws {
        guard arguments.count >= 2 else {
            print("usage: shelf-tool epub-metadata-patch <folder> <output folder>")
            exit(2)
        }
        let folder = URL(fileURLWithPath: (arguments[0] as NSString).expandingTildeInPath, isDirectory: true)
        let output = URL(fileURLWithPath: (arguments[1] as NSString).expandingTildeInPath, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        let names =
            (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?
            .filter { $0.lowercased().hasSuffix(".epub") }.sorted() ?? []
        guard !names.isEmpty else {
            print("no .epub files in \(folder.path)")
            exit(2)
        }

        var allOK = true
        for name in names {
            let source = folder.appendingPathComponent(name)
            do {
                let before = try Data(contentsOf: source)
                let originalArchive = try ZipReader(data: before)
                let read = EPUBMetadata.read(originalArchive, fallbackTitle: name)

                let fields = EPUBOPFPatch.Fields(
                    title: "[Shelf] " + read.book.title,
                    authors: read.book.authors.map { "[Shelf] " + $0 },
                    publisher: "[Shelf] " + (read.book.publisher ?? "Publisher"),
                    description: "[Shelf] a description this run added")

                let patched = try EPUBOPFPatch.entries(patching: fields, in: originalArchive, now: Date())
                let after = try EPUBArchiveWriter.archive(patched.entries)
                try after.write(to: output.appendingPathComponent(name))
                let result = try ZipReader(data: after)

                let outcome = try Self.verifyExactlyOneEntryDiffers(original: originalArchive, patched: result)
                let readBack = EPUBMetadata.read(result, fallbackTitle: name)
                let titleOK = readBack.book.title == fields.title
                let sizeDelta = after.count - before.count
                let sign = sizeDelta >= 0 ? "+" : ""
                var line = "\(name): \(before.count) bytes before, \(after.count) bytes after "
                line += "(archive \(sign)\(sizeDelta)), "
                line +=
                    "OPF \(outcome.opfBefore) → \(outcome.opfAfter) bytes (+\(outcome.opfAfter - outcome.opfBefore)), "
                line += "\(outcome.differing.count) entr\(outcome.differing.count == 1 ? "y" : "ies") differ "
                line += "(\(outcome.differing.joined(separator: ", "))), "
                line += "title read back \(titleOK ? "✓" : "✗ (\(readBack.book.title))")"
                if !patched.unwritten.isEmpty {
                    line += ", could not write: \(patched.unwritten.joined(separator: ", "))"
                }
                print(line)
                allOK = allOK && outcome.ok && titleOK
            } catch {
                print("\(name): FAILED – \(error)")
                allOK = false
            }
        }
        if !allOK { exit(1) }
    }

    // MARK: epub-cover-patch

    /// A small, valid-enough JPEG (magic number and an `FFD9` end marker;
    /// nothing here decodes it, so the pixels in between never matter) —
    /// shelf-tool's own synthetic cover, never a borrowed image
    /// (`CLAUDE.md`).
    static let syntheticJPEGCover = Data(
        [0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01]
            + Array(repeating: UInt8(0x99), count: 512) + [0xFF, 0xD9])
    static let syntheticPNGCover = Data(
        [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + Array(repeating: UInt8(0x33), count: 512))

    /// `EPUBCoverPatch`'s own claim (`docs/adr/0021-…`): a cover change
    /// touches exactly one entry when the manifest already names a cover of
    /// the same format, and exactly two — the image and the OPF — when the
    /// format changes and the media-type has to be corrected. Run twice per
    /// book: once with a cover in the book's own format, once with one in a
    /// different format, against real books nobody here wrote.
    static func epubCoverPatch(_ arguments: [String]) throws {
        guard arguments.count >= 2 else {
            print("usage: shelf-tool epub-cover-patch <folder> <output folder>")
            exit(2)
        }
        let folder = URL(fileURLWithPath: (arguments[0] as NSString).expandingTildeInPath, isDirectory: true)
        let output = URL(fileURLWithPath: (arguments[1] as NSString).expandingTildeInPath, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        let names =
            (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?
            .filter { $0.lowercased().hasSuffix(".epub") }.sorted() ?? []
        guard !names.isEmpty else {
            print("no .epub files in \(folder.path)")
            exit(2)
        }

        var allOK = true
        for name in names {
            let source = folder.appendingPathComponent(name)
            do {
                let before = try Data(contentsOf: source)
                let originalArchive = try ZipReader(data: before)

                let sameFormat = try EPUBCoverPatch.entries(
                    patchingCover: Self.syntheticJPEGCover, in: originalArchive)
                // `EPUBCoverPatch.Result.replacedExisting` is the ground
                // truth for which case a book fell into — not
                // `EPUBMetadata.read(…).cover != nil`, which was used here
                // until Sprint 11's own Fall-b proof against real, stripped
                // books found the two disagree: `EPUBMetadata`'s reader has
                // its own fallback ("no manifest cover → the first image in
                // the archive", for a hand-made EPUB or a comic with no
                // declaration at all), so a book with its cover declaration
                // removed but *some* other image still inside it read back
                // as "already has a cover" here while `EPUBCoverPatch`
                // itself correctly took the case b (add a new one) branch —
                // this command then checked case a's own entry count against
                // a case b result and failed for no real reason.
                let hadCover = sameFormat.replacedExisting

                let after = try EPUBArchiveWriter.archive(sameFormat.entries)
                try after.write(to: output.appendingPathComponent(name))
                let reread = try ZipReader(data: after)
                let differing = Self.differingFilePaths(original: originalArchive, patched: reread)
                let readBack = EPUBMetadata.read(reread, fallbackTitle: name)
                let coverOK = readBack.cover == Self.syntheticJPEGCover
                let entryCountOK =
                    hadCover
                    ? differing.count == 1 : reread.entries.count == originalArchive.entries.count + 1

                var crossFormatNote = ""
                var crossFormatOK = true
                if hadCover {
                    let crossFormat = try EPUBCoverPatch.entries(
                        patchingCover: Self.syntheticPNGCover, in: originalArchive)
                    let crossAfter = try EPUBArchiveWriter.archive(crossFormat.entries)
                    let crossReread = try ZipReader(data: crossAfter)
                    let crossDiffering = Self.differingFilePaths(original: originalArchive, patched: crossReread)
                    crossFormatOK = crossDiffering.count == 2 && crossFormat.mediaTypeCorrected != nil
                    let correction = crossFormat.mediaTypeCorrected.map { " (\($0.from) → \($0.to))" } ?? ""
                    crossFormatNote =
                        ", a different-format cover touches \(crossDiffering.count) entries\(correction)"
                }

                let sizeDelta = after.count - before.count
                let sign = sizeDelta >= 0 ? "+" : ""
                let percent = before.isEmpty ? 0 : Double(sizeDelta) / Double(before.count) * 100
                var line =
                    "\(name): case \(hadCover ? "a" : "b") (\(hadCover ? "already has a cover" : "no cover yet")), "
                line += "\(before.count) bytes before, \(after.count) bytes after (\(sign)\(sizeDelta), "
                line += String(format: "%+.2f%%), ", percent)
                line +=
                    "\(differing.count) entr\(differing.count == 1 ? "y" : "ies") differ (\(differing.joined(separator: ", ")))"
                line += crossFormatNote
                line += ", cover read back \(coverOK ? "✓" : "✗")"
                print(line)
                allOK = allOK && entryCountOK && coverOK && crossFormatOK
            } catch {
                print("\(name): FAILED – \(error)")
                allOK = false
            }
        }
        if !allOK { exit(1) }
    }

    // MARK: epub-cover-real-size

    /// Sprint 11's own follow-up to `epubCoverPatch` above: that command's
    /// own numbers are all measured against `syntheticJPEGCover`, 530-odd
    /// bytes — so every one of the six real books *shrank*, a number nobody
    /// would ever see in practice, since a real cover a person actually
    /// wants written is rarely smaller than what is already there. This
    /// command patches every book in `<folder>` with a REAL cover — read
    /// straight out of `<cover source.epub>` with `EPUBMetadata`, the same
    /// reader everything else in this project trusts — so the size delta
    /// printed is what a real cover replacement actually costs.
    static func epubCoverRealSize(_ arguments: [String]) throws {
        guard arguments.count >= 3 else {
            print("usage: shelf-tool epub-cover-real-size <cover source.epub> <folder> <output folder>")
            exit(2)
        }
        let coverSource = URL(fileURLWithPath: (arguments[0] as NSString).expandingTildeInPath)
        let folder = URL(fileURLWithPath: (arguments[1] as NSString).expandingTildeInPath, isDirectory: true)
        let output = URL(fileURLWithPath: (arguments[2] as NSString).expandingTildeInPath, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        guard let coverSourceData = try? Data(contentsOf: coverSource),
            let coverSourceArchive = try? ZipReader(data: coverSourceData),
            let realCover = EPUBMetadata.read(coverSourceArchive, fallbackTitle: coverSource.lastPathComponent).cover
        else {
            print("\(coverSource.path): no cover could be read from it")
            exit(2)
        }
        print("real cover: \(realCover.count) bytes, from \(coverSource.lastPathComponent)")

        let names =
            (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?
            .filter { $0.lowercased().hasSuffix(".epub") }.sorted() ?? []
        guard !names.isEmpty else {
            print("no .epub files in \(folder.path)")
            exit(2)
        }

        var allOK = true
        for name in names {
            let source = folder.appendingPathComponent(name)
            do {
                let before = try Data(contentsOf: source)
                let originalArchive = try ZipReader(data: before)
                let patched = try EPUBCoverPatch.entries(patchingCover: realCover, in: originalArchive)
                let after = try EPUBArchiveWriter.archive(patched.entries)
                try after.write(to: output.appendingPathComponent(name))
                let reread = try ZipReader(data: after)
                let readBack = EPUBMetadata.read(reread, fallbackTitle: name)
                let coverOK = !patched.changed || readBack.cover == realCover

                let sizeDelta = after.count - before.count
                let sign = sizeDelta >= 0 ? "+" : ""
                let percent = before.isEmpty ? 0 : Double(sizeDelta) / Double(before.count) * 100
                var line = "\(name): "
                if patched.changed {
                    line += "\(before.count) bytes before, \(after.count) bytes after (\(sign)\(sizeDelta), "
                    line += String(format: "%+.2f%%)", percent)
                } else {
                    line += "already had this exact cover — no change, nothing written (\(before.count) bytes)"
                }
                line += ", cover read back \(coverOK ? "✓" : "✗")"
                print(line)
                allOK = allOK && coverOK
            } catch {
                print("\(name): FAILED – \(error)")
                allOK = false
            }
        }
        if !allOK { exit(1) }
    }

    /// Every file entry present in both archives whose compressed bytes,
    /// method, CRC or uncompressed size differ — sorted, so two runs of
    /// this tool print the same order.
    private static func differingFilePaths(original: ZipReader, patched: ZipReader) -> [String] {
        var differing: [String] = []
        for entry in original.files {
            guard let patchedEntry = patched.entry(at: entry.path) else { continue }
            let originalPayload = try? original.compressedData(for: entry)
            let patchedPayload = try? patched.compressedData(for: patchedEntry)
            let same =
                entry.method == patchedEntry.method && entry.crc32 == patchedEntry.crc32
                && entry.uncompressedSize == patchedEntry.uncompressedSize && originalPayload == patchedPayload
            if !same { differing.append(entry.path) }
        }
        return differing.sorted()
    }

    // MARK: epub-file-replace-proof

    /// `EPUBFileReplacement`'s whole path, against copies of every real
    /// `.epub` in `<folder>` — never `<folder>` itself (`CLAUDE.md`: a
    /// Calibre-style source folder is only ever read). Two parts:
    ///
    /// 1. The whole path, once per book, **sequentially** — the same
    ///    requirement `EPUBFileReplacement`'s own doc comment states: a
    ///    caller replacing several books' files does them one at a time,
    ///    so the peak memory this run costs is one book's, not all six's.
    /// 2. Each of the four refusals, once, against a fresh copy of a real
    ///    book — and a check, after each, that exactly the original file
    ///    is what that refusal's own folder still holds. Plus the case
    ///    Korrektur 1 turned from a refusal into a fact: the Trash itself
    ///    declining, after the swap already put the book right.
    ///
    /// Uses the real `.trash` disposal throughout: this is the CLI process,
    /// not the `swift test` runner, and `FolderDisposal.trash` is reliable
    /// here (the runner-only `trashItem` failure this sprint found is
    /// documented in `CHANGELOG.md` and worked around in
    /// `EPUBFileReplacementTests` with a `Bin`, never here).
    static func epubFileReplaceProof(_ arguments: [String]) throws {
        guard arguments.count >= 2 else {
            print("usage: shelf-tool epub-file-replace-proof <folder> <working folder>")
            exit(2)
        }
        let folder = URL(fileURLWithPath: (arguments[0] as NSString).expandingTildeInPath, isDirectory: true)
        let working = URL(fileURLWithPath: (arguments[1] as NSString).expandingTildeInPath, isDirectory: true)

        let names =
            (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?
            .filter { $0.lowercased().hasSuffix(".epub") }.sorted() ?? []
        guard !names.isEmpty else {
            print("no .epub files in \(folder.path)")
            exit(2)
        }

        var allOK = true
        print("— the whole path, \(names.count) real books, one at a time —")
        allOK = Self.wholeReplacePathProof(names: names, source: folder, working: working) && allOK
        print("")
        print("— the four refusals, plus the disposal-failure fact, each against a fresh copy —")
        allOK = Self.refusalProofs(sample: names[0], source: folder, working: working) && allOK
        if !allOK { exit(1) }
    }

    /// Section 1: `EPUBFileReplacement.replace` against a copy of each real
    /// book, one after another — never a `TaskGroup`, never `async let`,
    /// so nothing about this loop lets two books' archives be in memory
    /// at once.
    private static func wholeReplacePathProof(names: [String], source: URL, working: URL) -> Bool {
        let runFolder = working.appendingPathComponent("whole-path", isDirectory: true)
        try? FileManager.default.removeItem(at: runFolder)
        guard (try? FileManager.default.createDirectory(at: runFolder, withIntermediateDirectories: true)) != nil
        else {
            print("could not create \(runFolder.path)")
            return false
        }

        var allOK = true
        var verifiedInTrash = 0
        for name in names {
            let copy = runFolder.appendingPathComponent(name)
            do {
                try FileManager.default.copyItem(at: source.appendingPathComponent(name), to: copy)
                let before = try Data(contentsOf: copy)
                let beforeDigest = FileDigest.sha256(of: before, makeHasher: PortableSHA256Hasher.factory)
                let originalArchive = try ZipReader(data: before)
                let read = EPUBMetadata.read(originalArchive, fallbackTitle: name)

                let fields = EPUBOPFPatch.Fields(
                    title: "[Shelf] " + read.book.title,
                    authors: read.book.authors.map { "[Shelf] " + $0 },
                    publisher: "[Shelf] " + (read.book.publisher ?? "Publisher"),
                    description: "[Shelf] written into the book by epub-file-replace-proof")
                let patched = try EPUBOPFPatch.entries(patching: fields, in: originalArchive, now: Date())
                let newContent = try EPUBArchiveWriter.archive(patched.entries)

                let result = try EPUBFileReplacement.replace(with: newContent, at: copy, bookID: UUID())
                let readBack = try EPUBMetadata.read(url: copy)
                let titleOK = readBack.book.title == fields.title

                // Korrektur 2: don't take "the Trash accepted it" on faith
                // — hash what actually landed there and check it against
                // what the folder held before, the same "copy, verify,
                // then trust" ADR 0002 asks of every other copy.
                var trashOK = true
                let trashLine: String
                switch result.originalDisposal {
                case .trashed(let trashedAt):
                    if let trashedAt, let trashedData = try? Data(contentsOf: trashedAt),
                        FileDigest.sha256(of: trashedData, makeHasher: PortableSHA256Hasher.factory) == beforeDigest
                    {
                        verifiedInTrash += 1
                        trashLine = "original in the Trash, hashed there and confirmed bit-identical ✓"
                    } else {
                        trashOK = false
                        trashLine = "✗ original said to be in the Trash but its hash there does not match"
                    }
                case .leftAsDebris(let debrisName, let reason):
                    // The book is still correct; this is the disposal
                    // itself declining, reported as a fact, not this run
                    // failing (Korrektur 1).
                    trashLine = "the Trash refused (\(reason)) — the old bytes are left as \(debrisName)"
                }

                print(
                    "\(name): \(before.count) → \(newContent.count) bytes, "
                        + "hash \(String(beforeDigest.prefix(10)))… → \(String(result.format.sha256.prefix(10)))…, "
                        + "read back \(titleOK ? "✓" : "✗ (\(readBack.book.title))"), \(trashLine)")
                allOK = allOK && titleOK && trashOK
            } catch {
                print("\(name): FAILED – \(error)")
                allOK = false
            }
        }
        print("original verified bit-identical in the Trash for \(verifiedInTrash) of \(names.count) books")
        return allOK
    }

    /// Section 2: the four refusals, each demonstrated once against a
    /// fresh copy of `sample` — a real book, not a synthetic fixture — and
    /// each followed by a check that the refusal's own folder holds
    /// exactly the original file afterwards: no `.part`, no half-result.
    /// Plus the one case that Korrektur 1 turned from a refusal into a
    /// fact: the Trash itself declining the old bytes, once the swap has
    /// already put the book right.
    private static func refusalProofs(sample: String, source: URL, working: URL) -> Bool {
        let runFolder = working.appendingPathComponent("refusals", isDirectory: true)
        try? FileManager.default.removeItem(at: runFolder)
        guard (try? FileManager.default.createDirectory(at: runFolder, withIntermediateDirectories: true)) != nil
        else {
            print("could not create \(runFolder.path)")
            return false
        }
        let original = source.appendingPathComponent(sample)

        var allOK = true
        allOK = Self.proveNotAnEPUBRefused(sample: original, in: runFolder) && allOK
        allOK = Self.proveDRMRefused(sample: original, in: runFolder) && allOK
        allOK = Self.proveReadOnlyRefused(sample: original, in: runFolder) && allOK
        allOK = Self.proveDisposalFailureIsAFact(sample: original, in: runFolder) && allOK
        allOK = Self.proveReadBackFailedRefused(sample: original, in: runFolder) && allOK
        return allOK
    }

    /// One book's copy, alone in its own numbered subfolder of `parent`, so
    /// "exactly the original file and nothing else" can be checked with a
    /// plain directory listing rather than having to name every sibling.
    private static func aloneCopy(of sample: URL, named name: String, in parent: URL) throws -> URL {
        let folder = parent.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appendingPathComponent(sample.lastPathComponent)
        try FileManager.default.copyItem(at: sample, to: copy)
        return copy
    }

    /// After a refusal, `folder` must hold exactly the one file the copy
    /// started as – the same bytes, and nothing named after
    /// `EPUBFileReplacement.partialPrefix` left behind.
    private static func onlyOriginalRemains(in folder: URL, name: String, unchangedFrom before: Data) -> Bool {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        guard names == [name] else {
            print("  ✗ \(folder.lastPathComponent): expected only \(name), found \(names)")
            return false
        }
        let after = try? Data(contentsOf: folder.appendingPathComponent(name))
        guard after == before else {
            print("  ✗ \(folder.lastPathComponent): \(name) changed")
            return false
        }
        return true
    }

    private static func proveNotAnEPUBRefused(sample: URL, in parent: URL) -> Bool {
        do {
            let copy = try Self.aloneCopy(of: sample, named: "not-an-epub", in: parent)
            // Truncated to a handful of bytes: still named `.epub`, no
            // longer a readable ZIP at all.
            try Data([0x50, 0x4B, 0x03, 0x04]).write(to: copy, options: .atomic)
            let before = try Data(contentsOf: copy)
            do {
                try EPUBFileReplacement.replace(with: Data(), at: copy, bookID: UUID())
                print("not-an-epub: ✗ did not refuse")
                return false
            } catch EPUBFileReplacement.Refusal.notAnEPUB {
                let ok = Self.onlyOriginalRemains(
                    in: copy.deletingLastPathComponent(), name: copy.lastPathComponent, unchangedFrom: before)
                print("not-an-epub: refused ✓, original intact \(ok ? "✓" : "✗")")
                return ok
            }
        } catch {
            print("not-an-epub: FAILED to set up – \(error)")
            return false
        }
    }

    private static func proveDRMRefused(sample: URL, in parent: URL) -> Bool {
        do {
            let copy = try Self.aloneCopy(of: sample, named: "drm-protected", in: parent)
            let archive = try ZipReader(url: copy)
            var entries = try EPUBArchiveWriter.entries(rewriting: archive)
            entries.append(.raw(path: "META-INF/encryption.xml", text: "<encryption/>"))
            try EPUBArchiveWriter.archive(entries).write(to: copy, options: .atomic)
            let before = try Data(contentsOf: copy)
            do {
                try EPUBFileReplacement.replace(with: Data(), at: copy, bookID: UUID())
                print("drm-protected: ✗ did not refuse")
                return false
            } catch EPUBFileReplacement.Refusal.drmProtected {
                let ok = Self.onlyOriginalRemains(
                    in: copy.deletingLastPathComponent(), name: copy.lastPathComponent, unchangedFrom: before)
                print("drm-protected: refused ✓, original intact \(ok ? "✓" : "✗")")
                return ok
            }
        } catch {
            print("drm-protected: FAILED to set up – \(error)")
            return false
        }
    }

    private static func proveReadOnlyRefused(sample: URL, in parent: URL) -> Bool {
        do {
            let copy = try Self.aloneCopy(of: sample, named: "read-only", in: parent)
            let folder = copy.deletingLastPathComponent()
            let before = try Data(contentsOf: copy)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }

            guard !FileManager.default.isWritableFile(atPath: folder.path) else {
                print("read-only: skipped – this process can write through the permission bits (root?)")
                return true
            }
            do {
                try EPUBFileReplacement.replace(with: Data(), at: copy, bookID: UUID())
                print("read-only: ✗ did not refuse")
                return false
            } catch EPUBFileReplacement.Refusal.readOnlyVolume(let volume) {
                let ok = Self.onlyOriginalRemains(in: folder, name: copy.lastPathComponent, unchangedFrom: before)
                print("read-only: refused ✓ (“\(volume)”), original intact \(ok ? "✓" : "✗")")
                return ok
            }
        } catch {
            print("read-only: FAILED to set up – \(error)")
            return false
        }
    }

    /// Not a refusal any more (Korrektur 1): the swap has already put the
    /// book right by the time disposal is even attempted, so a Trash that
    /// declines the old bytes does not undo it. Proves the book is correct,
    /// and that the old bytes are still findable — under
    /// `EPUBFileReplacement.partialPrefix`, not silently gone — for the
    /// next call in that folder to sweep.
    private static func proveDisposalFailureIsAFact(sample: URL, in parent: URL) -> Bool {
        do {
            let copy = try Self.aloneCopy(of: sample, named: "disposal-fails", in: parent)
            let before = try Data(contentsOf: copy)
            let archive = try ZipReader(data: before)
            let read = EPUBMetadata.read(archive, fallbackTitle: copy.lastPathComponent)
            let fields = EPUBOPFPatch.Fields(title: "[Shelf] " + read.book.title)
            let patched = try EPUBOPFPatch.entries(patching: fields, in: archive, now: Date())
            let newContent = try EPUBArchiveWriter.archive(patched.entries)

            let result = try EPUBFileReplacement.replace(with: newContent, at: copy, bookID: UUID(), disposal: .none)
            guard case .leftAsDebris(let debrisName, let reason) = result.originalDisposal else {
                print("disposal-fails: ✗ expected .leftAsDebris, got \(result.originalDisposal)")
                return false
            }
            let bookOK = (try? Data(contentsOf: copy)) == newContent
            let folder = copy.deletingLastPathComponent()
            let names = Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            let debrisIntact =
                names == [copy.lastPathComponent, debrisName]
                && (try? Data(contentsOf: folder.appendingPathComponent(debrisName))) == before
            print(
                "disposal-fails: not a refusal ✓ — book correct \(bookOK ? "✓" : "✗"), "
                    + "old bytes left as \(debrisName) (\(reason)), intact and alone \(debrisIntact ? "✓" : "✗")")
            return bookOK && debrisIntact
        } catch {
            print("disposal-fails: FAILED to set up – \(error)")
            return false
        }
    }

    private static func proveReadBackFailedRefused(sample: URL, in parent: URL) -> Bool {
        do {
            let copy = try Self.aloneCopy(of: sample, named: "read-back-fails", in: parent)
            let before = try Data(contentsOf: copy)
            // A "new" file that is a readable EPUB but a different, much
            // smaller book – the original's title and author do not come
            // back, so the read-back step has to catch it.
            let bareOPF = """
                <?xml version='1.0' encoding='utf-8'?>
                <package xmlns:dc="http://purl.org/dc/elements/1.1/" version="2.0" unique-identifier="id">
                  <metadata>
                    <dc:identifier id="id">urn:uuid:\(UUID().uuidString)</dc:identifier>
                  </metadata>
                  <manifest>
                    <item id="text" href="text.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine><itemref idref="text"/></spine>
                </package>
                """
            let bareEntries: [ZipArchiveWriter.Entry] = [
                .raw(path: "mimetype", text: "application/epub+zip"),
                .raw(
                    path: "META-INF/container.xml",
                    text: """
                        <?xml version="1.0" encoding="UTF-8"?>
                        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                          <rootfiles>
                            <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
                          </rootfiles>
                        </container>
                        """),
                .raw(path: "OEBPS/content.opf", text: bareOPF),
                .raw(path: "OEBPS/text.xhtml", text: "<html><body><p>empty</p></body></html>"),
            ]
            let newContent = try EPUBArchiveWriter.archive(bareEntries)
            do {
                try EPUBFileReplacement.replace(with: newContent, at: copy, bookID: UUID())
                print("read-back-fails: ✗ did not refuse")
                return false
            } catch EPUBFileReplacement.Refusal.readBackFailed {
                let ok = Self.onlyOriginalRemains(
                    in: copy.deletingLastPathComponent(), name: copy.lastPathComponent, unchangedFrom: before)
                print("read-back-fails: refused ✓, original intact \(ok ? "✓" : "✗")")
                return ok
            }
        } catch {
            print("read-back-fails: FAILED to set up – \(error)")
            return false
        }
    }
}
