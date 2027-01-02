import AppKit
import ShelfCore

/// Correcting names across the library: authors, series, publishers, tags.
extension LibraryModel {
    // MARK: An author's own sort form

    /// What an author's row currently says its sort form is, for an editor
    /// to show as a starting point. Falls back to the derived rule when
    /// nobody has corrected this name yet.
    func authorSort(for name: String) async -> String {
        guard let index else { return AuthorSort.of(name) }
        return (try? await index.authorSort(for: name)) ?? AuthorSort.of(name)
    }

    /// A person's own correction of how an author's name sorts —
    /// `AuthorSort.of` gets a Dutch *van*, a Spanish double surname wrong,
    /// and until this existed there was no way to say so (`docs/BACKLOG.md`).
    ///
    /// Written to `library.json` first — the index is a cache and a rebuild
    /// would otherwise drop the correction silently (ADR 0001) — then to the
    /// live index, so the sidebar and the table sort by it at once, without
    /// waiting for a rebuild nobody asked for.
    func setAuthorSort(_ sortForm: String, for name: String) {
        guard let library, var descriptor else { return }
        let trimmed = sortForm.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            descriptor = try library.update(descriptor) { $0.authorSortOverrides[name] = trimmed }
        } catch {
            show(error, doing: Loc.string("save the sort name for “%@”", name))
            return
        }
        self.descriptor = descriptor
        Task {
            guard let index else { return }
            do {
                try await index.applyAuthorSortOverrides([name: trimmed])
                await reload()
            } catch {
                show(error, doing: Loc.string("apply the sort name for “%@”", name))
            }
        }
    }

    // MARK: Renaming and merging names (Sprint 8)

    /// Every spelling of a kind, for the sheet's list. Read off the facets the
    /// sidebar already loaded, so the sheet costs no query.
    func allNames(of kind: NameKind) -> [LibraryIndex.Facet] {
        switch kind {
        case .author: return authorFacets
        case .series: return seriesFacets
        case .publisher: return publisherFacets
        case .tag: return tagFacets
        }
    }

    /// What the merge would do, computed against the loaded entries. The sheet
    /// shows this and `applyMerge` executes this — one value, as every other
    /// plan in this program works (ADR 0002, decision 6).
    func plan(for merge: NameMerge) -> NameMergePlan {
        NameEdit.plan(merge, over: entries)
    }

    /// Writes the merge: one `metadata.opf` per book and one index row per
    /// book, through the ordinary editing chain, wrapped in a single undo step
    /// named for what it did.
    ///
    /// **It does not move a folder** (ADR 0007). What it does is offer to,
    /// afterwards, through `organizeSuggestion`.
    func applyMerge(_ merge: NameMerge, undoManager: UndoManager?) async {
        guard merge.refusal == nil else { return }
        let plan = plan(for: merge)
        guard !plan.isEmpty else {
            mergeReport = Loc.string("Nothing to change")
            return
        }

        // The same frame every edit across a selection uses, so the count is
        // pluralised by the catalogue and the sentence is German in a German
        // window (ADR 0016).
        await beginBatch(
            plan.changes,
            actionName: plan.bookCount > 1
                ? Loc.string(
                    "%1$@ (%2$@)", Loc.core(merge.actionName),
                    Loc.count("%lld books", plan.bookCount))
                : Loc.core(merge.actionName),
            undoManager: undoManager)?.value
        mergeReport = Loc.count("%lld books changed", plan.bookCount)
        organizeSuggestion = plan.bookCount
    }

    // MARK: Similar spellings (Sprint 18, Teil C2)

    enum SimilarSpellingsPhase: Equatable {
        case ready([SimilarSpellingGroup])
        case done(mergedGroups: Int, mergedBooks: Int)
    }

    /// Opens the preview with every group `SimilarSpellings` proposes across
    /// the whole library, authors and publishers together. Nothing is
    /// merged by this — a proposal fills the same preview list a person
    /// fills by hand (`docs/BACKLOG.md`'s own "Wishes" entry), and the
    /// confirmation stays exactly where "Merge into…" already put it.
    func beginSimilarSpellings() {
        similarSpellingsPhase = .ready(
            SimilarSpellings.authorGroups(among: entries) + SimilarSpellings.publisherGroups(among: entries))
    }

    /// Merges every accepted group as **one** undo step, through the same
    /// `NameEdit.replacing` "Merge into…" already executes — a proposal
    /// this sure of itself is still carried out by the one command Shelf
    /// already trusted to fold spellings together, not by a second path.
    func applySimilarSpellings(_ groups: [SimilarSpellingGroup], undoManager: UndoManager?) {
        let merges = groups.map(\.asMerge)
        guard !merges.isEmpty else {
            similarSpellingsPhase = nil
            return
        }
        let affected = entries.filter { entry in
            merges.contains { merge in
                merge.kind.names(of: entry.book).contains(where: Set(merge.sources).contains)
            }
        }
        guard !affected.isEmpty else {
            similarSpellingsPhase = .done(mergedGroups: 0, mergedBooks: 0)
            return
        }
        edit(affected, actionName: Loc.string("Merge Similar Spellings"), undoManager: undoManager) { book in
            for merge in merges {
                if let updated = NameEdit.replacing(merge, in: book) { book = updated }
            }
        }
        similarSpellingsPhase = .done(mergedGroups: merges.count, mergedBooks: affected.count)
        organizeSuggestion = affected.count
    }

    // MARK: Standardize fields (Sprint 18, Teil C3)

    enum FieldStandardizationPhase: Equatable {
        case ready(FieldStandardizationPlan)
        case done(Int)
    }

    /// Computes C3's plan over the whole library and holds it fixed for the
    /// sheet to show. Nothing is written by this — every rule underneath it
    /// is a pure function with exactly one right answer, but the write
    /// itself is still a deliberate, previewed command like every other one
    /// (ADR 0018), not something that happens on opening a menu.
    func beginFieldStandardization() {
        fieldStandardizationPhase = .ready(FieldStandardization.plan(over: entries))
    }

    /// Writes exactly the plan that was shown — not a recomputation of it —
    /// as one undo step regardless of how many books or fields it touches.
    func applyFieldStandardization(_ plan: FieldStandardizationPlan, undoManager: UndoManager?) {
        guard !plan.isEmpty else {
            fieldStandardizationPhase = nil
            return
        }
        beginBatch(
            plan.changes,
            actionName: Self.actionName(Loc.string("Standardize Fields"), books: plan.bookCount),
            undoManager: undoManager)
        fieldStandardizationPhase = .done(plan.bookCount)
        organizeSuggestion = plan.bookCount
    }

    func refreshFacets() async {
        guard let index else { return }
        do {
            let read = try await session.result(of: {
                (
                    try await index.tagFacets(), try await index.authorFacets(),
                    try await index.seriesFacets(), try await index.publisherFacets()
                )
            })
            guard let read else { return }
            (tagFacets, authorFacets, seriesFacets, publisherFacets) = read
        } catch {
            show(error, doing: Loc.string("read the library index"))
        }
    }
}
