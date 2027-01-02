import Foundation

/// The text of an XML file that is going to be written again.
///
/// Reading can afford to be lenient: a title with a wrong letter is still a
/// title. Writing cannot, because everything around the changed field goes back
/// into the file as it was understood. So a file is decoded as exactly the
/// encoding it declares, or not at all.
public enum XMLText {
    public enum Failure: Error, Equatable {
        /// The file declares an encoding that is not in the table below.
        case unknownEncoding(String)
        /// The bytes are not what the file says they are.
        case undecodable(String)
    }

    /// The encodings EPUBs are found in, by the name XML declares them with.
    /// Reference data: a new one is a row. Every one of them writes the
    /// declaration itself in plain ASCII, which is what makes it readable first.
    private static let encodings: [String: String.Encoding] = [
        "utf-8": .utf8, "utf8": .utf8,
        "us-ascii": .ascii, "ascii": .ascii,
        "iso-8859-1": .isoLatin1, "latin1": .isoLatin1, "latin-1": .isoLatin1,
        "iso-8859-2": .isoLatin2,
        "windows-1250": .windowsCP1250, "cp1250": .windowsCP1250,
        "windows-1252": .windowsCP1252, "cp1252": .windowsCP1252,
    ]

    /// `data` as text whose declaration says UTF-8, because that is how it will
    /// be written.
    public static func decode(_ data: Data) throws -> String {
        let (encoding, name, markLength) = try encoding(of: data)
        let bytes = Data(data.dropFirst(markLength))
        // There and back again: a decoder that quietly replaced something does
        // not give the same bytes.
        guard let text = String(data: bytes, encoding: encoding), text.data(using: encoding) == bytes else {
            throw Failure.undecodable(name)
        }
        return declaringUTF8(text)
    }

    /// The encoding, the name to report it by, and how many bytes of byte-order
    /// mark come before the text. A mark outranks the declaration, as it does
    /// for every XML parser.
    private static func encoding(of data: Data) throws -> (String.Encoding, String, Int) {
        let start = [UInt8](data.prefix(4))
        if start.starts(with: [0xEF, 0xBB, 0xBF]) { return (.utf8, "UTF-8", 3) }
        if start.starts(with: [0xFF, 0xFE]) { return (.utf16LittleEndian, "UTF-16", 2) }
        if start.starts(with: [0xFE, 0xFF]) { return (.utf16BigEndian, "UTF-16", 2) }
        // No mark, but `<?` in two bytes each.
        if start == [0x3C, 0x00, 0x3F, 0x00] { return (.utf16LittleEndian, "UTF-16", 0) }
        if start == [0x00, 0x3C, 0x00, 0x3F] { return (.utf16BigEndian, "UTF-16", 0) }

        let head = String(data: Data(data.prefix(200)), encoding: .isoLatin1) ?? ""
        guard let declared = declaredName(in: head) else { return (.utf8, "UTF-8", 0) }
        let name = String(head[declared])
        guard let encoding = encodings[name.lowercased()] else { throw Failure.unknownEncoding(name) }
        return (encoding, name, 0)
    }

    private static func declaringUTF8(_ text: String) -> String {
        guard let declared = declaredName(in: text), encodings[text[declared].lowercased()] != .utf8 else {
            return text
        }
        return text.replacingCharacters(in: declared, with: "UTF-8")
    }

    /// Where the XML declaration names its encoding, when it does.
    private static func declaredName(in text: String) -> Range<String.Index>? {
        let pattern = #"\A<\?xml[^>]*?\sencoding\s*=\s*["']([^"'>]*)["']"#
        guard let expression = try? NSRegularExpression(pattern: pattern),
            let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
        else { return nil }
        return Range(match.range(at: 1), in: text)
    }
}
