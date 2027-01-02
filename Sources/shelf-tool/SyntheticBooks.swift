import Foundation
import ShelfCore
import ShelfFixtures

extension Array {
    /// Splits the array into runs of at most `size`, for writing the index in
    /// transactions that are neither one per book nor one for all of them.
    func chunked(into size: Int) -> [[Element]] {
        guard size > 0 else { return [self] }
        return stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}

/// A reproducible pseudo-random generator.
///
/// The system generator would make every synthetic library different, and two
/// performance measurements would then not be comparable. This is xorshift64*,
/// which is not cryptographic and does not need to be – it makes test data.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed == 0 ? 0x2545_F491_4F6C_DD1D : seed
    }

    mutating func next() -> UInt64 {
        state ^= state >> 12
        state ^= state << 25
        state ^= state >> 27
        return state &* 0x2545_F491_4F6C_DD1D
    }
}

/// The synthetic library's content.
enum SyntheticBooks {
    static let firstNames = [
        "Jane", "Ursula", "Iain", "Octavia", "Terry", "Neil", "Margaret", "Kim", "Ann", "Becky",
        "Arkady", "N. K.", "Martha", "Adrian", "Emily", "Tamsyn", "Susanna", "José", "Ólafur", "Étienne",
    ]
    static let lastNames = [
        "Austen", "Le Guin", "Banks", "Butler", "Pratchett", "Gaiman", "Atwood", "Stanley Robinson",
        "Leckie", "Chambers", "Martine", "Jemisin", "Wells", "Tchaikovsky", "St. John Mandel",
        "Muir", "Clarke", "Saramago", "Ólafsdóttir", "Lefèvre",
    ]
    static let titleHeads = [
        "The Left Hand", "A Memory", "The Long Way", "Ancillary", "The Fifth", "The City", "Station",
        "Gideon", "Piranesi", "Children", "The Player", "Use of", "The Dispossessed", "Small",
        "The Handmaid's", "Red", "Blindness", "The Ministry", "Translation", "A Desolation",
    ]
    static let titleTails = [
        "of Darkness", "Called Empire", "to a Small, Angry Planet", "Justice", "Season", "We Became",
        "Eleven", "the Ninth", "", "of Time", "of Games", "Weapons", "", "Gods", "Tale", "Mars",
        "", "for the Future", "State", "Called Peace",
    ]
    static let seriesNames = [
        "Hainish Cycle", "Culture", "Imperial Radch", "Broken Earth", "Teixcalaan", "Wayfarers",
        "Discworld", "Locked Tomb", "Mars Trilogy", "Children of Time",
    ]
    static let tagPool = [
        "science fiction", "fantasy", "literary", "classics", "space opera", "dystopia",
        "translated", "award winner", "to read", "favourites", "book club", "non-fiction",
    ]
    static let publishers = ["Gollancz", "Orbit", "Tor", "Penguin", "Suhrkamp", "Hodder", "Head of Zeus"]

    /// One synthetic book.
    ///
    /// The awkward cases are mixed in by index rather than at random, so a
    /// given index always produces the same awkwardness and a failing case can
    /// be reproduced by number.
    static func make(index: Int, using random: inout SeededGenerator) -> Book {
        let head = titleHeads[Int(random.next() % UInt64(titleHeads.count))]
        let tail = titleTails[Int(random.next() % UInt64(titleTails.count))]
        var title = tail.isEmpty ? head : "\(head) \(tail)"
        // Every hundredth title is absurdly long, and every 250th needs
        // sanitising – both are things a real library contains.
        if index % 100 == 0 { title += " " + String(repeating: "and the Very Long Subtitle ", count: 12) }
        if index % 250 == 0 { title = "Vol. 1/2: \(title) <Special Edition>" }
        title += " #\(index)"

        let author =
            "\(firstNames[Int(random.next() % UInt64(firstNames.count))]) "
            + "\(lastNames[Int(random.next() % UInt64(lastNames.count))])"

        var tags: [String] = []
        for _ in 0..<(1 + Int(random.next() % 3)) {
            let tag = tagPool[Int(random.next() % UInt64(tagPool.count))]
            if !tags.contains(tag) { tags.append(tag) }
        }

        var identifiers: [String: String] = [:]
        // Every third book has an ISBN, and every 500th repeats an earlier one
        // so the duplicate check has something to find.
        if index % 3 == 0 {
            let serial = index % 500 == 0 ? 1_000 : index
            identifiers["isbn"] = "978" + String(format: "%010d", serial)
        }

        let series: SeriesRef? =
            index % 4 == 0
            ? SeriesRef(
                name: seriesNames[Int(random.next() % UInt64(seriesNames.count))],
                // Half indexes, because novellas have them.
                index: Double(1 + index % 9) + (index % 8 == 0 ? 0.5 : 0))
            : nil

        return Book(
            title: title,
            // Every 200th book has no author at all.
            authors: index % 200 == 0 ? [] : [author],
            series: series,
            rating: Int(random.next() % 6),
            isRead: index % 3 == 1,
            publisher: publishers[Int(random.next() % UInt64(publishers.count))],
            published: Date(timeIntervalSince1970: Double(random.next() % 1_700_000_000)),
            language: index % 10 == 0 ? "de" : "en",
            description: "Synthetic book number \(index), for measuring how Shelf behaves with many of them.",
            tags: tags,
            identifiers: identifiers)
    }

    /// A cover that is a real, decodable image of roughly the size a real cover
    /// is – so the app's pipeline does the work it will really do.
    ///
    /// Every fiftieth book has none, which is what the "Missing Cover"
    /// collection is for.
    static func cover(index: Int, using random: inout SeededGenerator) -> Data? {
        guard index % 50 != 0 else { return nil }
        return MinimalPNG.cover(seed: UInt8(random.next() % 200))
    }
}
