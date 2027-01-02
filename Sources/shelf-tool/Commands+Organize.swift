import Foundation
import ShelfCore
import ShelfFixtures

/// Ordering the library, exporting it.
extension Commands {

    // MARK: Ordering the library (Sprint 8)

    static func names(_ arguments: [String]) async throws {
        guard arguments.count >= 2, let kind = NameKind(rawValue: arguments[1]) else {
            print("usage: shelf-tool names <library> <author|series|publisher|tag>")
            exit(2)
        }
        let (_, index) = try openLibrary(arguments[0])
        let facets: [LibraryIndex.Facet]
        switch kind {
        case .author: facets = try await index.authorFacets()
        case .series: facets = try await index.seriesFacets()
        case .publisher: facets = try await index.publisherFacets()
        case .tag: facets = try await index.tagFacets()
        }
        print("\(facets.count) \(kind.pluralLabel.lowercased())")
        for facet in facets { print("  \(facet.count)\t\(facet.name)") }
    }

    /// Renames or merges names, through exactly the core the window uses.
    ///
    /// With no source spellings it is a dry run: it prints the plan and writes
    /// nothing, which is what the proof run checks before it checks the result.
    static func merge(_ arguments: [String]) async throws {
        guard arguments.count >= 3, let kind = NameKind(rawValue: arguments[1]) else {
            print("usage: shelf-tool merge <library> <author|series|publisher|tag> <target> <source>…")
            exit(2)
        }
        let (library, index) = try openLibrary(arguments[0])
        let merge = NameMerge(
            kind: kind, sources: Array(arguments.dropFirst(3)), target: arguments[2])

        let entries = try await index.allEntries()
        if merge.sources.isEmpty {
            // Nothing to fold: say what carries the target spelling today and
            // stop. A dry run writes nothing at all.
            let carrying = entries.count { kind.names(of: $0.book).contains(merge.trimmedTarget) }
            print("dry run · \(carrying) books already say “\(merge.trimmedTarget)” · nothing written")
            return
        }
        if let refusal = merge.refusal {
            print("refused: \(refusal)")
            exit(1)
        }

        let plan = NameEdit.plan(merge, over: entries)
        print("plan: \(plan.summary())")
        guard !plan.isEmpty else { return }

        let started = Date()
        let editor = MetadataEditor(library: library)
        for (entry, change) in plan.changes {
            _ = try await editor.apply(change, to: entry, in: index)
        }
        print(
            "\(merge.actionName): \(plan.bookCount) books · "
                + ImportReport.duration(Date().timeIntervalSince(started)))
        print("no folder was moved — that is `organize`")
    }

    /// The preview, and only with `--run` the moving.
    static func organize(_ arguments: [String]) async throws {
        guard let path = arguments.first else {
            print("usage: shelf-tool organize <library> [--run]")
            exit(2)
        }
        let (library, index) = try openLibrary(path)
        let entries = try await index.allEntries()
        let root = library.root
        let folds = VolumeCase.folds(at: root)
        let plan = OrganizePlanner.plan(
            entries: entries, foldsCase: folds,
            folderExists: { OrganizeBookProbe.exists($0, under: root) },
            folderIsEmpty: { OrganizeBookProbe.isEmpty($0, under: root) },
            folderHoldsBook: { OrganizeBookProbe.holdsBook(at: $0, id: $1, under: root) })

        print("volume folds case: \(folds ? "yes" : "no")")
        // The cache being wrong about where a book is, is the cache's problem:
        // bring it level before anything else is decided.
        if !plan.relocated.isEmpty {
            try await writeFolders(plan.relocated.map { ($0.bookID, $0.folder) }, to: index)
            print("\(plan.relocated.count) books were already at their new folder — the index says so now")
        }
        print("plan: \(plan.summary())")
        for move in plan.moves.prefix(10) { print("  \(move.from)\n    → \(move.to)") }
        if plan.moves.count > 10 { print("  … \(plan.moves.count - 10) more") }
        for reason in BlockedBook.Reason.allCases {
            let group = plan.blocked(for: reason)
            guard !group.isEmpty else { continue }
            print("  \(reason.label): \(group.count)")
            for one in group.prefix(6) { print("    \(one.title) → \(one.wantedPath)") }
        }

        guard arguments.contains("--run") else {
            print("nothing was moved — add --run")
            return
        }

        let started = Date()
        let outcome = try await OrganizeRunner(makeHasher: PortableSHA256Hasher.factory)
            .run(
                .init(library: library, plan: plan, manifest: OrganizeManifest.read(in: library)),
                progress: { progress in
                    // The untidy exit, exactly as `import` and `send` have one.
                    if let after = ProcessInfo.processInfo.environment["SHELF_EXIT_AFTER"]
                        .flatMap(Int.init), progress.done >= after
                    {
                        print("SHELF_EXIT_AFTER=\(after) – leaving the process now, mid-run")
                        exit(9)
                    }
                })

        // The folder first, the index second — always (ADR 0001).
        try await writeFolders(outcome.moved, to: index)
        try outcome.report.append(in: library)
        print(outcome.report.headline)
        print("took \(ImportReport.duration(Date().timeIntervalSince(started)))")
        for failure in outcome.report.failures { print("  FAILED \(failure.title): \(failure.message)") }
    }

