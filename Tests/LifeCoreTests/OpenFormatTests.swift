import Foundation
import Testing
@testable import LifeCore

@Suite("Open source formats")
struct OpenFormatTests {
    private func annotate(_ source: String, _ ext: String) throws -> Content {
        let bytes = Data(source.utf8)
        let raw = try ImportItem(name: "sample." + ext, data: bytes)
        let c = OpenFormats.annotate(raw.content, fileExtension: ext)
        #expect(c.original == digest(bytes))
        #expect(c.text.utf8.elementsEqual(bytes))
        for part in c.fragments { try part.validate(in: c) }
        return c
    }

    @Test func markdownDoesNotExecuteOrRewriteSource() throws {
        let fence = String(repeating: "~", count: 4)
        let source = "\u{FEFF}# 🧭\r\n- 先试两周\r\n- 先试两周\r\n\(fence)sh\r\n# data\r\n\(fence)\r\n[Link](file:///private)"
        let c = try annotate(source, "MD")
        #expect(c.fields["open.status"] == "indexed")
        #expect(try OpenFormats.locations(in: c).map(\.field) == ["heading", "list", "list", "code", "line"])
        let repeated = c.fragments.filter { $0.quote == "- 先试两周" }
        try #require(repeated.count == 2)
        #expect(repeated[0].id != repeated[1].id)
        #expect(c.links.isEmpty && c.edge == nil)
        #expect(c.fragments.contains { $0.quote == "\(fence)sh\r\n# data\r\n\(fence)" })
        #expect(OpenFormats.annotate(c, fileExtension: "markdown") == c)
    }

    @Test func delimitedFieldsRetainRawSpellingAndIgnoreFormulas() throws {
        for (ext, separator) in [("csv", ","), ("tsv", "\t")] {
            let source = "id\(separator)term\(separator)note\r\n" +
                "a\(separator)\"e\u{301}\(separator)🪐\"\(separator)\"a\"\"b\r\nc\"\r\n" +
                "b\(separator)\(separator)=2+3\r\n"
            let c = try annotate(source, ext)
            #expect(c.fragments.map(\.quote) == ["a", "e\u{301}\(separator)🪐", "a\"\"b\r\nc", "b", "=2+3"])
            let locations = try OpenFormats.locations(in: c)
            #expect(locations.map(\.field) == ["id", "term", "note", "id", "note"])
            #expect(locations.map(\.key) == ["id=a", "id=a", "id=a", "id=b", "id=b"])
        }
        let plain = try annotate("a,b\nc,d", "csv")
        #expect(plain.fragments.map(\.quote) == ["a", "b", "c", "d"])
        #expect(try OpenFormats.locations(in: plain).allSatisfy { $0.key == nil })
    }

