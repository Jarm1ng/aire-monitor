import HPCCore
import SwiftUI

// Go to… (⌘K): one field that finds a job on any cluster (by name or id),
// a node, a partition, a storage space or a page ("calder capacity"),
// grouped and keyboard-driven. Return goes there, selects the item and
// shows it in the inspector where the page has one. It only reads what the
// app already holds; ⌘F stays each page's own filter.

// MARK: - Items

/// Where a result leads.
enum GoToDestination: Hashable {
    case overview
    case page(ClusterID, DashboardTab)
    case job(ClusterID, String)
    case node(ClusterID, String)
    case partition(ClusterID, String)
    case storage(ClusterID, String)
}

struct GoToItem: Identifiable, Equatable {
    enum Kind: Int, CaseIterable, Comparable {
        case page
        case job
        case node
        case partition
        case storage

        var groupTitle: String {
            switch self {
            case .page: return "Pages"
            case .job: return "Jobs"
            case .node: return "Nodes"
            case .partition: return "Partitions"
            case .storage: return "Storage"
            }
        }

        var systemImage: String {
            switch self {
            case .page: return "square.grid.2x2"
            case .job: return "list.bullet.rectangle"
            case .node: return "server.rack"
            case .partition: return "square.split.2x2"
            case .storage: return "internaldrive"
            }
        }

        static func < (lhs: Kind, rhs: Kind) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    let kind: Kind
    let destination: GoToDestination
    let title: String
    let detail: String
    /// The cluster it belongs to (its badge); nil for the overview.
    let cluster: ClusterProfile?
    /// What a query matches, folded: the title, an id, the cluster's name,
    /// the page's name.
    let keys: [String]

    var id: GoToDestination { destination }
}

/// Everything Go to… can find, from the sessions' current snapshots.
enum GoToIndex {
    struct Cluster {
        let profile: ClusterProfile
        let jobs: [Job]
        let nodes: [NodeSummary]
        let partitions: [PartitionSummary]
        let storage: [StorageSummary]
    }

    static func items(clusters: [Cluster]) -> [GoToItem] {
        var items = [GoToItem(
            kind: .page,
            destination: .overview,
            title: "Overview",
            detail: "Every cluster",
            cluster: nil,
            keys: GoToSearch.fold(["overview", "home"])
        )]
        for cluster in clusters {
            let profile = cluster.profile
            let name = profile.displayName
            for tab in DashboardTab.allCases {
                items.append(GoToItem(
                    kind: .page,
                    destination: .page(profile.id, tab),
                    title: "\(name) \(tab.title)",
                    detail: "Page",
                    cluster: profile,
                    keys: GoToSearch.fold([name, tab.title])
                ))
            }
            for row in JobRow.rows(for: cluster.jobs, profile: profile) {
                let job = row.job
                items.append(GoToItem(
                    kind: .job,
                    destination: .job(profile.id, job.jobId),
                    title: job.name.isEmpty ? "Job \(job.displayJobID)" : job.name,
                    detail: "\(job.displayJobID) · \(row.statusText) · \(name)",
                    cluster: profile,
                    keys: GoToSearch.fold([job.name, job.jobId, job.displayJobID, name])
                ))
            }
            for node in cluster.nodes {
                items.append(GoToItem(
                    kind: .node,
                    destination: .node(profile.id, node.node),
                    title: node.node,
                    detail: "\(name) · \(node.partitions.joined(separator: ", ")) · \(nodeWord(node, on: profile))",
                    cluster: profile,
                    keys: GoToSearch.fold([node.node, name])
                ))
            }
            for partition in cluster.partitions {
                let partitionName = partition.partition.trimmingCharacters(in: CharacterSet(charactersIn: "*"))
                guard !partitionName.isEmpty else {
                    continue
                }
                items.append(GoToItem(
                    kind: .partition,
                    destination: .partition(profile.id, partitionName),
                    title: partitionName,
                    detail: "\(name) · partition",
                    cluster: profile,
                    keys: GoToSearch.fold([partitionName, name])
                ))
            }
            for space in cluster.storage {
                items.append(GoToItem(
                    kind: .storage,
                    destination: .storage(profile.id, space.label),
                    title: space.label,
                    detail: "\(name) · \(space.path)",
                    cluster: profile,
                    keys: GoToSearch.fold([space.label, space.path, name])
                ))
            }
        }
        // Partitions and nodes repeat across a snapshot's rows only by
        // accident; keep each destination once.
        var seen = Set<GoToDestination>()
        return items.filter { seen.insert($0.destination).inserted }
    }

