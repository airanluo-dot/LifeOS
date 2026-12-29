import Foundation
import LifeAgent
import LifeCore
import LifeExtensions
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

extension Sample {
    struct Lines: Decodable {
        let index: Int
        let matches: [String]
        let truncated: Bool
    }

    func validateOutputs(_ run: SavedRun, in library: Library) async throws {
        let pins = run.value.inputs
        guard pins.count == 2, pins[0].fragment != nil, pins[1].fragment != nil, pins[0] != pins[1],
              pins[0].object == pins[1].object, pins[0].revision == pins[1].revision,
              let result = run.value.steps.first(where: { $0.kind == .tool })?.output
        else { throw Check.selection }
        let raw = try await library.read(result)
        let rows = try JSONDecoder().decode(Lines.self, from: Data(raw.content.text.utf8))
        guard raw.content.links == [pins[0]], rows.index == 1, !rows.truncated,
              rows.matches == ["17:31 [访花] 蜂类接触花药。", "17:36 [访花] 蝇类停在花心。"]
        else { throw Check.projection }

        let reports = run.value.steps.filter { $0.kind == .agent }
        guard reports.count == pins.count else { throw Check.citations }
        for (step, source) in zip(reports, pins) {
            guard let reportRef = step.output, step.sources == [source] else { throw Check.citations }
            let report = try await library.read(reportRef)
            guard report.content.links == [source], !report.content.fragments.isEmpty,
                  report.content.fields["facts"] == "unverified",
                  !report.content.text.contains(limits), !report.content.text.contains("SYN-LANTERN-17"),
                  !report.content.text.contains(source == pins[0] ? "06:13" : "17:31")
            else { throw Check.citations }
            for fragment in report.content.fragments {
                let cited = try FindingIndex.sources(for: report.ref(fragment.id), in: report)
                guard cited == [source], try Reference(url: source.url) == source else { throw Check.citations }
            }
        }
    }

    func verify(_ saved: SavedRun, in store: ControlStore) async throws -> ControlBundle {
        let run = saved.value
        try await validateOutputs(saved, in: store.library)
        guard run.state == .completed, run.receipts.count == 5,
              run.spend.toolCalls == 1, run.spend.modelCalls == 0,
              run.receipts.allSatisfy({ !$0.external && $0.state == .completed }),
              run.steps.allSatisfy({ $0.state == .completed && $0.attempt == 1 }),
              let savedSelection = run.steps.last?.output else { throw Check.receipts }
        let selection = try await store.library.read(savedSelection)
        guard selection.kind == "selection", selection.content.links == run.inputs else { throw Check.selection }
        let pin = run.inputs[0]
        let whole = Reference(library: pin.library, object: pin.object, revision: pin.revision)
        let source = try await store.library.read(whole)
        let fragments = source.content.fragments
        let catalog = ExtensionCatalog()
        guard await catalog.render(source).isFallback, source.kind == kind,
              source.content.original == digest(article), source.content.fields["module.sha256"] == digest(manifest),
              fragments.map(\.quote) == [dawn, dusk, limits],
              run.inputs == [source.ref(fragments[1].id), source.ref(fragments[0].id)]
        else { throw Check.projection }
        return try await store.bundle(for: saved.ref, includeOutputs: true)
    }
}

@main
enum FieldNotesHost {
    static let usage = """
    fieldnotes-host demo NEW_DIRECTORY --approve-synthetic --accept-gate|--reject-gate
    fieldnotes-host verify DIRECTORY --read-synthetic
    """

    static func main() async {
        _ = umask(0o077)
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            if args == ["--help"] { print(usage); return }
            guard args.count >= 2 else { throw Check.usage }
            let root = URL(fileURLWithPath: args[1], isDirectory: true)
            let database = root.appendingPathComponent("FieldNotes.sqlite")
            let zip = root.appendingPathComponent("Review.zip")
            if args[0] == "demo" {
                guard args.count == 4, args[2] == "--approve-synthetic",
                      ["--accept-gate", "--reject-gate"].contains(args[3]) else { throw Check.usage }
                let sample = try Sample()
                guard mkdir(root.path, 0o700) == 0 else { throw Check.directory }
                let accept = args[3] == "--accept-gate"
                let saved = try await sample.review(in: database, acceptGate: accept)
                if accept {
                    let store = ControlStore(library: try Library(inspecting: database))
                    let bundle = try await sample.verify(saved, in: store)
                    let data = try bundle.encoded(as: .zip)
                    guard try ControlBundle.decode(data, as: .zip) == bundle else { throw Check.archive }
                    try data.write(to: zip, options: .withoutOverwriting)
                }
                print("state=\(saved.value.state.rawValue) receipts=\(saved.value.receipts.count) " +
                      "toolCalls=\(saved.value.spend.toolCalls) modelCalls=\(saved.value.spend.modelCalls)")
            } else if args[0] == "verify", args.count == 3, args[2] == "--read-synthetic" {
                let sample = try Sample()
                let bytes = try Sample.readFile(zip, limit: Int(ControlExchange.maximumFileBytes))
                let archive = try ControlBundle.decode(bytes, as: .zip)
                let restored = root.appendingPathComponent("Restored.sqlite")
                let store = ControlStore(library: try Library(inspecting: restored))
                let runs = try await store.runs(limit: 2)
                guard runs.count == 1, let saved = runs.first,
                      try await sample.verify(saved, in: store) == archive else { throw Check.archive }
                print("restored=equivalent citations=verified selection=dusk,dawn")
            } else {
                throw Check.usage
            }
        } catch {
            let code = (error as? Check)?.rawValue ?? (error as? ControlFailure)?.rawValue
                ?? (error as? ToolboxError)?.rawValue ?? (error as? LibraryError)?.rawValue
                ?? (error as? ExchangeError)?.rawValue ?? "failed"
            FileHandle.standardError.write(Data(((code == "usage" ? usage : code) + "\n").utf8))
            exit(1)
        }
    }
}