    static func organizeUndo(_ arguments: [String]) async throws {
        guard let path = arguments.first else {
            print("usage: shelf-tool organize-undo <library>")
            exit(2)
        }
        let (library, index) = try openLibrary(path)
        let manifest = OrganizeManifest.read(in: library)
        guard !manifest.isEmpty || manifest.inFlight != nil else {
            print("no organise to undo — there is no manifest in this library")
            return
        }
        let outcome = try await OrganizeRunner(makeHasher: PortableSHA256Hasher.factory)
            .undo(manifest, in: library)
        try await writeFolders(outcome.moved, to: index)
        try outcome.report.append(in: library)
        print(outcome.report.headline)
        for failure in outcome.report.failures { print("  FAILED \(failure.title): \(failure.message)") }
    }

    /// Brings the index level with where the folders now are.
    private static func writeFolders(
        _ moved: [(bookID: UUID, folder: String)], to index: LibraryIndex
    ) async throws {
        for (bookID, folder) in moved {
            guard var entry = try await index.entry(id: bookID) else { continue }
            entry.folder = folder
            try await index.save(entry)
        }
    }

    static func export(_ arguments: [String]) async throws {
        guard arguments.count >= 2 else {
            print("usage: shelf-tool export <library> <destination> [archive|books|calibre] [--flat] [--links]")
            exit(2)
        }
        let (library, index) = try openLibrary(arguments[0])
        let destination = URL(fileURLWithPath: arguments[1])
        let preset: ExportPreset =
            switch arguments.count > 2 ? arguments[2] : "archive" {
            case "books": .booksOnly
            case "calibre": .forCalibre
            default: .archive
            }
        var options = preset.options
        if arguments.contains("--flat") { options.structure = .flat }
        if arguments.contains("--links") { options.prefersHardLinks = true }
        if let refusal = options.refusal {
            print("refused: \(refusal)")
            exit(1)
        }

        if let refusal = ExportDestination.refusal(for: destination, libraryRoot: library.root) {
            print("refused: \(refusal.message)")
            exit(1)
        }

        let entries = try await index.allEntries()
        let previous = ExportManifest.read(at: destination)
        let plan = ExportPlanner.plan(
            entries: entries, libraryRoot: library.root, destination: destination, options: options,
            manifest: previous, coversWholeLibrary: true)
        print("preset: \(preset.label)")
        print("plan: \(plan.summary())")
        if plan.optionsChanged { print("  (the options differ from last time — everything is written again)") }

        let outcome = try await ExportRunner(makeHasher: PortableSHA256Hasher.factory)
            .run(
                .init(destination: destination, plan: plan, libraryName: library.name),
                manifest: previous)
        print(outcome.report.headline)
        print("copied \(ByteCount.format(outcome.report.copiedBytes)) · hard links \(outcome.report.hardLinkCount)")
        for problem in outcome.report.recordProblems { print("  \(problem.label)") }
        for path in outcome.report.removed { print("  TO THE TRASH \(path)") }
        for path in outcome.report.notTrashed + outcome.report.keptBack { print("  KEPT \(path)") }
        for path in outcome.report.occupied { print("  NAME TAKEN \(path)") }
        for failure in outcome.report.failures { print("  FAILED \(failure.title): \(failure.message)") }
    }

    /// Whether two libraries really hold the same thing — the check the whole
    /// export exists to pass.
    ///
    /// Field by field rather than by a digest of everything: a single
    /// mismatched digest says "something differs" and this has to say *what*,
    /// or a failure is not actionable.
    static func compare(_ arguments: [String]) async throws {
        guard arguments.count >= 2 else {
            print("usage: shelf-tool compare <one library> <other library>")
            exit(2)
        }
        let (_, one) = try openLibrary(arguments[0])
        let (_, other) = try openLibrary(arguments[1])
        let mine = try await one.allEntries()
        let theirs = try await other.allEntries()

        print("books: \(mine.count) and \(theirs.count)")
        var problems: [String] = []
        if mine.count != theirs.count { problems.append("the two hold a different number of books") }

        // By UUID, because that is the identity (CONCEPT §5.3) and the folder
        // names are exactly what an export is allowed to change.
        let byID = Dictionary(theirs.map { ($0.book.id, $0) }, uniquingKeysWith: { first, _ in first })
        var compared = 0
        for entry in mine {
            guard let match = byID[entry.book.id] else {
                problems.append("missing from the second library: \(entry.book.title)")
                continue
            }
            compared += 1
            let a = entry.book
            let b = match.book
            if a.title != b.title { problems.append("title differs: \(a.title) / \(b.title)") }
            if a.authors != b.authors { problems.append("authors differ: \(a.title)") }
            if a.rating != b.rating { problems.append("rating differs: \(a.title) (\(a.rating) / \(b.rating))") }
            if a.isRead != b.isRead { problems.append("read status differs: \(a.title)") }
            if a.series != b.series { problems.append("series differs: \(a.title)") }
            if a.shelves != b.shelves {
                problems.append("shelves differ: \(a.title) (\(a.shelves) / \(b.shelves))")
            }
            // A "for Calibre" export adds mapped tags on purpose, so the check
            // is that every tag of the original is still there.
            let missing = Set(a.tags).subtracting(Set(b.tags))
            if !missing.isEmpty { problems.append("tags missing: \(a.title) \(missing.sorted())") }
        }

        print("compared by UUID: \(compared)")
        if problems.isEmpty {
            print("the two libraries agree on titles, authors, ratings, read status, series, shelves and tags")
        } else {
            for problem in problems.prefix(30) { print("  \(problem)") }
            if problems.count > 30 { print("  … \(problems.count - 30) more") }
            exit(1)
        }
    }