    /// The map's word for the node ("Partly used", "Unavailable"), as the
    /// node inspector's header has it, never Slurm's ("mix", "drain").
    static func nodeWord(_ node: NodeSummary, on profile: ClusterProfile) -> String {
        NodeCellState(node: node, role: NodeClass.role(of: node, on: profile)).title
    }

    @MainActor
    static func items(model: AppModel) -> [GoToItem] {
        items(clusters: model.sessions.map { session in
            let snapshot = session.isEnabled ? session.snapshot : nil
            return Cluster(
                profile: session.profile,
                jobs: snapshot?.jobs ?? [],
                nodes: snapshot?.nodes ?? [],
                partitions: snapshot?.partitions ?? [],
                storage: snapshot?.sortedStorage ?? []
            )
        })
    }
}

// MARK: - Search

/// Every word of the query must match one of an item's keys: the whole
/// key, its start, the start of a word inside it ("llm" in "train-llm"),
/// or anywhere, scored in that order. Groups come in the order of their
/// best result, each holding at most `perGroup`.
enum GoToSearch {
    struct Group: Equatable, Identifiable {
        let kind: GoToItem.Kind
        let items: [GoToItem]

        var id: GoToItem.Kind { kind }
    }

    static let perGroup = 6

    static func results(_ query: String, in items: [GoToItem], perGroup: Int = perGroup) -> [Group] {
        let tokens = fold([query]).first?.split(whereSeparator: \.isWhitespace).map(String.init) ?? []
        guard !tokens.isEmpty else {
            return []
        }
        var scored: [(item: GoToItem, score: Int, order: Int)] = []
        for (order, item) in items.enumerated() {
            if let score = score(item, tokens: tokens) {
                scored.append((item, score, order))
            }
        }
        var groups: [(kind: GoToItem.Kind, best: Int, items: [GoToItem])] = []
        for kind in GoToItem.Kind.allCases {
            let members = scored
                .filter { $0.item.kind == kind }
                .sorted { $0.score != $1.score ? $0.score > $1.score : $0.order < $1.order }
            guard let best = members.first?.score else {
                continue
            }
            groups.append((kind, best, Array(members.prefix(perGroup).map(\.item))))
        }
        return groups
            .sorted { $0.best != $1.best ? $0.best > $1.best : $0.kind < $1.kind }
            .map { Group(kind: $0.kind, items: $0.items) }
    }

    /// nil when some word matches no key.
    static func score(_ item: GoToItem, tokens: [String]) -> Int? {
        var total = 0
        for token in tokens {
            var best = 0
            for key in item.keys {
                best = max(best, score(token, in: key))
            }
            guard best > 0 else {
                return nil
            }
            total += best
        }
        return total
    }

    static func score(_ token: String, in key: String) -> Int {
        if key == token {
            return 100
        }
        if key.hasPrefix(token) {
            return 60
        }
        let words = key.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        if words.contains(where: { $0.hasPrefix(token) }) {
            return 40
        }
        return key.contains(token) ? 20 : 0
    }

    /// Lower-cased, without accents, for matching.
    static func fold(_ strings: [String]) -> [String] {
        strings
            .map { $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX")).lowercased() }
            .filter { !$0.isEmpty }
    }
}

// MARK: - Going there

@MainActor
extension AppModel {
    /// Goes to a Go to… result: the page, with the item selected and, for
    /// a job or a node, shown in the inspector.
    func go(to destination: GoToDestination) {
        switch destination {
        case .overview:
            selection = .overview
        case .page(let id, let tab):
            selectCluster(id, tab: tab)
        case .job(let id, let jobID):
            selectJob(jobID, on: id)
        case .node(let id, let name):
            guard let session = session(for: id) else {
                return
            }
            session.dashboard.selectedNodeName = name
            selectCluster(id, tab: .capacity)
            inspector.isPresented = true
        case .partition(let id, let name):
            guard let session = session(for: id) else {
                return
            }
            session.dashboard.nodeMapFilter.partition = name
            selectCluster(id, tab: .capacity)
        case .storage(let id, _):
            selectCluster(id, tab: .storage)
        }
    }
}

/// Whether Go to… is open: the toolbar's field opens it, and so does ⌘K
/// (Go > Go to…) from anywhere in the app.
@MainActor
final class GoToPresentation: ObservableObject {
    @Published var isPresented = false
}

// MARK: - Views

/// The toolbar's Go to… field: it looks like a search field and opens the
/// panel, whose field takes the typing.
struct GoToButton: View {
    let model: AppModel
    @ObservedObject var goTo: GoToPresentation

