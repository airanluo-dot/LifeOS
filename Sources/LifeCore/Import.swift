import Foundation

public struct ImportItem: Sendable {
    public let content: Content
    public let kind: String
    public let space: Space
    public let data: Data
    public let id: UUID
    public var change: Change { .create(id: id, kind: kind, space: space, content: content) }

    public init(name: String, data: Data, transcript: String? = nil, space: Space = .personal) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\\"),
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw LibraryError.malformed }
        guard data.count <= 256 * 1024 * 1024 else { throw LibraryError.tooLarge }
        let ext = (name as NSString).pathExtension.lowercased()
        let kind: String
        switch ext {
        case "m4a", "mp3", "aac", "aif", "aiff", "wav", "caf", "flac", "ogg": kind = "audio"
        case "mov", "mp4", "m4v", "webm", "avi", "mkv": kind = "video"
        case "png", "gif", "heif", "heic", "jpeg", "jpg", "tiff", "webp": kind = "image"
        case "pdf": kind = "pdf"
        case "md", "markdown", "txt", "json", "jsonl", "yaml", "yml", "csv", "xml", "html", "htm",
             "ics", "vcf", "vcard", "vtt", "srt", "tsv", "swift": kind = "text"
        default: kind = "file"
        }
        var c = Content(title: name, fields: ["filename": name, "adapter": "lifeos.raw/1"], original: digest(data))
        if kind == "text" {
            if data.count <= 4 * 1024 * 1024, let text = String(validating: data, as: UTF8.self) {
                c.text = text
                c.fields["extraction"] = "utf-8"
                c = OpenFormats.annotate(c, fileExtension: ext)
            } else { c.fields["extraction"] = "originalOnly" }
        }
        if let transcript {
            guard kind == "audio" || kind == "video" else { throw LibraryError.invalidAnchor }
            c.fragments = try Self.cues(transcript)
            c.text = c.fragments.map(\.quote).joined(separator: "\n")
            c.payload = Data(transcript.utf8)
            c.fields["transcript"] = "lifeos.cues/1"
        }
        self.content = c
        self.kind = kind
        self.data = data
        self.space = space
        self.id = UUID()
    }

    public static func cues(_ text: String) throws -> [Fragment] {
        guard text.utf8.count <= 4 * 1024 * 1024 else { throw LibraryError.tooLarge }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var result = [Fragment]()
        let lines = normalized.components(separatedBy: "\n").split { $0.trimmingCharacters(in: .whitespaces).isEmpty }
        for (i, block) in lines.enumerated() {
            var group = Array(block)
            if i == 0, group[0].trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}")).hasPrefix("WEBVTT") {
                group.removeFirst()
                if !group.contains(where: { $0.contains("-->") }) { continue }
            }
            guard !group.isEmpty else { continue }
            if !group[0].contains("-->") { group.removeFirst() }
            guard let line = group.first, group.count >= 2 else { throw LibraryError.malformed }
            let times = line.components(separatedBy: "-->")
            guard times.count == 2, let endToken = times[1].split(whereSeparator: \.isWhitespace).first else {
                throw LibraryError.malformed
            }
            let start = try milliseconds(times[0].trimmingCharacters(in: .whitespaces))
            let end = try milliseconds(String(endToken))
            let quote = group.dropFirst().joined(separator: "\n")
            guard end > start, !quote.isEmpty, !quote.contains("-->") else { throw LibraryError.malformed }
            result.append(Fragment(quote: quote, anchor: .media(startMS: start, endMS: end, track: "main")))
        }
        guard !result.isEmpty, result.count <= 10_000 else { throw LibraryError.malformed }
        return result
    }

    private static func milliseconds(_ token: String) throws -> Int {
        let pieces = token.replacingOccurrences(of: ",", with: ".").split(separator: ".", omittingEmptySubsequences: false)
        guard pieces.count == 2, pieces[1].count == 3, pieces[1].allSatisfy(\.isNumber),
            let ms = Int(pieces[1]) else { throw LibraryError.malformed }
        let clock = pieces[0].split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(clock.count), clock.allSatisfy({ $0.allSatisfy(\.isNumber) && !$0.isEmpty }),
            let second = Int(clock[clock.count - 1]), second < 60,
            let minute = Int(clock[clock.count - 2]), minute < 60,
            let hour = Int(clock.count == 3 ? String(clock[0]) : "0"), hour < 100_000
        else { throw LibraryError.malformed }
        return (((hour * 60) + minute) * 60 + second) * 1000 + ms
    }
}

public enum SampleLibrary {
    @discardableResult
    public static func populate(_ library: Library) async throws -> [Record] {
        guard try await library.changes(after: 0, limit: 1).isEmpty else { throw LibraryError.conflict }
        func resource(_ name: String, _ ext: String) throws -> Data {
            guard let url = Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Fixtures")
            else { throw LibraryError.offline }
            return try Data(contentsOf: url)
        }
        let audio = try ImportItem(name: "课程讨论.m4a", data: resource("trial", "m4a"),
            transcript: String(decoding: resource("trial", "srt"), as: UTF8.self), space: .study)
        let pdf = try ImportItem(name: "学习计划.pdf", data: resource("plan", "pdf"), space: .study)
        var recording = audio.content, document = pdf.content
        recording.occurredMS = 1_782_864_000_000
        recording.timeZone = "Asia/Shanghai"
        document.occurredMS = 1_782_867_600_000
        document.timeZone = "Asia/Shanghai"
        let region = Fragment(quote: "周三晚复习",
            anchor: .pdf(page: 2, x: 0.09, y: 0.76, width: 0.28, height: 0.065, rotation: 0))
        document.fragments = [region]
        let claim = UUID(), claimVersion = UUID(), audioVersion = UUID(), pdfVersion = UUID()
        let source = Reference(library: library.id, object: claim, revision: claimVersion)
        let clip = Reference(library: library.id, object: audio.id, revision: audioVersion,
                             fragment: recording.fragments[1].id)
        let page = Reference(library: library.id, object: pdf.id, revision: pdfVersion, fragment: region.id)
        return try await library.commit([
            .insert(id: audio.id, revision: audioVersion, kind: "audio", space: .study, content: recording),
            .insert(id: pdf.id, revision: pdfVersion, kind: "pdf", space: .study, content: document),
            .create(kind: "plan", content: Content(title: "本周学习安排", text: "整理课堂问题，复习笔记。")),
            .create(kind: "note", space: .restricted, content: Content(title: "私人备注", text: "个人安排，不参与复核。")),
            .insert(id: claim, revision: claimVersion, kind: "claim", space: .study, content: Content(
                title: "周三的复习决定", text: "我决定每周三晚长期复习", fields: ["origin": "user", "scope": "学习计划"])),
            .create(kind: "relation", space: .study, content: Content(title: "引用课程讨论",
                edge: Edge(from: source, to: clip, kind: "cites"))),
            .create(kind: "relation", space: .study, content: Content(title: "引用学习计划",
                edge: Edge(from: source, to: page, kind: "cites")))
        ], originals: [audio.data, pdf.data], reason: "Install isolated synthetic study example")
    }
}
