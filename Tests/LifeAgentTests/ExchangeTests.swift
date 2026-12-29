import Foundation
import LifeAgent
import Testing

@Suite("Control Center exchange v1")
struct ExchangeTests {
    private let fixture = #"""
    {
      "format":"org.lifeos.control", "version":1,
      "metadata":{"title":"测试报告 \ud83d\udcc4", "timeMS":9223372036854775807, "cost":0.1234567890123456789,"price":1e-7,"multiplier":4E3},
      "agents":[{"version":1,"name":"=2+2","role":"核对，\"数字\"\r\n\t先试两周","contextTokens":4096},
                {"version":1,"name":"@role","role":"A\u0085B\u2028C\u2029\u00a0","rate":-5.1}],
      "workflows":[{"version":1,"nodes":[{"x":-2.25,"enabled":true,"caption":"\u0301data"}],"edges":[]}],
      "tools":[{"version":1,"manifest":"{\"version\":2,\"id\":\"synthetic_read\"}"}],
      "runs":[{"version":1,"charge":null,"tokens":1.2e-6,"success":false}],
      "artifacts":[{"version":1,"text":"正文\n\u0060\u0060\u0060\n# title\n[1]","citations":[1,2],
                    "compound:key":"e\u0301","yes":"🗂️","-key":"001","=formula":"+fixture"}]
    }
    """#

    private func encode(_ format: ExchangeFormat, text: String? = nil) throws -> Data {
        try ControlExchange.encode(Data((text ?? fixture).utf8), as: format)
    }

    @Test(arguments: ExchangeFormat.allCases)
    func roundTrip(_ format: ExchangeFormat) throws {
        let data = try encode(format)
        let result = try ControlExchange.decode(data, as: format)
        #expect(result == (try encode(.json)))
        let readable = String(decoding: result, as: UTF8.self)
        #expect(readable.contains("9223372036854775807"))
        #expect(readable.contains("0.1234567890123456789"))
        #expect(readable.contains("先试两周"))
        #expect(readable.contains("1.0e-7"))
        #expect(readable.contains("4.0e+3"))
        #expect(readable.utf8.contains(0xcc))
        let again = try ControlExchange.encode(result, as: format)
        #expect(again == data)
        #expect(ExchangeFormat(pathExtension: format.pathExtension.uppercased()) == format)
    }

    @Test(arguments: ExchangeFormat.allCases)
    func studyBundleKeepsEditableGraphAndExactToolManifests(_ format: ExchangeFormat) throws {
        let original = try ControlBundle.study()
        let encoded = try original.encoded(as: format)
        let restored = try ControlBundle.decode(encoded, as: format)
        #expect(restored == original)
        #expect(!restored.tools.isEmpty)
        #expect(restored.tools.map(\.manifest) == original.tools.map(\.manifest))
        let workflow = try #require(restored.workflows.first)
        try workflow.validate()
        #expect(Set(workflow.agentIDs) == Set(restored.agents.map(\.id)))
        #expect(workflow.nodes.contains { $0.kind == .approval })
        #expect(workflow.edges.contains { $0.mapping == .findings })
    }

    @Test func editableYAMLWithIndentlessSequences() throws {
        let yaml = """
        # Synthetic fixture
        format: org.lifeos.control
        version: 1
        agents:
        - name: 'O''Brien'
          version: 1
          tags:
          - 备忘录
          - "yes"
          - 01122334-3322-4567-AFDE-110022334455
        workflows: []
        tools: [{"version":1}]
        runs: []
        artifacts: []
        """
        let data = try ControlExchange.decode(Data(yaml.utf8), as: .yaml)
        let string = String(decoding: data, as: UTF8.self)
        #expect(string.contains("O'Brien"))
        #expect(string.contains(#""tags":["备忘录","yes","01122334-3322-4567-AFDE-110022334455"]"#))
        #expect(ExchangeFormat(pathExtension: "yml") == .yaml)
        #expect(ExchangeFormat(pathExtension: "rtf") == nil)
    }

    @Test func yamlSequenceSpaceDoesNotConsumeTheFirstCombiningMark() throws {
        let mark = "\u{0301}start"
        let text = """
        format: org.lifeos.control
        version: 1
        agents:
        - version: 1
          tags:
          - \(mark)
        workflows: []
        tools: []
        runs: []
        artifacts: []
        """
        let data = try ControlExchange.decode(Data(text.utf8), as: .yaml)
        #expect(data.range(of: Data(mark.utf8)) != nil)
    }

    @Test func invalidEnvelopeOrSecretsNeverLeaveTheCodec() throws {
        for mutation in [
            (#""version":1"#, #""version":true"#), (#""version":1"#, #""version":1.0"#),
            (#""version":1"#, #""version":2"#), (#""version":1"#, #""version":1,"\u0076ersion":1"#),
            (#""version":1"#, #""version":1,"\u00e9":1,"e\u0301":2"#),
            (#""name":"=2+2""#, #""api-key":"synthetic""#), ("title", "PASS_word"), ("title", "accessToken"),
            ("title", "credential"), ("title", "privateKey"), ("title", "keychain"),
            ("title", "api\u{200d}key"), ("title", "ＡＰＩ＿ＫＥＹ"), ("title", "pass\u{304}word"),
            (#""charge":null"#, #""toolBindings":[{"version":1.0}]"#),
            (#""charge":null"#, #""toolBindings":[{"version":2}]"#),
            (#""charge":null"#, #""toolBindings":[{"manifest":"fixture"}]"#),
            (#""citations":[1,2]"#, #""record":{"schema":true}"#),
            ("org.lifeos.control", "org.example.other"), ("workflows", "flows"),
            ("1.2e-6", "1e999"), ("1.2e-6", "1e-400"), ("1.2e-6", "01.0"), ("1.2e-6", "NaN"), ("1.2e-6", "1,"),
            ("001", #"\u0000"#), ("001", #"\ud800"#)
        ] {
            let damaged = fixture.replacingOccurrences(of: mutation.0, with: mutation.1)
            #expect(throws: ExchangeError.self) { try encode(.markdown, text: damaged) }
        }
        let array = String(repeating: "[", count: 50) + "1" + String(repeating: "]", count: 50)
        let deep = fixture.replacingOccurrences(of: "4096", with: array)
        #expect(throws: ExchangeError.quota) { try encode(.json, text: deep) }
        #expect(throws: ExchangeError.quota) {
            try ControlExchange.decode(Data(count: ControlExchange.maximumFileBytes + 1), as: .csv)
        }
        #expect(throws: ExchangeError.malformed) { try ControlExchange.decode(Data([255]), as: .json) }
    }

    @Test func unsupportedYAMLAndForeignMarkdownAreRejected() throws {
        let yaml = String(decoding: try encode(.yaml), as: UTF8.self)
        for replacement in ["!other 1", "&key 1", "*key", "01", "1\nversion: 1", "1\n---\nversion: 1",
                            "1\n<<: {}", "1\nversion: |", "1\t", "1\nx:\n- id: one\n  id: two",
                            "1\nx: first\u{85}second", "1\nx: first\u{2028}second"] {
            let changed = yaml.replacingOccurrences(of: "\nversion: 1\n", with: "\nversion: \(replacement)\n")
            #expect(throws: ExchangeError.self) { try ControlExchange.decode(Data(changed.utf8), as: .yaml) }
        }
        let md = String(decoding: try encode(.markdown), as: UTF8.self)
        for broken in [md + "\n## agents\n", md + "\n![image](example.invalid)",
                       md.replacingOccurrences(of: "## tools", with: "## agents"),
                       md.replacingOccurrences(of: "## tools", with: "")] {
            #expect(throws: ExchangeError.self) { try ControlExchange.decode(Data(broken.utf8), as: .markdown) }
        }
        let windows = md.replacingOccurrences(of: "\n", with: "\r\n")
        let decoded = try ControlExchange.decode(Data(windows.utf8), as: .markdown)
        #expect(decoded == (try encode(.json)))
    }

    @Test func csvUsesExplicitPositionAndTypedSafeCells() throws {
        let csv = String(decoding: try encode(.csv), as: UTF8.self)
        #expect(csv.contains("\"\"\"=2+2\"\"\""))
        #expect(csv.contains(#""'-5.1""#))
        let lines = csv.components(separatedBy: "\r\n").filter { !$0.isEmpty }
        let shuffled = ([lines[0]] + lines.dropFirst().reversed()).joined(separator: "\n")
        let decoded = try ControlExchange.decode(Data(shuffled.utf8), as: .csv)
        #expect(decoded == (try encode(.json)))
        for bad in [csv + lines[1] + "\n", csv + "tools,0,extra,\"ok", csv + "runs,0,x,=1+1\n",
                    csv + "manifest,0,agents,[]\n", csv + "agents,1,x,5,more\n",
                    csv + "agents,0,forged, \"ambiguous\"\n", csv.replacingOccurrences(of: "\r\n", with: "\r"),
                    csv.replacingOccurrences(of: "agents,1,", with: "agents,3,")] {
            #expect(throws: ExchangeError.self) { try ControlExchange.decode(Data(bad.utf8), as: .csv) }
        }
    }

    @Test func zipMustBeOneBoundedRegularMemberWithMatchingHeadersAndCRC() throws {
        let data = try encode(.zip)
        #expect(data.prefix(4) == Data([0x50, 0x4b, 3, 4]))
        #expect(data[8] == 8)
        let central = data.count - 22 - 46 - "control.json".utf8.count
        let offsets = [0, 6, 14, 30, 45, central + 4 + 2, central + 41, central + 46, data.count - 12, data.count - 1]
        for index in offsets {
            var bad = data
            bad[index] ^= 0x10
            #expect(throws: ExchangeError.self) { try ControlExchange.decode(bad, as: .zip) }
        }
        var path = data
        for index in [30, central + 46] { path.replaceSubrange(index..<(index + 3), with: "../".utf8) }
        #expect(throws: ExchangeError.invalidArchive) { try ControlExchange.decode(path, as: .zip) }
        for count in [0, 30, 120, data.count - 1] {
            #expect(throws: ExchangeError.self) { try ControlExchange.decode(data.prefix(count), as: .zip) }
        }
        var oversized = data
        oversized[25] = 1
        #expect(throws: ExchangeError.quota) { try ControlExchange.decode(oversized, as: .zip) }
        var short = data
        for index in [22, central + 24] { short.replaceSubrange(index..<(index + 4), with: [1, 0, 0, 0]) }
        #expect(throws: ExchangeError.invalidArchive) { try ControlExchange.decode(short, as: .zip) }
    }
}
