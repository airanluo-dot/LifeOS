import LifeCore
import LifeExtensions
import SwiftUI
import UniformTypeIdentifiers

private extension Capability {
    var title: String {
        switch self {
        case .importDocument: tr("Import approved JSON documents")
        case .render: tr("Display native fields")
        case .exportOriginal: tr("Export the original document")
        case .readSelection: tr("Read explicitly approved text")
        case .observeChanges: tr("Observe changes to approved records")
        }
    }
}

private enum ModuleOperation {
    case install(Data), enable, rollback, uninstall, document(ModuleImport)
}

private struct ModuleRequest {
    let manifest: ModuleManifest
    let operation: ModuleOperation

    var title: String {
        switch operation {
        case .install: tr("Install or upgrade")
        case .enable: tr("Enable")
        case .rollback: tr("Restore extension version")
        case .uninstall: tr("Uninstall")
        case .document: tr("Import")
        }
    }
}

struct ExtensionsSheet: View {
    @Environment(\.dismiss) private var dismiss
    let workspace: Workspace
    @State private var modules: [InstalledModule] = []
    @State private var pending: ModuleRequest?
    @State private var issue: String?
    @State private var loading = false
    @State private var space = Space.personal
    @State private var includeSelection = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(tr("Extensions")).font(.title2.bold())
            if let catalog = workspace.shelf.extensions {
                if let pending {
                    approval(pending, in: catalog)
                } else {
                    library(catalog)
                }
            } else {
                InlineIssue(text: workspace.shelf.extensionIssue ?? tr("Extension storage is unavailable."))
            }
            if let issue { InlineIssue(text: issue) }
            if pending == nil {
                HStack {
                    if loading { ProgressView().controlSize(.small) }
                    Spacer()
                    Button(tr("Done")) { dismiss() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .disabled(loading)
        .padding(22).frame(width: 555)
        .interactiveDismissDisabled(loading)
        .task(id: workspace.shelf.extensionGeneration) { await reload() }
    }

    private func library(_ catalog: ExtensionCatalog) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(tr("LifeOS reads declarative manifests. Extensions cannot run scripts or open the library directly."))
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Button(tr("Install Manifest…")) { Task { await chooseManifest() } }
                Spacer()
                SpacePicker(space: $space).fixedSize()
            }
            if !workspace.selection.isEmpty {
                Toggle(fmt("Link imported items to all %lld collected references", workspace.selection.count),
                       isOn: $includeSelection)
            }
            List(modules) { module in
                VStack(alignment: .leading, spacing: 9) {
                    HStack {
                        Label(module.manifest.name, systemImage: "puzzlepiece.extension")
                        Text(verbatim: "v\(module.manifest.version)").font(.caption.monospacedDigit())
                        Spacer()
                        if !module.enabled { Text(tr("Disabled")).foregroundStyle(.secondary) }
                    }
                    Text(verbatim: module.manifest.id).font(.callout).foregroundStyle(.secondary)
                    HStack {
                        if module.enabled && module.manifest.capabilities.contains(.importDocument) {
                            Button(tr("Import JSON…")) { Task { await chooseDocument(module, in: catalog) } }
                        }
                        if module.enabled {
                            Button(tr("Disable")) { Task { await disable(module, in: catalog) } }
                        } else {
                            Button(tr("Enable")) {
                                pending = ModuleRequest(manifest: module.manifest, operation: .enable)
                            }
                        }
                        if module.releases.count > 1 {
                            Menu(tr("Versions")) {
                                ForEach(module.releases, id: \.version) { release in
                                    Button("v\(release.version)") {
                                        pending = ModuleRequest(manifest: release, operation: .rollback)
                                    }.disabled(release.version == module.manifest.version)
                                }
                            }.fixedSize()
                        }
                        Button(tr("Uninstall…")) {
                            pending = ModuleRequest(manifest: module.manifest, operation: .uninstall)
                        }
                    }.controlSize(.small)
                }.padding(.vertical, 7)
            }
            .listStyle(.inset)
            .frame(height: 234)
            .overlay {
                if modules.isEmpty {
                    ContentUnavailableView(tr("No installed extensions"), systemImage: "puzzlepiece.extension")
                }
            }
        }
    }

    private func approval(_ request: ModuleRequest, in catalog: ExtensionCatalog) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: "\(request.manifest.name) · v\(request.manifest.version)").font(.headline)
            Text(verbatim: request.manifest.id).font(.callout).foregroundStyle(.secondary)
            switch request.operation {
            case .uninstall:
                Text(tr("This removes the extension and its grants. Records, original files and relationships are kept."))
            case .document(let preview):
                Text(preview.content.title).font(.headline)
                Text(preview.space.title).foregroundStyle(.secondary)
                ScrollView {
                    Text(verbatim: preview.content.text).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: 190)
                Text(fmt("Linked references · %lld", preview.content.links.count))
            default:
                Text(tr("Review the requested capabilities. Reading selected content still requires separate approval."))
                ForEach(request.manifest.capabilities.sorted(by: { $0.rawValue < $1.rawValue }), id: \.self) { item in
                    Label(item.title, systemImage: "circle")
                }
            }
            HStack {
                Spacer()
                Button(tr("Cancel")) { pending = nil; issue = nil }.keyboardShortcut(.cancelAction)
                Button(request.title) { Task { await approve(request, in: catalog) } }
            }
        }
    }

    private func reload() async {
        if let catalog = workspace.shelf.extensions { modules = await catalog.installed() }
    }

    private func chooseManifest() async {
        guard let url = await FilePanels.files(tr("Choose a module manifest."), types: [.json]).first else { return }
        issue = nil
        do {
            let bytes = try FileAccess.read(url, limit: 32_768)
            let declaration = try ModuleManifest.decode(bytes)
            pending = ModuleRequest(manifest: declaration, operation: .install(bytes))
        } catch { issue = userMessage(error) }
    }

    private func chooseDocument(_ module: InstalledModule, in catalog: ExtensionCatalog) async {
        guard let url = await FilePanels.files(tr("Choose a JSON document."), types: [.json]).first,
              let session = workspace.session else { return }
        issue = nil
        do {
            let bytes = try FileAccess.read(url, limit: 1_048_576)
            let links = includeSelection ? workspace.selection : []
            let preview = try await catalog.prepareImport(bytes, module: module.id, space: space, links: links,
                                                          in: session.store)
            pending = ModuleRequest(manifest: module.manifest, operation: .document(preview))
        } catch { issue = userMessage(error) }
    }

    private func disable(_ module: InstalledModule, in catalog: ExtensionCatalog) async {
        loading = true
        issue = nil
        defer { loading = false }
        do {
            try await catalog.disable(module.id)
            workspace.shelf.extensionGeneration &+= 1
        } catch { issue = userMessage(error) }
    }

    private func approve(_ request: ModuleRequest, in catalog: ExtensionCatalog) async {
        let manifest = request.manifest
        loading = true
        issue = nil
        defer { loading = false }
        do {
            switch request.operation {
            case .install(let bytes): try await catalog.install(bytes, approving: manifest.capabilities)
            case .enable: try await catalog.enable(manifest.id, approving: manifest.capabilities)
            case .uninstall: try await catalog.uninstall(manifest.id)
            case .rollback:
                try await catalog.rollback(manifest.id, to: manifest.version, approving: manifest.capabilities)
            case .document(let preview):
                guard let session = workspace.session else { throw WorkspaceError.missingLibrary }
                let record = try await catalog.commit(preview, to: session.store)
                session.changed()
                try await workspace.visit(record.ref, reason: tr("Import"), as: .library)
                dismiss()
            }
            pending = nil
            workspace.shelf.extensionGeneration &+= 1
        } catch { issue = userMessage(error) }
    }
}

