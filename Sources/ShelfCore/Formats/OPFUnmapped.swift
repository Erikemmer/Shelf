import Foundation

/// The statements in an OPF that Shelf has no field for: a translator, the
/// rights, what a scan was made from, a second ISBN.
///
/// They are kept as elements and written back, so that the first edit in Shelf
/// does not strip a file another program or a person wrote. Written one way –
/// attributes sorted, text escaped as everywhere else – so that a file written
/// twice is the same file twice.
extension OPFDocument {
    /// The namespaces `render` declares for the whole file. An element that uses
    /// another one has to bring its declaration along.
    private static let declared = [
        "xmlns": "http://www.idpf.org/2007/opf",
        "xmlns:dc": "http://purl.org/dc/elements/1.1/",
        "xmlns:opf": "http://www.idpf.org/2007/opf",
    ]

    /// Wrappers from OPF 1.x around what `<metadata>` holds directly today.
    private static let wrappers: Set<String> = ["dc-metadata", "x-metadata"]

    /// The sidecar beside a book, when it is there, can be read and is this
    /// book's. What another book's file says must not be mixed into this one.
    static func sidecar(in folder: URL, of id: UUID) -> Parsed? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(fileName)),
            let parsed = try? read(data, fallbackTitle: ""), parsed.book.id == id
        else { return nil }
        return parsed
    }

    // MARK: Reading

    /// Everything in `<metadata>` that `book`, just read from the same file, does
    /// not already say.
    static func unmappedElements(in root: XMLTree.Element, book: Book) -> [XMLTree.Element] {
        guard let metadata = root.firstChild(named: "metadata") else { return [] }
        var scope = namespaces(of: root)
        scope.merge(namespaces(of: metadata)) { $1 }

        var statements: [XMLTree.Element] = []
        for child in metadata.children {
            guard wrappers.contains(child.name) else {
                statements.append(selfContained(child, in: scope))
                continue
            }
            let inner = scope.merging(namespaces(of: child)) { $1 }
            statements.append(contentsOf: child.children.map { selfContained($0, in: inner) })
        }

        var modelled = Modelled(root)
        return stillTrue(statements.filter { !modelled.takes($0) }, of: book)
    }

    /// Which statements the reader turned into the book's own fields. It takes
    /// each in the order the reader does, so what is left is what was passed over.
    private struct Modelled {
        private let roles: [String: String]
        private let seriesIsCalibres: Bool
        private var taken: Set<String> = []

        init(_ root: XMLTree.Element) {
            roles = refinedRoles(root)
            seriesIsCalibres = root.descendants(named: "meta").contains {
                $0.attribute("name") == "calibre:series" && !($0.attribute("content") ?? "").isEmpty
            }
        }

        mutating func takes(_ element: XMLTree.Element) -> Bool {
            switch element.name {
            case "title", "publisher", "language", "description":
                return element.text.isEmpty || taken.insert(element.name).inserted
            case "date":
                // Calibre's placeholder for "no date" says nothing worth keeping.
                if element.text.isEmpty || element.text.hasPrefix("0101-01-01") { return true }
                return OPFDate.parse(element.text) != nil && taken.insert("date").inserted
            case "creator":
                let role = element.attribute("role") ?? element.attribute("id").flatMap { roles[$0] }
                return element.text.isEmpty || role == nil || role?.lowercased() == "aut"
            case "subject":
                return true
            case "identifier":
                return element.text.isEmpty
            case "meta":
                return takesMeta(element)
            default:
                return false
            }
        }

        private mutating func takesMeta(_ meta: XMLTree.Element) -> Bool {
            // Named ones are `unmappedMetas`, or a field.
            if meta.attribute("name") != nil { return true }
            switch meta.attribute("property") {
            case "dcterms:modified": return true
            case "belongs-to-collection": return !seriesIsCalibres && taken.insert("series").inserted
            default: return false
            }
        }
    }

    // MARK: Writing

    /// The kept statements that may stand beside `book` as it is now.
    ///
    /// Where the reader takes the first of several, a kept second value would
    /// step in for a field somebody has just cleared. So it goes with the field.
    static func stillTrue(_ elements: [XMLTree.Element], of book: Book) -> [XMLTree.Element] {
        let kept = elements.filter { element in
            switch element.name {
            case "title": return !book.title.isEmpty
            case "publisher": return !(book.publisher ?? "").isEmpty
            case "language": return !(book.language ?? "").isEmpty
            case "description": return !(book.description ?? "").isEmpty
            case "date": return book.published != nil || OPFDate.parse(element.text) == nil
            case "identifier": return isFurther(element, to: book)
            case "meta" where element.attribute("property") == "belongs-to-collection": return book.series != nil
            default: return true
            }
        }
        return withoutDanglingReferences(kept)
    }

    /// Whether an identifier says more than the book's own do. Never one of a
    /// scheme the book no longer has.
    private static func isFurther(_ element: XMLTree.Element, to book: Book) -> Bool {
        let scheme = scheme(of: element)
        if scheme == "uuid" { return UUID(uuidString: stripURNPrefix(element.text)) != book.id }
        guard let current = book.identifiers.first(where: { $0.key.lowercased() == scheme })?.value else {
            return false
        }
        return current != element.text
    }

    /// `<meta refines="#id">` says something about another element. Shelf writes
    /// its own elements without those ids, so only one about a kept element
    /// still means anything – and such a meta can itself be refined.
    private static func withoutDanglingReferences(_ elements: [XMLTree.Element]) -> [XMLTree.Element] {
        var kept = elements
        while true {
            let ids = Set(kept.compactMap { $0.attribute("id") })
            let next = kept.filter { element in
                guard let target = element.attribute("refines"), target.hasPrefix("#") else { return true }
                return ids.contains(String(target.dropFirst()))
            }
            if next.count == kept.count { return kept }
            kept = next
        }
    }

    /// One element on one line, whatever it looked like in its source.
    static func rendered(_ element: XMLTree.Element) -> String {
        var tag = element.qualifiedName
        for name in element.qualifiedAttributes.keys.sorted() {
            tag += " \(name)=\"\(escapedAttribute(element.qualifiedAttributes[name] ?? ""))\""
        }
        guard !element.text.isEmpty || !element.children.isEmpty else { return "<\(tag)/>" }
        let inside = escaped(element.text) + element.children.map { rendered($0) }.joined()
        return "<\(tag)>\(inside)</\(element.qualifiedName)>"
    }

    // MARK: Namespaces

    private static func namespaces(of element: XMLTree.Element) -> [String: String] {
        element.qualifiedAttributes.filter { $0.key == "xmlns" || $0.key.hasPrefix("xmlns:") }
    }

    /// The element with a declaration for every prefix it uses that Shelf's own
    /// file does not declare the same way.
    private static func selfContained(
        _ element: XMLTree.Element, in scope: [String: String]
    ) -> XMLTree.Element {
        var result = element
        // Shelf's own identifier carries this id, and an id is used once.
        if result.qualifiedAttributes["id"] == "uuid_id" {
            result.qualifiedAttributes["id"] = nil
            result.attributes["id"] = nil
        }
        for key in prefixesUsed(by: element) {
            guard element.qualifiedAttributes[key] == nil, let uri = scope[key], uri != declared[key] else { continue }
            result.qualifiedAttributes[key] = uri
        }
        return result
    }

    /// As the attributes that would declare them: `xmlns:dc`, or `xmlns`.
    private static func prefixesUsed(by element: XMLTree.Element) -> Set<String> {
        func key(_ name: String) -> String? {
            guard let colon = name.firstIndex(of: ":") else { return nil }
            return "xmlns:" + String(name[..<colon])
        }
        var result: Set<String> = [key(element.qualifiedName) ?? "xmlns"]
        // An attribute without a prefix is in no namespace at all.
        for name in element.qualifiedAttributes.keys where !name.hasPrefix("xmlns") && !name.hasPrefix("xml:") {
            if let used = key(name) { result.insert(used) }
        }
        for child in element.children { result.formUnion(prefixesUsed(by: child)) }
        return result
    }
}