    var body: some View {
        Button {
            goTo.isPresented.toggle()
        } label: {
            // No Spacer: in a toolbar item SwiftUI turns one into a
            // flexible space and the item disappears.
            HStack(spacing: Spacing.iconToLabel) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(AppColor.textSecondary)
                Text("Go to…")
                    .foregroundStyle(AppColor.textSecondary)
                Text("⌘K")
                    .font(AppFont.caption)
                    .foregroundStyle(AppColor.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .frame(width: 150)
        }
        .help("Go to a job, node, partition, storage space or page (⌘K)")
        .accessibilityLabel("Go to")
        .popover(isPresented: $goTo.isPresented, arrowEdge: .bottom) {
            GoToPanel(model: model) {
                goTo.isPresented = false
            }
        }
    }
}

/// The panel: the field, then the results grouped. ↑ and ↓ move, Return
/// goes, Esc closes.
struct GoToPanel: View {
    let model: AppModel
    let close: () -> Void

    @State private var query: String
    @State private var selection: GoToDestination?
    @FocusState private var fieldFocused: Bool

    /// `query`: what the field starts with (renders).
    init(model: AppModel, query: String = "", close: @escaping () -> Void) {
        self.model = model
        self.close = close
        _query = State(initialValue: query)
    }

    var body: some View {
        let groups = GoToSearch.results(query, in: GoToIndex.items(model: model))
        let order = groups.flatMap(\.items).map(\.destination)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Spacing.item) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(AppColor.textSecondary)
                TextField("A job, node, partition, storage space or page", text: $query)
                    .textFieldStyle(.plain)
                    .font(AppFont.body)
                    .focused($fieldFocused)
                    .onSubmit {
                        go(selection ?? order.first)
                    }
                    .onKeyPress(.downArrow) {
                        selection = GoToNavigation.moved(selection, by: 1, in: order)
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        selection = GoToNavigation.moved(selection, by: -1, in: order)
                        return .handled
                    }
            }
            .padding(Spacing.group)
            Divider()
            if groups.isEmpty {
                Text(query.trimmingCharacters(in: .whitespaces).isEmpty
                    ? "Type a job's name or id, a node, a partition, a storage space, or a cluster and a page (\"calder capacity\")."
                    : "Nothing matches “\(query)”.")
                    .font(AppFont.supporting)
                    .foregroundStyle(AppColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(Spacing.group)
            } else {
                results(groups)
            }
        }
        .frame(width: 440)
        .onAppear {
            fieldFocused = true
        }
        .onChange(of: order) { _, newOrder in
            if !(selection.map(newOrder.contains) ?? false) {
                selection = newOrder.first
            }
        }
    }

    private func results(_ groups: [GoToSearch.Group]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(groups) { group in
                        Text(group.kind.groupTitle)
                            .font(AppFont.caption.weight(.semibold))
                            .foregroundStyle(AppColor.textSecondary)
                            .padding(.horizontal, Spacing.group)
                            .padding(.top, Spacing.item)
                            .padding(.bottom, Spacing.tight)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(group.items) { item in
                            GoToRow(item: item, isSelected: item.destination == (selection ?? groups.first?.items.first?.destination)) {
                                go(item.destination)
                            }
                            .id(item.destination)
                        }
                    }
                }
                .padding(.bottom, Spacing.item)
            }
            .frame(maxHeight: 380)
            .onChange(of: selection) { _, newValue in
                if let newValue {
                    proxy.scrollTo(newValue)
                }
            }
        }
    }

    private func go(_ destination: GoToDestination?) {
        guard let destination else {
            return
        }
        close()
        model.go(to: destination)
    }
}

/// ↑ and ↓ through the results in their order, stopping at the ends.
enum GoToNavigation {
    static func moved(_ selection: GoToDestination?, by step: Int, in order: [GoToDestination]) -> GoToDestination? {
        guard !order.isEmpty else {
            return nil
        }
        guard let selection, let index = order.firstIndex(of: selection) else {
            return step > 0 ? order.first : order.last
        }
        return order[min(max(index + step, 0), order.count - 1)]
    }
}

private struct GoToRow: View {
    let item: GoToItem
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Spacing.item) {
                if let cluster = item.cluster {
                    ClusterBadge(profile: cluster, size: 16)
                } else {
                    Image(systemName: item.kind.systemImage)
                        .foregroundStyle(AppColor.textSecondary)
                        .frame(width: 16)
                }
                VStack(alignment: .leading, spacing: Spacing.hairline) {
                    Text(item.title)
                        .font(AppFont.body)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(item.detail)
                        .font(AppFont.caption)
                        .foregroundStyle(AppColor.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Spacing.item)
            .padding(.vertical, Spacing.tight)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                        .fill(AppColor.selectionFill)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, Spacing.tight)
        .accessibilityLabel("\(item.title), \(item.kind.groupTitle.lowercased())")
        .accessibilityValue(item.detail)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}
