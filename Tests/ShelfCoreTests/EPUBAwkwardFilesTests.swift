import Foundation
import Testing

@testable import ShelfCore

/// Files that are legal and unusual: a field somebody commented out, markup
/// quoted inside a text, a namespace declared where few expect it, a name from
/// before UTF-8. A write has to find the right place in each, or refuse.
@Suite("Writing into an awkward EPUB")
struct EPUBAwkwardFilesTests {

    private static func opf(_ metadata: String, dc: String = #" xmlns:dc="http://purl.org/dc/elements/1.1/""#) -> String
    {
        """
        <?xml version="1.0" encoding="utf-8"?>
        <package xmlns="http://www.idpf.org/2007/opf"\(dc) version="2.0" unique-identifier="id">
          <metadata>
            \(metadata)
          </metadata>
          <manifest><item id="text" href="text.xhtml" media-type="application/xhtml+xml"/></manifest>
          <spine><itemref idref="text"/></spine>
        </package>
        """
    }

    private static func value(_ name: String, in text: String) throws -> String? {
        try XMLTree.parse(text).firstText(named: name)
    }

    // MARK: Comments and quoted markup

    @Test("a field that was commented out is not the one that is written")
    func commentIsSkipped() throws {
        let comment = "<!-- <dc:title>Draft</dc:title> -->"
        let text = Self.opf("\(comment)<dc:title>Old<!-- </dc:title> --></dc:title>")
        let patched = try EPUBOPFPatch.apply(.init(title: "New"), to: text).text
        #expect(patched.contains(comment))
        #expect(try Self.value("title", in: patched) == "New")
    }

    @Test("markup quoted inside a description is text, not a field")
    func quotedMarkupIsText() throws {
        let text = Self.opf(
            "<dc:title>Old</dc:title><dc:description><![CDATA[about <dc:publisher>X</dc:publisher>]]></dc:description>"
                + "<dc:publisher>Old Press</dc:publisher>")
        let patched = try EPUBOPFPatch.apply(.init(publisher: "New Press", description: "Short"), to: text).text
        #expect(try Self.value("publisher", in: patched) == "New Press")
        #expect(try Self.value("description", in: patched) == "Short")
    }

    @Test("a field inside another field is refused when both would be written")
    func nestedFieldsAreRefused() throws {
        let text = Self.opf("<dc:description>a <dc:publisher>X</dc:publisher></dc:description>")
        #expect(throws: EPUBOPFPatch.Failure.self) {
            try EPUBOPFPatch.apply(.init(publisher: "New", description: "Short"), to: text)
        }
    }

    // MARK: Namespaces

    @Test("a new field brings the declaration along when the file only makes it on single elements")
    func namespaceIsDeclaredWhereItIsMissing() throws {
        let uri = "http://purl.org/dc/elements/1.1/"
        let prefixed = Self.opf(#"<dc:title xmlns:dc="\#(uri)">Old</dc:title>"#, dc: "")
        #expect(
            try EPUBOPFPatch.apply(.init(publisher: "P"), to: prefixed).text
                .contains(#"<dc:publisher xmlns:dc="\#(uri)">P</dc:publisher>"#))
        let unprefixed = Self.opf(#"<title xmlns="\#(uri)">Old</title>"#, dc: "")
        #expect(
            try EPUBOPFPatch.apply(.init(publisher: "P"), to: unprefixed).text
                .contains(#"<publisher xmlns="\#(uri)">P</publisher>"#))
        let ordinary = Self.opf("<dc:title>Old</dc:title>")
        #expect(
            try EPUBOPFPatch.apply(.init(publisher: "P"), to: ordinary).text.contains("<dc:publisher>P</dc:publisher>"))
    }

    // MARK: Names inside the archive

    @Test("a name that is not UTF-8 is carried forward byte for byte")
    func oldNameIsKept() throws {
        // Written with a placeholder of the same length, then made what an old
        // tool would have left: one byte that is not UTF-8, and no UTF-8 flag.
        var data = try EPUBArchiveWriter.archive([
            .raw(path: "mimetype", text: "application/epub+zip"), .raw(path: "k#pitel.xhtml", text: "x"),
        ])
        for index in data.indices where data[index] == UInt8(ascii: "#") { data[index] = 0x81 }
        let rewritten = try EPUBArchiveWriter.archive(
            try EPUBArchiveWriter.entries(rewriting: try ZipReader(data: data)))

        let name = Data([UInt8(ascii: "k"), 0x81]) + Data("pitel.xhtml".utf8)
        let first = try #require(rewritten.range(of: name))
        // Once in front of the file, once in the directory.
        #expect(rewritten.range(of: name, in: first.upperBound..<rewritten.endIndex) != nil)
        // The flag that would call it UTF-8 sits 24 bytes before the name.
        #expect(rewritten[first.lowerBound - 23] & 0x08 == 0)
    }

    @Test("a name too long for a ZIP is refused, not fatal")
    func longNameIsRefused() {
        #expect(throws: ZipArchiveWriter.Failure.self) {
            try ZipArchiveWriter().archive([.raw(path: String(repeating: "a", count: 70_000), text: "x")])
        }
    }
}