struct ExtensionCard: View {
    let workspace: Workspace
    let record: Record
    let reference: Reference
    @State private var card: NativeCard?
    @State private var manifest: ModuleManifest?
    @State private var approvedRef: Reference?
    @State private var excerpt: Excerpt?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let card, !card.isFallback {
                ForEach(card.rows) { row in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: row.label).font(.headline)
                        Text(verbatim: row.value).textSelection(.enabled)
                        HStack {
                            Button(tr("Open")) { workspace.open(row.ref, reason: row.label) }
                            Button(tr("Add to Selection")) { workspace.collect([row.ref]) }
                                .disabled(workspace.selection.contains(row.ref))
                        }.controlSize(.small)
                    }
                    Divider()
                }
                if let manifest, manifest.capabilities.contains(.readSelection), reference.fragment != nil {
                    Button(tr("Check Extension Access…")) { approvedRef = reference }
                    if let excerpt {
                        Label(excerpt.text, systemImage: "checkmark.circle").font(.callout)
                    }
                }
                if manifest?.capabilities.contains(.exportOriginal) == true {
                    Button(tr("Export through Extension…")) { export() }
                }
            } else {
                Label(tr("Basic view · Original and links are preserved."), systemImage: "doc.text")
                    .font(.callout).foregroundStyle(.secondary)
                Text(verbatim: record.content.text).textSelection(.enabled)
                ForEach(record.content.fragments) { part in
                    ReferenceRow(workspace: workspace, ref: record.ref(part.id), reason: tr("Excerpt"))
                }
            }
        }
        .task(id: workspace.shelf.extensionGeneration) {
            excerpt = nil
            guard let catalog = workspace.shelf.extensions else { return }
            card = await catalog.render(record)
            let modules = await catalog.installed()
            manifest = modules.first { $0.id == record.content.fields["module.id"] && $0.enabled }?.manifest
        }
        .confirmationDialog(tr("Let the extension read this excerpt once?"),
                            isPresented: Binding(get: { approvedRef != nil }, set: { if !$0 { approvedRef = nil } }),
                            presenting: approvedRef) { ref in
            Button(tr("Approve Once")) { check(ref) }
        } message: { _ in
            Text(manifest?.name ?? tr("Extension"))
        }
    }

    private func check(_ ref: Reference) {
        guard let catalog = workspace.shelf.extensions, let store = workspace.session?.store, let manifest else { return }
        workspace.run(tr("Checking access…")) { _ in
            excerpt = try await catalog.invoke(module: manifest.id, reference: ref, approved: [ref], in: store)
        }
    }

    private func export() {
        guard let catalog = workspace.shelf.extensions, let store = workspace.session?.store else { return }
        workspace.run(tr("Reading original…")) { _ in
            let content = try await catalog.exportOriginal(record, from: store)
            try await FilePanels.export(content, name: record.originalName + ".json")
        }
    }
}