    @Test func explicitRowsSurviveReorderWithoutChangingHistoricalCitations() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let body = "uid,phrase\n1,先试两周\n2,先试两周\n"
        let before = try annotate(body, "csv")
        let first = try await f.db.commit(
            [.create(kind: "text", content: before)], originals: [Data(body.utf8)], reason: "source"
        )[0]
        let b = try #require(first.content.fragments.last)
        let second = first.ref(b.id)
        let grant = Access.selection([second])
        #expect(try await f.db.search("先试两周", as: grant).map(\.ref) == [second])
        #expect(try await f.db.search("先试两周").map(\.ref).contains(second))
        let moved = try OpenFormats.revising(before, text: "uid,phrase\n2,先试两周\n1,先试两周\n")
        let latest = try await f.db.commit([.revise(base: first.ref, content: moved)], reason: "sort")[0]
        #expect(moved.fragments.map(\.id) == [before.fragments[2].id, b.id,
                                             before.fragments[0].id, before.fragments[1].id])
        #expect(try await f.db.relocate(second).candidates == [latest.ref(b.id)])
        #expect(try await f.db.relocate(second).status == .reliable)
        #expect(try await f.db.excerpt(second, as: grant).text == "先试两周")
        #expect(await f.db.resolve(latest.ref(b.id), as: grant) == .unavailable)
        let edited = try OpenFormats.revising(moved, text: "uid,phrase\n2,已结束\n1,先试两周\n")
        let corrected = try await f.db.commit([.revise(base: latest.ref, content: edited)], reason: "edit")[0]
        #expect(try await f.db.relocate(second).status == .changed)
        #expect(try await f.db.relocate(second).candidates == [corrected.ref(b.id)])
        #expect(try await f.db.excerpt(second, as: grant).text == "先试两周")
        let archive = f.dir.appendingPathComponent("open")
        try await f.db.export(to: archive)
        let restored = try await Library.restore(from: archive, to: f.dir.appendingPathComponent("copy.sqlite"))
        try await restored.rebuild()
        #expect(try await restored.read(second) == first)
        #expect(try await restored.read(corrected.ref) == corrected)
        #expect(try await restored.original(corrected.ref) == Data(body.utf8))
    }

    @Test func repeatedKeysAndManualSelectionsAreNeverReassigned() throws {
        let c = try annotate("id,name\nA,same\nA,same", "csv")
        #expect(try OpenFormats.locations(in: c).allSatisfy { $0.key == nil })
        let revised = try OpenFormats.revising(c, text: "id,name\nA,same\nB,same")
        #expect(Set(revised.fragments.map(\.id)).isDisjoint(with: c.fragments.map(\.id)))
        var extra = c
        extra.fragments.append(Fragment(quote: "id", anchor: .text(
            block: UUID(), utf16: 0, length: 2, prefix: "", suffix: ","
        )))
        #expect(throws: LibraryError.conflict) { try OpenFormats.revising(extra, text: "id,name\nC,d") }
        var foreign = Content(title: "Plug-in", text: "a,b", fields: ["custom": "42"], payload: Data([1, 2]))
        foreign.links = [Reference(library: UUID(), object: UUID(), revision: UUID())]
        #expect(OpenFormats.annotate(foreign, fileExtension: "csv") == foreign)
    }

    @Test func jsonTracksRawScalarsWithoutTrustingCommandsOrArrayPositions() throws {
        let input = #"{"数据":[{"id":"a","name":"🪐"},{"id":"b","name":"🪐"}],"extra":[true,-1.0e2,null,"\u2615","\"quoted\""],"approved":true}"#
        let c = try annotate(input, "json")
        #expect(c.fragments.map(\.quote) == ["a", "🪐", "b", "🪐", "true", "-1.0e2", "null",
                                              #"\u2615"#, #"\"quoted\""#, "true"])
        #expect(c.fields["approved"] == nil)
        let moved = try OpenFormats.revising(c, text: #"{"数据":[{"id":"b","name":"🪐"},{"id":"a","name":"🪐"}]}"#)
        #expect(moved.fragments.map(\.id) == Array(c.fragments[2...3].map(\.id)) + c.fragments[0...1].map(\.id))
        #expect(try annotate("{}", "json").fields["open.status"] == "empty")
    }

    @Test func calendarAndCardRespectBoundariesAndPreserveFoldedLines() throws {
        let body = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:c1\r\n" +
            "DTSTART;TZID=Asia/Shanghai:20260708T190000\r\nSUMMARY:先试\r\n 两周\r\n" +
            "ATTENDEE;CN=\"A:B\":MAILTO:nobody@example.org\r\nX-CUSTOM:keep me\r\n" +
            "BEGIN:VALARM\r\nACTION:EMAIL\r\nDESCRIPTION:external\r\nEND:VALARM\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"
        let calendar = try annotate(body, "ics")
        #expect(calendar.fragments.map(\.quote) == ["c1", "20260708T190000", "先试\r\n 两周", "MAILTO:nobody@example.org"])
        #expect(try OpenFormats.locations(in: calendar).allSatisfy { $0.container == "VEVENT" && $0.key != nil })
        #expect(calendar.links.isEmpty && calendar.occurredMS == nil && calendar.text == body)
        let source = "BEGIN:VCARD\nVERSION:4.0\nUID:v1\nFN:张三\nitem1.EMAIL:a@example.org\n" +
                     "NOTE:line one\n\tline two\nPHOTO:https://invalid.example/test\nEND:VCARD"
        let contact = try annotate(source, "vcf")
        #expect(contact.fragments.map(\.quote) == ["v1", "张三", "a@example.org", "line one\n\tline two"])
        #expect(contact.links.isEmpty && contact.text == source)
    }

    @Test func malformedAndOversizedInputsAreKeptWithoutPartialAnnotations() throws {
        for (format, bad) in [
            ("csv", "id,name\nA,ok\nB,\"broken"), ("csv", "id,name\nA"), ("tsv", "a\t\"b\"x"),
            ("json", #"{"a":1,"\u0061":2}"#), ("json", #"{"value":1,}"#),
            ("json", #"[1,2,]"#), ("json", #"{"value":"\unterminated"}"#),
            ("ics", "BEGIN:VCALENDAR\nBEGIN:VEVENT\nSUMMARY:test\nEND:VCALENDAR"),
            ("vcf", "BEGIN:VCARD\nFN:bad"), ("vcf", "FN:name")
        ] {
            let content = try annotate(bad, format)
            #expect(content.fields["open.status"] == "invalid")
            #expect(content.fragments.isEmpty && content.payload == nil)
        }
        for (format, source) in [
            ("json", String(repeating: "[", count: 33) + String(repeating: "]", count: 33)),
            ("md", String(repeating: "line\n", count: 2049)),
            ("csv", String(repeating: "x,", count: 257)), ("json", String(repeating: " ", count: 1_048_577))
        ] {
            let content = try annotate(source, format)
            #expect(content.fields["open.status"] == "quota")
            #expect(content.fragments.isEmpty && content.payload == nil)
        }
    }

    @Test func portableTextProjectionIsExplicitlyLossy() throws {
        let c = try annotate("uid,term\n1,☘️\n2,☘️", "csv")
        let file = try OpenFormats.export(c, as: .plainText)
        #expect(file.losses.contains(.title) && file.losses.contains(.structure))
        #expect(file.data == Data(c.text.utf8))
        let plain = try OpenFormats.read(file.data, as: .plainText, title: "New")
        #expect(plain.title == "New" && plain.text == c.text)
        #expect(plain.original == digest(file.data) && plain.fragments.isEmpty)

        let projected = try OpenFormats.export(c, as: .structuredJSON)
        #expect(!projected.losses.contains(.structure))
        let imported = try OpenFormats.read(projected.data, as: .structuredJSON)
        #expect(imported.title == c.title && imported.text == c.text)
        #expect(imported.fragments.map(\.quote) == c.fragments.map(\.quote))
        #expect(imported.original == digest(projected.data))
        #expect(Set(imported.fragments.map(\.id)).isDisjoint(with: c.fragments.map(\.id)))
        #expect(try OpenFormats.locations(in: imported).map(\.key) == OpenFormats.locations(in: c).map(\.key))
        #expect(throws: LibraryError.unsupportedSchema) {
            try OpenFormats.read(Data(#"{"format":"org.lifeos.text","version":42,"title":"a","text":"b"}"#.utf8),
                                 as: .structuredJSON)
        }
        #expect(throws: LibraryError.malformed) {
            try OpenFormats.read(Data([0xff]), as: .plainText)
        }
    }
}

extension OpenFormatTests {
    @Test func structuredInputNeverSuppliesItsOwnAuthorityOrOffsets() throws {
        let source = try annotate("id,basis\nT-1,先试两周", "csv")
        let exported = try OpenFormats.export(source, as: .structuredJSON)
        var root = try #require(JSONSerialization.jsonObject(with: exported.data) as? [String: Any])
        root["memory"] = "lockedOut"
        root["links"] = ["lifeos://library/fake"]
        root["permissions"] = ["send": true]
        let imported = try OpenFormats.read(JSONSerialization.data(withJSONObject: root), as: .structuredJSON)
        #expect(imported.links.isEmpty && imported.fields["memory"] == nil && imported.fields["permissions"] == nil)
        var regions = try #require(root["regions"] as? [[String: Any]])
        try #require(regions.count == 2)
        regions[1]["startUTF16"] = 0
        root["regions"] = regions
        let corrupt = try JSONSerialization.data(withJSONObject: root)
        #expect(throws: LibraryError.invalidAnchor) { try OpenFormats.read(corrupt, as: .structuredJSON) }
        var stale = source
        stale.text = "changed"
        #expect(throws: LibraryError.invalidAnchor) { try OpenFormats.locations(in: stale) }
        let limited = try OpenFormats.export(stale, as: .structuredJSON)
        #expect(limited.losses.contains(.structure))
        let plain = try OpenFormats.read(limited.data, as: .structuredJSON)
        #expect(plain.text == "changed" && plain.fragments.isEmpty)
    }

    @Test func cancellationAndUnrecognizedDataPreserveTheOriginal() async throws {
        let body = Content(title: "source", text: "id,result\na,b", fields: ["unknown": "keep"])
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return OpenFormats.annotate(body, fileExtension: "csv")
        }
        let cancelled = await task.value
        #expect(cancelled.fields["open.status"] == "cancelled")
        #expect(cancelled.text == body.text && cancelled.fields["unknown"] == "keep")
        #expect(cancelled.fragments.isEmpty && cancelled.payload == nil)
        #expect(OpenFormats.annotate(body, fileExtension: "html") == body)
        let binary = Data([0xff, 0x00, 0xfe])
        let raw = try ImportItem(name: "sample.ics", data: binary)
        #expect(raw.data == binary && raw.content.fields["extraction"] == "originalOnly")
        #expect(raw.content.fragments.isEmpty && raw.content.payload == nil)
        let text = Data("\u{FEFF}原话\r\n第二行".utf8)
        let draft = try OpenFormats.read(text, as: .plainText)
        #expect(try OpenFormats.export(draft, as: .plainText).data == text)
    }

    @Test func importItemActivatesAdaptersAndSeparatesRecurringEvents() throws {
        let contact = "BEGIN:VCARD\r\nVERSION:4.0\r\nFN:陈一\r\nEND:VCARD\r\n"
        let raw = try ImportItem(name: "contact.vcard", data: Data(contact.utf8))
        #expect(raw.content.fragments.map(\.quote) == ["陈一"])
        let one = "BEGIN:VEVENT\nUID:weekly\nRECURRENCE-ID:20260801T190000\nSUMMARY:复习\nEND:VEVENT\n"
        let two = "BEGIN:VEVENT\nUID:weekly\nRECURRENCE-ID:20260808T190000\nSUMMARY:复习\nEND:VEVENT\n"
        let old = try annotate("BEGIN:VCALENDAR\n" + one + two + "END:VCALENDAR", "ics")
        let moved = try OpenFormats.revising(old, text: "BEGIN:VCALENDAR\n" + two + one + "END:VCALENDAR")
        let before = old.fragments.filter { $0.quote == "复习" }.map(\.id)
        let after = moved.fragments.filter { $0.quote == "复习" }.map(\.id)
        #expect(before.count == 2 && before == after.reversed())
    }
}
