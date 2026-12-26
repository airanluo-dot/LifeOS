import LifeCore
import SwiftUI

struct SaveQuerySheet: View {
    let workspace: Workspace
    let search: SavedSearch
    @State private var title = ""

    var body: some View {
        ActionSheetBody(tr("Save Search"), enabled: !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
            try await workspace.write(search.bookmark(title: title), reason: tr("Save Search"), destination: .bookmarks)
        } content: {
            TextField(tr("Bookmark title"), text: $title)
            Text(verbatim: search.query)
            if let kind = search.kind { LabeledContent(tr("Type"), value: Kind.name(kind)) }
            Text(tr("This bookmark saves only the query. Collect a snapshot to preserve exact versions. Access requires separate approval."))
                .font(.callout).foregroundStyle(.secondary)
        }
    }
}

struct SavedSearchView: View {
    let workspace: Workspace
    let session: OpenLibrary
    let record: Record
    @State private var snapshot: QuerySnapshot?
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let definition = try? SavedSearch(bookmark: record) {
                Label(definition.query, systemImage: "magnifyingglass").textSelection(.enabled)
                if let kind = definition.kind { LabeledContent(tr("Type"), value: Kind.name(kind)) }
                Button(tr("Reopen Search")) {
                    workspace.changeDestination(.library)
                    workspace.context.kind = definition.kind
                    workspace.context.search = definition.query
                }
                if let snapshot {
                    if snapshot.hasMore {
                        Label(tr("Only the first 64 matches are shown. Reopen the search to narrow it or choose items."),
                              systemImage: "info.circle")
                    } else if snapshot.results.isEmpty {
                        Text(tr("No results")).foregroundStyle(.secondary)
                    } else {
                        Button(fmt("Collect %lld fixed results", snapshot.results.count)) {
                            do {
                                workspace.context.basket.combine(try snapshot.frozen().items, using: .union)
                            } catch { issue = userMessage(error) }
                        }
                        Text(tr("Excluded items stay excluded. Review the collection before handoff."))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    ForEach(snapshot.results, id: \.ref) { item in
                        ReferenceRow(workspace: workspace, ref: item.ref, reason: tr("Search Results"))
                    }
                } else if issue == nil { ProgressView() }
            }
            if let issue { InlineIssue(text: issue) }
        }.task(id: session.generation) {
            snapshot = nil
            issue = nil
            do {
                let frozen = try await session.store.evaluate(SavedSearch(bookmark: record), as: .owner)
                if !Task.isCancelled { snapshot = frozen }
            } catch is CancellationError { }
            catch { issue = userMessage(error) }
        }
    }
}
