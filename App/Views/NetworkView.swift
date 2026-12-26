import LifeCore
import SwiftUI

/// The graph is an interactive projection of the same traversal used by the command layer.
struct NetworkView: View {
    let workspace: Workspace
    let session: OpenLibrary
    let root: Reference
    let record: Record
    @State private var direction = GraphQuery.Direction.either
    @State private var depth = 1
    @State private var paths = false
    @State private var kind: String?
    @State private var hops: [GraphHop] = []
    @State private var page: GraphPage?
    @State private var issue: String?
    @State private var loading = false
    @State private var generation = UUID()

    private var query: GraphQuery {
        let start = paths ? (workspace.pinnedSource ?? root) : root
        let target = paths && workspace.pinnedSource != nil ? root : nil
        return GraphQuery(start: start, target: target, direction: direction,
                          kinds: kind.map { Set([$0]) } ?? [], maxDepth: depth,
                          maxNodes: 500, edgeBudget: 2_000)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 15) {
                Text(tr("Connections")).font(.title2.bold())
                Button {
                    workspace.open(root, reason: tr("Open"), as: .library)
                } label: {
                    Label(record.fragment(root)?.quote ?? record.content.title, systemImage: Kind.symbol(record.kind))
                        .font(.headline).lineLimit(3)
                }.buttonStyle(.link)
                controls
                if let issue { InlineIssue(text: issue) }
                if !paths && !hops.isEmpty {
                    Neighborhood(workspace: workspace, root: root,
                                 neighbors: Array(hops.filter { $0.from.object == root.object }.prefix(5)))
                        .frame(height: 230)
                }
                if let page {
                    Text(fmt("Examined %lld relations · %lld locations reached", page.inspected, page.visited))
                        .font(.callout).foregroundStyle(.secondary)
                    Text(status(page)).font(.callout)
                    if page.depthBoundary > 0 {
                        Text(fmt("%lld locations reached the depth limit.", page.depthBoundary))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    if let path = page.path {
                        Text(tr("Path from Starting Point")).font(.headline)
                        hopList(path)
                    } else if !paths {
                        Text(tr("Distinct destinations")).font(.headline)
                        hopList(hops)
                    }
                    if let cursor = page.cursor, !loading {
                        Button(tr("Continue Exploration")) {
                            Task { await load(cursor: cursor) }
                        }
                    }
                }
                if loading { ProgressView().controlSize(.small) }
            }
            .padding(20).frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: query) { await reload() }
        .onChange(of: session.generation) { Task { await reload() } }
        .onChange(of: workspace.pinnedSource) { _, pinned in
            if pinned == nil || pinned == root { paths = false }
        }
        .onDisappear {
            generation = UUID()
            if let cursor = page?.cursor { Task { await session.store.cancelExploration(cursor) } }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 9) {
            Picker(tr("Direction"), selection: $direction) {
                Text(tr("Both")).tag(GraphQuery.Direction.either)
                Text(tr("Outgoing")).tag(GraphQuery.Direction.outgoing)
                Text(tr("Incoming")).tag(GraphQuery.Direction.incoming)
            }.pickerStyle(.segmented).labelsHidden()
            HStack {
                Picker(tr("Relation"), selection: $kind) {
                    Text(tr("All")).tag(String?.none)
                    ForEach(["cites", "supports", "contradicts", "dependsOn", "supersedes", "context", "mentions"],
                            id: \.self) { relation in
                        Text(Kind.predicate(relation)).tag(Optional(relation))
                    }
                }.labelsHidden()
                Stepper(fmt("Depth %lld", depth), value: $depth, in: 1...100)
            }
            if let start = workspace.pinnedSource, start != root {
                Toggle(tr("Find a path from the pinned item"), isOn: $paths)
            } else {
                Button(tr("Pin Starting Point")) { workspace.pinnedSource = root }
                    .disabled(workspace.pinnedSource == root)
            }
            HStack {
                Button(tr("Collect Reached Items")) {
                    workspace.collect((page?.path ?? hops).map(\.to))
                }
                .disabled(hops.isEmpty || paths && page?.path == nil)
                Button(tr("Add Relation…")) { workspace.prompt = Prompt(.relate(root, nil)) }
            }
        }.controlSize(.small)
    }

    private func hopList(_ edges: [GraphHop]) -> some View {
        LazyVStack(alignment: .leading, spacing: 12) {
            ForEach(Array(edges.enumerated()), id: \.offset) { index, hop in
                VStack(alignment: .leading, spacing: 5) {
                    Button {
                        workspace.open(hop.relation, reason: tr("Inspect Relation"), as: .library)
                    } label: {
                        Label(Kind.predicate(hop.edge.kind), systemImage: hop.reversed ? "arrow.left" : "arrow.right")
                    }
                    .buttonStyle(.link).font(.callout)
                    if hop.reversed {
                        Text(tr("Following this relation in reverse."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    ReferenceRow(workspace: workspace, ref: hop.to, reason: Kind.predicate(hop.edge.kind), index: index)
                }
                Divider()
            }
        }
    }

    private func status(_ page: GraphPage) -> String {
        switch page.status {
        case .found: tr("A path was found.")
        case .page, .deadline: tr("More results are available. Exploration is paused.")
        case .nodeLimit, .edgeLimit: tr("The exploration budget was reached. Some locations remain unchecked.")
        case .exhausted:
            paths ? tr("No path found within these limits.") : tr("No more results within these limits.")
        }
    }

    private func reload() async {
        let prior = page?.cursor
        generation = UUID()
        page = nil
        hops = []
        issue = nil
        if let prior { await session.store.cancelExploration(prior) }
        if !Task.isCancelled { await load(cursor: nil) }
    }

    private func load(cursor: UUID?) async {
        let token = generation
        let requested = query
        loading = true
        issue = nil
        defer { if generation == token { loading = false } }
        do {
            let result = try await session.store.explore(requested, cursor: cursor, limit: 30, milliseconds: 150)
            guard token == generation, requested == query, !Task.isCancelled else {
                if let cursor = result.cursor { await session.store.cancelExploration(cursor) }
                return
            }
            page = result
            hops += result.hops
        } catch is CancellationError { }
        catch { if generation == token { issue = userMessage(error) } }
    }
}

private struct Neighborhood: View {
    let workspace: Workspace
    let root: Reference
    let neighbors: [GraphHop]

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            ZStack {
                ForEach(Array(neighbors.enumerated()), id: \.offset) { index, hop in
                    let target = position(index, size: size)
                    Path { line in
                        line.move(to: center)
                        line.addLine(to: target)
                    }
                    .stroke(Color.secondary.opacity(0.6), style: StrokeStyle(lineWidth: 1.5))
                    NodeButton(workspace: workspace, reference: hop.to, root: false)
                        .position(target)
                }
                NodeButton(workspace: workspace, reference: root, root: true).position(center)
            }
        }
        .accessibilityHidden(true)
    }

    private func position(_ index: Int, size: CGSize) -> CGPoint {
        let angle = (Double(index) / Double(max(1, neighbors.count))) * 2 * Double.pi - Double.pi / 2
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        return CGPoint(x: center.x + cos(angle) * max(0, size.width / 2 - 51),
                       y: center.y + sin(angle) * (size.height / 2 - 24))
    }
}

private struct NodeButton: View {
    let workspace: Workspace
    let reference: Reference
    let root: Bool
    @State private var label: ReferenceLabel?

    var body: some View {
        Button {
            workspace.open(reference, reason: tr("Connections"), as: root ? .library : .connections)
        } label: {
            Text(label?.title ?? tr("Loading…"))
                .font(.caption.weight(.medium)).multilineTextAlignment(.center)
                .lineLimit(2).frame(width: 80, height: 29)
                .padding(6)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9)
                    .stroke(root ? Color.accentColor : Color.secondary, lineWidth: root ? 2 : 1))
        }
        .buttonStyle(.plain)
        .help(label?.title ?? "")
        .contextMenu { ReferenceActions(workspace: workspace, ref: reference) }
        .task(id: reference) { label = await workspace.label(for: reference) }
    }
}