    static func firstTitles(_ arguments: [String]) async throws {
        guard arguments.count >= 2, let count = Int(arguments[1]) else {
            print("usage: shelf-tool first-titles <library> <count>")
            exit(2)
        }
        let (_, index) = try openLibrary(arguments[0])
        for entry in try await firstBooks(count, in: index) { print(entry.book.title) }
    }

    static func setAuthor(_ arguments: [String]) async throws {
        guard arguments.count >= 3 else {
            print("usage: shelf-tool set-author <library> <title> <author>")
            exit(2)
        }
        let (library, index) = try openLibrary(arguments[0])
        let entry = try await findBook(arguments[1], in: index)
        // Through the field's own rules, not by assigning behind their back.
        guard case .changed(let edited) = BookField.authors.apply(arguments[2], to: entry.book) else {
            print("unchanged")
            return
        }
        let change = MetadataChange.make(from: entry.book) { $0 = edited }
        _ = try await MetadataEditor(library: library).apply(change, to: entry, in: index)
        print("“\(entry.book.title)”: authors → \(edited.authors.joined(separator: " & "))")
    }

    /// Puts something in the way of a book's target folder, so the organise
    /// preview has a real obstacle to name.
    ///
    /// **Why it is built this way, and not by giving two books one path.** A
    /// target path ends in the library's own running number — `Emma (17)` —
    /// and that number is `UNIQUE` in the index. So two *indexed* books can
    /// never want the same folder: the number is exactly what makes the name
    /// unique, which is why it is in the name at all (ADR 0002). The planner's
    /// `collision` and `caseOnlyCollision` guards are therefore defensive, and
    /// they are covered by unit tests that hand the planner the state directly.
    ///
    /// What *can* happen on a real disk, and what this builds, is a folder
    /// already sitting where a book wants to go: left by a killed run, made by
    /// hand in the Finder, or restored from a backup. Two shapes:
    ///
    /// * `exact` — a folder at the target path, with a file in it.
    /// * `case`  — a folder whose name differs from the target only in its
    ///   capitals. On this Mac that *is* the target folder; on a
    ///   case-sensitive volume it is a different folder and no obstacle at
    ///   all, which is the whole reason `VolumeCase` measures instead of
    ///   assuming.
    static func makeCollision(_ arguments: [String]) async throws {
        guard arguments.count >= 2, ["exact", "case"].contains(arguments[1]) else {
            print("usage: shelf-tool make-collision <library> exact|case")
            exit(2)
        }
        let (library, index) = try openLibrary(arguments[0])
        let entries = try await index.allEntries()

        // A book that is actually going to move — one already in the right
        // place would never ask about its destination.
        let folds = VolumeCase.folds(at: library.root)
        guard
            let victim = entries.first(where: {
                let target = OrganizePlanner.target(for: $0)
                return target != $0.folder
                    && !VolumeCase.isCaseOnly(from: $0.folder, to: target, folding: folds)
                    && !OrganizeBookProbe.exists(target, under: library.root)
            })
        else {
            print("no book in this library is due to move — run an edit first")
            exit(1)
        }

        let target = OrganizePlanner.target(for: victim)
        let inTheWay = arguments[1] == "exact" ? target : flippedCase(target)
        let url = library.root.appendingPathComponent(inTheWay, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data("something somebody put here\n".utf8)
            .write(to: url.appendingPathComponent("not-a-book.txt"))

        print("\(arguments[1]): “\(victim.book.title)” wants \(target)")
        print("  and something is already at \(inTheWay)")
        if arguments[1] == "case" {
            print(
                "  this volume folds case: \(folds ? "yes — so that is the same folder" : "no — so it is a different one")"
            )
        }
    }

    /// The last path component with its capitals turned over, so the result
    /// differs from the original in nothing else.
    private static func flippedCase(_ path: String) -> String {
        var parts = path.split(separator: "/").map(String.init)
        guard let last = parts.popLast() else { return path }
        let flipped = String(
            last.map { $0.isUppercase ? Character($0.lowercased()) : Character($0.uppercased()) })
        return (parts + [flipped]).joined(separator: "/")
    }
}
