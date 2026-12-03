import HPCCore
import SwiftUI

// The Capacity page: what each partition can start now, the GPU pools with
// the idle-GPU history beside them, every node on a map (or as a list) and
// the nodes that accept no work, with why. Each chart sits beside what it
// describes. The rules live in CapacityModel.swift.

struct CapacityDashboard: View, Equatable {
    let profile: ClusterProfile
    let snapshot: ClusterSnapshot
    let fleet: GPUFleet
    /// Not observed here: the history charts observe it themselves
    /// (`SessionHistoryChart`), so a new point re-renders only them.
    let session: ClusterSession
    let trendWindow: TrendWindow
    /// Whether each chart has a point in the window, which decides whether
    /// it gets a column of its own.
    let drawsIdleHistory: Bool
    let drawsUnavailableHistory: Bool
    @ObservedObject var dashboard: ClusterDashboardState
    /// Current and coming reservations (scheduling details), and whether
    /// that query is not answering.
    let reservations: [Reservation]
    let reservationsUnavailable: Bool
    /// Show the selected node in the inspector.
    var onOpenNode: () -> Void = {}

    init(
        profile: ClusterProfile,
        snapshot: ClusterSnapshot,
        fleet: GPUFleet,
        session: ClusterSession,
        trendWindow: TrendWindow,
        dashboard: ClusterDashboardState,
        reservations: [Reservation] = [],
        reservationsUnavailable: Bool = false,
        onOpenNode: @escaping () -> Void = {}
    ) {
        self.reservations = reservations
        self.reservationsUnavailable = reservationsUnavailable
        self.profile = profile
        self.snapshot = snapshot
        self.fleet = fleet
        self.session = session
        self.trendWindow = trendWindow
        let slice = TrendTimeline.cached(for: session.history).slice(trendWindow)
        drawsIdleHistory = slice.hasPoints(gpuIdleCount)
        drawsUnavailableHistory = slice.hasPoints { Double($0.unavailableGpuNodes) }
        _dashboard = ObservedObject(wrappedValue: dashboard)
        self.onOpenNode = onOpenNode
    }

    /// The snapshot's figures, not its times: a refresh that changed
    /// nothing on the cluster leaves the page (and its hundred cells) alone.
    nonisolated static func == (lhs: CapacityDashboard, rhs: CapacityDashboard) -> Bool {
        lhs.profile.id == rhs.profile.id && lhs.snapshot.hasSameFigures(as: rhs.snapshot) && lhs.fleet == rhs.fleet
            && lhs.trendWindow == rhs.trendWindow && lhs.drawsIdleHistory == rhs.drawsIdleHistory
            && lhs.drawsUnavailableHistory == rhs.drawsUnavailableHistory && lhs.session === rhs.session
            && lhs.reservations == rhs.reservations && lhs.reservationsUnavailable == rhs.reservationsUnavailable
    }

    var body: some View {
        let _ = RenderCounter.tick("CapacityDashboard")
        let busy = busyNodeSet(for: snapshot.jobs)
        let now = Date()
        let windows = ReservationSchedule.windows(reservations, now: now)
        let clusterNodes = Set(snapshot.nodes.map(\.node))
        // A window over every node marks none: its line already says
        // "all nodes", and a mark on every cell would tell nothing.
        let held = ReservationSchedule.windowsByNode(windows.filter { !ReservationSchedule.coversAllNodes($0, clusterNodes: clusterNodes) })
        let cells = snapshot.nodes.map { node in
            NodeCell(
                node: node,
                profile: profile,
                busyNodes: busy,
                reservation: held[node.node].map { windows in
                    windows.map { ReservationSchedule.line($0, now: now, clusterNodes: clusterNodes) }.joined(separator: "; ")
                }
            )
        }
        let rows = PartitionStartRow.rows(profile: profile, partitions: snapshot.partitions, nodes: snapshot.nodes)

        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.section) {
                CapacityStartSection(
                    rows: rows,
                    totals: ClusterTotals(nodes: snapshot.nodes).text,
                    reservationLines: windows.map { ReservationSchedule.line($0, now: now, clusterNodes: clusterNodes) },
                    reservationsUnavailable: reservationsUnavailable,
                    selection: partitionSelection
                )
                if !fleet.isEmpty {
                    CapacityGPUSection(fleet: fleet, session: session, window: trendWindow, drawsHistory: drawsIdleHistory)
                }
                CapacityNodeMapSection(
                    cells: cells,
                    filter: $dashboard.nodeMapFilter,
                    showsList: $dashboard.nodeListShown,
                    sort: $dashboard.nodeListSort,
                    selection: nodeSelection
                )
                CapacityUnavailableSection(
                    nodes: UnavailableNode.list(snapshot.nodes),
                    total: snapshot.nodes.count,
                    session: session,
                    window: trendWindow,
                    drawsHistory: drawsUnavailableHistory,
                    isExpanded: $dashboard.unavailableExpanded
                )
            }
            .padding(.horizontal, Spacing.pageMargin)
            .padding(.bottom, Spacing.pageMargin)
        }
    }

    /// Selecting a partition filters the node map to it; selecting it again
    /// clears the filter.
    private var partitionSelection: Binding<String?> {
        Binding(
            get: { dashboard.nodeMapFilter.partition },
            set: { dashboard.nodeMapFilter.partition = $0 }
        )
    }

    private var nodeSelection: Binding<String?> {
        Binding(
            get: { dashboard.selectedNodeName },
            set: { name in
                dashboard.selectedNodeName = name
                if name != nil {
                    onOpenNode()
                }
            }
        )
    }
}

// MARK: - Section title

/// A page section's title, with a caption beside it.
struct CapacitySectionTitle: View {
    let title: String
    var detail: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.item) {
            Text(title)
                .font(AppFont.sectionTitle)
                .accessibilityAddTraits(.isHeader)
            if let detail {
                Text(detail)
                    .font(AppFont.caption.monospacedDigit())
                    .foregroundStyle(AppColor.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
    }
}

struct CapacityWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private extension View {
    /// Reports the view's width into `width`, for layouts computed from it.
    func measuringWidth(_ width: Binding<CGFloat>) -> some View {
        background {
            GeometryReader { geometry in
                Color.clear.preference(key: CapacityWidthKey.self, value: geometry.size.width)
            }
        }
        .onPreferenceChange(CapacityWidthKey.self) { value in
            if abs(value - width.wrappedValue) >= 1 {
                width.wrappedValue = value
            }
        }
    }
}

// MARK: - What can start now

/// One row per partition: name (the default marked), state, maximum
/// walltime, idle GPUs per model with a meter, idle CPU cores, usable
/// nodes. Selecting a row filters the node map to that partition.
struct CapacityStartSection: View {
    /// Reservation lines shown before "and N more".
    static let reservationLimit = 3

    let rows: [PartitionStartRow]
    /// The cluster as a whole: CPU, memory and GPU shares allocated and
    /// the power drawn (`ClusterTotals`).
    var totals: String? = nil
    /// One line per current or coming reservation; or, while that query
    /// is not answering, the quiet line in their place.
    var reservationLines: [String] = []
    var reservationsUnavailable = false
    @Binding var selection: String?

    @State private var width: CGFloat = 0

    var body: some View {
        let _ = RenderCounter.tick("CapacityStartSection")
        let columns = CapacityStartColumn.visible(forWidth: width)
        let partitionWidth = CapacityStartColumn.partitionWidth(columns, totalWidth: width)
        VStack(alignment: .leading, spacing: Spacing.item) {
            CapacitySectionTitle(
                title: "What can start now",
                detail: selection.map { "node map shows \($0) only" }
            )
            if let totals {
                Text(totals)
                    .font(AppFont.caption.monospacedDigit())
                    .foregroundStyle(AppColor.textSecondary)
                    .help("The whole cluster, from every node's figures: the share of its CPUs, memory and GPUs allocated, and the power its nodes report drawing")
            }
            ForEach(Array(reservationLines.prefix(Self.reservationLimit).enumerated()), id: \.offset) { _, line in
                Label(line, systemImage: "calendar")
                    .font(AppFont.caption)
                    .foregroundStyle(AppColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .help("A Slurm reservation (scontrol show reservation): jobs outside it cannot use these nodes while it runs, and none starts that would run into a maintenance window")
            }
            if reservationLines.count > Self.reservationLimit {
                Text("and \(reservationLines.count - Self.reservationLimit) more")
                    .font(AppFont.caption)
                    .foregroundStyle(AppColor.textSecondary)
                    .help(reservationLines.dropFirst(Self.reservationLimit).joined(separator: "\n"))
            }
            if reservationsUnavailable {
                SchedulingUnavailableCaption(what: "Reservations")
            }
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: JobListColumn.spacing) {
                    ForEach(columns) { column in
                        Text(column.title)
                            .font(AppFont.caption)
                            .foregroundStyle(AppColor.textSecondary)
                            .lineLimit(1)
                            .frame(width: column == .partition ? partitionWidth : column.width, alignment: .leading)
                    }
                }
                .jobListRowWidth()
                .padding(.horizontal, JobListColumn.rowInset)
                .padding(.vertical, Spacing.iconToLabel)
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(AppColor.hairline)
                        .frame(height: 1)
                }
                ForEach(rows) { row in
                    CapacityStartRowView(
                        row: row,
                        columns: columns,
                        partitionWidth: partitionWidth,
                        isSelected: selection == row.name
                    ) {
                        withAnimation(AppMotion.selection) {
                            selection = selection == row.name ? nil : row.name
                        }
                    }
                    .equatable()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .measuringWidth($width)
        }
    }
}

private struct CapacityStartRowView: View, Equatable {
    let row: PartitionStartRow
    let columns: [CapacityStartColumn]
    let partitionWidth: CGFloat
    let isSelected: Bool
    let onSelect: () -> Void

    /// The action is left out: it selects the same partition whichever
    /// closure carries it.
    nonisolated static func == (lhs: CapacityStartRowView, rhs: CapacityStartRowView) -> Bool {
        lhs.row == rhs.row && lhs.columns == rhs.columns && lhs.partitionWidth == rhs.partitionWidth
            && lhs.isSelected == rhs.isSelected
    }

    @State private var isHovered = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let _ = RenderCounter.tick("CapacityStartRowView")
        // A button, so the keyboard reaches each row (Full Keyboard Access).
        Button(action: onSelect) {
            HStack(alignment: .firstTextBaseline, spacing: JobListColumn.spacing) {
                ForEach(columns) { column in
                    cell(column)
                        .frame(width: column == .partition ? partitionWidth : column.width, alignment: .leading)
                }
            }
            .jobListRowWidth()
            .padding(.horizontal, JobListColumn.rowInset)
            .padding(.vertical, Spacing.iconToLabel)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                        .fill(AppColor.selectionFill)
                } else if isHovered {
                    RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                        .fill(AppColor.hoverFill)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(isSelected ? "Show every node on the map again" : "Show only \(row.name)'s nodes on the map")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.name)
        .accessibilityValue(row.spokenSentence)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(named: isSelected ? "Show every node" : "Show only these nodes", onSelect)
    }

    @ViewBuilder
    private func cell(_ column: CapacityStartColumn) -> some View {
        switch column {
        case .partition:
            // The name wins over the Default tag: where both do not fit,
            // the tag gives way to its dot (same tooltip) before the name
            // is shortened.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Spacing.iconToLabel) {
                    partitionName.fixedSize()
                    if row.isDefault {
                        StatusCapsule(text: "Default", color: defaultColor, help: defaultHelp)
                    }
                }
                HStack(spacing: Spacing.iconToLabel) {
                    partitionName.fixedSize()
                    if row.isDefault {
                        defaultDot
                    }
                }
                HStack(spacing: Spacing.iconToLabel) {
                    partitionName
                    if row.isDefault {
                        defaultDot
                    }
                }
            }
        case .state:
            StatusDotLabel(text: row.health.pillText, color: row.health.tone.color)
                .help(row.health.help)
        case .walltime:
            VStack(alignment: .leading, spacing: Spacing.hairline) {
                Text(row.maxWalltime)
                    .font(AppFont.supporting.monospacedDigit())
                // What a job gets without --time.
                if let defaultWalltime = row.defaultWalltime {
                    Text("default \(defaultWalltime)")
                        .font(AppFont.caption.monospacedDigit())
                        .foregroundStyle(AppColor.textSecondary)
                        .help("A job submitted without --time gets \(defaultWalltime)")
                }
            }
        case .gpus:
            if row.gpuPools.isEmpty {
                Text(missingValuePlaceholder)
                    .font(AppFont.supporting)
                    .foregroundStyle(AppColor.textSecondary)
            } else {
                VStack(alignment: .leading, spacing: Spacing.tight) {
                    ForEach(row.gpuPools) { pool in
                        HStack(spacing: Spacing.iconToLabel) {
                            Text(pool.idleFigure)
                                .font(AppFont.supporting.monospacedDigit().weight(.medium))
                                .foregroundStyle(pool.idleTint.legibleText(in: colorScheme))
                            Text("of \(pool.total) \(pool.label)")
                                .font(AppFont.caption.monospacedDigit())
                                .foregroundStyle(AppColor.textSecondary)
                                .lineLimit(1)
                            GPUPoolMeter(pool: pool, height: MeterSize.row)
                                .frame(width: Self.meterWidth)
                        }
                        .help(pool.breakdownHelp)
                    }
                }
            }
        case .cores:
            Text(row.idleCores.map(groupedNumber) ?? missingValuePlaceholder)
                .font(AppFont.supporting.monospacedDigit())
        case .nodes:
            Text(row.nodesText)
                .font(AppFont.supporting.monospacedDigit())
                .foregroundStyle(row.usableNodes == 0 ? AppColor.textSecondary : AppColor.textPrimary)
        }
    }

    private var partitionName: some View {
        Text(row.name)
            .font(AppFont.bodyEmphasised)
            .lineLimit(1)
            .truncationMode(.middle)
    }

    private var defaultColor: Color {
        row.isDefaultTrap ? StatusTone.warning.color : AppColor.textSecondary
    }

    private var defaultHelp: String {
        row.isDefaultTrap
            ? "Slurm's default partition, but nothing here can start: a job submitted without --partition waits. Name a partition with --partition."
            : "Slurm's default partition: a job submitted without --partition goes here."
    }

    /// The Default tag where only its dot fits.
    private var defaultDot: some View {
        Circle()
            .fill(defaultColor)
            .frame(width: 6, height: 6)
            .help(defaultHelp)
            .accessibilityLabel("Default partition")
    }

    static let meterWidth: CGFloat = 40
}

// MARK: - GPU pools

/// Per GPU model one meter (in use, idle, stranded, unavailable with the
/// hatch) with its figures, and beside them the idle-GPU history on the tab
/// row's window. History points record idle GPUs for all models together.
struct CapacityGPUSection: View {
    let fleet: GPUFleet
    /// The chart observes it; this section does not.
    let session: ClusterSession
    let window: TrendWindow
    /// The chart has a point in the window: it gets a column of its own.
    let drawsHistory: Bool

    var body: some View {
        let _ = RenderCounter.tick("CapacityGPUSection")
        VStack(alignment: .leading, spacing: Spacing.item) {
            CapacitySectionTitle(title: "GPU pools", detail: GPUFleetSummary.summaryText(fleet))
            if drawsHistory {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: Spacing.section) {
                        pools
                            .frame(minWidth: 300, maxWidth: .infinity, alignment: .leading)
                        history
                            .frame(width: 320)
                    }
                    VStack(alignment: .leading, spacing: Spacing.groupLarge) {
                        pools
                        history
                    }
                }
            } else {
                // No points: no column for an empty chart. The meters take
                // the width and the caption goes under them, as on a narrow
                // page.
                VStack(alignment: .leading, spacing: Spacing.groupLarge) {
                    pools
                    history
                }
            }
        }
    }

    private var pools: some View {
        VStack(alignment: .leading, spacing: Spacing.group) {
            ForEach(fleet.pools) { pool in
                GPUPoolRow(pool: pool, showsHeader: true)
            }
            if fleet.hasUnknownAllocation {
                Text("Allocation unknown for \(pluralized(fleet.unknown, "GPU")): node details are missing from this snapshot, so they are not counted as idle.")
                    .font(AppFont.caption)
                    .foregroundStyle(AppColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var history: some View {
        SessionHistoryChart(session: session, window: window) { [window] slice in
            let series = slice.series(gpuIdleCount)
            return CaptionedTrendChart(
                series: series,
                color: AppColor.idle,
                isCount: true,
                caption: "Idle GPUs, all models · \(slice.coverageCaption(window, of: series))",
                captionLineLimit: 2,
                help: "Startable idle GPUs at each refresh; history points do not record the model, so the line counts every model together.",
                accessibilityLabel: "Idle GPU history"
            )
        }
    }
}

// MARK: - Node map

/// Every node as a cell, grouped by class and coloured by what it offers,
/// with the accent ring where one of my jobs runs; or the same nodes as a
/// sortable list. Hover a cell for its figures, click it for the inspector.
struct CapacityNodeMapSection: View {
    let cells: [NodeCell]
    @Binding var filter: NodeMapFilter
    @Binding var showsList: Bool
    @Binding var sort: NodeListSort
    @Binding var selection: String?

    /// The keyboard's cell: the arrow keys move it, Return shows it in the
    /// inspector. Drawn only while the map has keyboard focus.
    @State private var cursor: String?
    @FocusState private var mapFocused: Bool
    @State private var mapWidth: CGFloat = 0

    var body: some View {
        let _ = RenderCounter.tick("CapacityNodeMapSection")
        let shown = cells.filter(filter.matches)
        let unavailable = cells.filter { $0.state == .unavailable }.count
        VStack(alignment: .leading, spacing: Spacing.item) {
            CapacitySectionTitle(
                title: "Nodes",
                detail: "\(pluralized(cells.count, "node")) · \(groupedNumber(unavailable)) unavailable"
                    + (filter.isActive ? " · \(groupedNumber(shown.count)) shown" : "")
            )
            controls(classes: Set(cells.map(\.role)))
            if shown.isEmpty {
                Text(cells.isEmpty ? "No nodes in this snapshot." : "No node matches the filter.")
                    .font(AppFont.body)
                    .foregroundStyle(AppColor.textSecondary)
                    .padding(.vertical, Spacing.group)
            } else if showsList {
                CapacityNodeList(cells: shown, sort: $sort, selection: $selection)
            } else {
                let groups = NodeCell.groups(shown)
                VStack(alignment: .leading, spacing: Spacing.groupLarge) {
                    ForEach(groups, id: \.role) { group in
                        VStack(alignment: .leading, spacing: Spacing.iconToLabel) {
                            HStack(alignment: .firstTextBaseline, spacing: Spacing.iconToLabel) {
                                Text(NodeClass.title(for: group.role))
                                    .font(AppFont.bodyEmphasised)
                                Text(groupedNumber(group.cells.count))
                                    .font(AppFont.caption.monospacedDigit())
                                    .foregroundStyle(AppColor.textSecondary)
                            }
                            // One header per class, then its cells.
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("\(NodeClass.title(for: group.role)), \(pluralized(group.cells.count, "node"))")
                            .accessibilityAddTraits(.isHeader)
                            NodeCellGrid(cells: group.cells, selection: $selection, cursor: mapFocused ? cursor : nil) { id in
                                cursor = id
                            }
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel(NodeClass.title(for: group.role))
                    }
                    NodeMapLegend(cells: shown)
                }
                .measuringWidth($mapWidth)
                // The map is one stop for the keyboard: arrows move the
                // cursor cell (its ring is the focus ring), Return shows it.
                .focusable()
                .focused($mapFocused)
                .focusEffectDisabled()
                .onMoveCommand { direction in
                    cursor = NodeMapNavigation.move(
                        from: cursor ?? selection,
                        Self.direction(direction),
                        groups: groups.map { $0.cells.map(\.id) },
                        columns: NodeMapNavigation.columns(width: mapWidth, cellSize: NodeCellGrid.cellSize, spacing: Spacing.tight)
                    )
                }
                .onKeyPress(.return) {
                    guard let cursor else {
                        return .ignored
                    }
                    selection = cursor
                    return .handled
                }
                .onChange(of: mapFocused) {
                    if mapFocused, cursor == nil {
                        cursor = selection ?? groups.first?.cells.first?.id
                    }
                }
            }
        }
    }

    nonisolated static func direction(_ command: MoveCommandDirection) -> NodeMapNavigation.Direction {
        switch command {
        case .left: return .left
        case .right: return .right
        case .up: return .up
        case .down: return .down
        @unknown default: return .right
        }
    }

    /// The class switch, the name filter and Map / List. Where the row does
    /// not fit (AIRE's four classes at the minimum window, or beside the
    /// inspector) the classes become a pop-up, then Map / List icons.
    private func controls(classes: Set<PartitionRole>) -> some View {
        let present = NodeClass.displayOrder.filter(classes.contains)
        return ViewThatFits(in: .horizontal) {
            controlsRow(present: present, classesAsMenu: false, viewIconsOnly: false)
            controlsRow(present: present, classesAsMenu: true, viewIconsOnly: false)
            controlsRow(present: present, classesAsMenu: true, viewIconsOnly: true)
        }
    }

    private func controlsRow(present: [PartitionRole], classesAsMenu: Bool, viewIconsOnly: Bool) -> some View {
        HStack(spacing: Spacing.item) {
            if present.count > 1 {
                if classesAsMenu {
                    classPicker(present, allTitle: "All classes")
                        .pickerStyle(.menu)
                        .fixedSize()
                } else {
                    classPicker(present, allTitle: "All")
                        .pickerStyle(.segmented)
                        .fixedSize()
                }
            }
            TextField("Node name", text: $filter.name, prompt: Text("Filter nodes"))
                .textFieldStyle(.roundedBorder)
                .frame(width: 150)
                .onExitCommand {
                    filter.name = ""
                }
                .accessibilityLabel("Filter nodes by name")
            if let partition = filter.partition {
                Button {
                    filter.partition = nil
                } label: {
                    Label("\(partition) only", systemImage: "xmark.circle.fill")
                }
                .buttonStyle(.borderless)
                .help("Show every partition's nodes")
            }
            Spacer(minLength: 0)
            Group {
                if viewIconsOnly {
                    viewPicker.labelStyle(.iconOnly)
                } else {
                    viewPicker
                }
            }
            .fixedSize()
        }
    }

    private func classPicker(_ present: [PartitionRole], allTitle: String) -> some View {
        Picker("Class", selection: $filter.role) {
            Text(allTitle).tag(PartitionRole?.none)
            ForEach(present, id: \.self) { role in
                Text(NodeClass.shortTitle(for: role)).tag(PartitionRole?.some(role))
            }
        }
        .labelsHidden()
        .help("Show one class of nodes")
    }

    private var viewPicker: some View {
        Picker("View", selection: $showsList) {
            Label("Map", systemImage: "square.grid.3x3").tag(false)
            Label("List", systemImage: "list.bullet").tag(true)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .help("The nodes as a map or as a sortable list")
    }
}

/// The cells of one class.
private struct NodeCellGrid: View {
    let cells: [NodeCell]
    @Binding var selection: String?
    /// The keyboard's cell, while the map has focus.
    let cursor: String?
    let onClick: (String) -> Void

    static let cellSize: CGFloat = 20

    var body: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: Self.cellSize, maximum: Self.cellSize), spacing: Spacing.tight)],
            alignment: .leading,
            spacing: Spacing.tight
        ) {
            ForEach(cells) { cell in
                NodeCellView(cell: cell, isSelected: selection == cell.id, isCursor: cursor == cell.id)
                    .equatable()
                    .onTapGesture {
                        onClick(cell.id)
                        selection = cell.id
                    }
                    .accessibilityAction {
                        selection = cell.id
                    }
            }
        }
    }
}

/// One node: its fill says what it offers (idle green, partly used pale
/// cyan, full cyan, unavailable grey with a slash, unknown outlined); the
/// accent ring says one of my jobs runs there.
struct NodeCellView: View, Equatable {
    let cell: NodeCell
    var isSelected = false
    /// The keyboard's cell: the focus ring, in the accent colour.
    var isCursor = false
    /// Draws the occupancy mark whatever the system setting (renders).
    var forcesOccupancyMark = false

    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    /// What the cell draws, its tooltip and what VoiceOver hears, not the
    /// whole node: a node's load moves every refresh, its cell does not.
    nonisolated static func == (lhs: NodeCellView, rhs: NodeCellView) -> Bool {
        lhs.cell.drawsSame(as: rhs.cell) && lhs.isSelected == rhs.isSelected
            && lhs.isCursor == rhs.isCursor && lhs.forcesOccupancyMark == rhs.forcesOccupancyMark
    }

    var body: some View {
        let _ = RenderCounter.tick("NodeCellView")
        let shape = RoundedRectangle(cornerRadius: Radius.cell, style: .continuous)
        shape
            .fill(Self.fill(cell.state))
            .overlay {
                if cell.state == .unavailable {
                    HatchMark()
                        .stroke(Color.primary.opacity(Opacity.dimmed), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                } else if differentiateWithoutColor || forcesOccupancyMark, let mark = OccupancyMark(cell.state) {
                    mark
                }
            }
            .overlay {
                // Held by a current or coming reservation.
                if cell.reservation != nil {
                    ReservationCornerMark()
                        .fill(AppColor.textPrimary)
                        .clipShape(shape)
                }
            }
            .overlay {
                // The unknown cell's dashed outline is its mark: 3:1 or
                // better on the surface.
                shape.strokeBorder(
                    Color.primary.opacity(cell.state == .unknown ? Opacity.dimmed : Opacity.track),
                    style: StrokeStyle(lineWidth: 1, dash: cell.state == .unknown ? [2, 2] : [])
                )
            }
            .overlay {
                if cell.hasMyJob {
                    RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                        .strokeBorder(AppColor.yours, lineWidth: 2)
                        .padding(-Spacing.hairline)
                }
            }
            .overlay {
                if isCursor {
                    RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                        .padding(-Spacing.tight)
                } else if isSelected {
                    RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                        .strokeBorder(AppColor.textPrimary, lineWidth: 2)
                        .padding(-Spacing.tight)
                }
            }
            .frame(width: NodeCellGrid.cellSize, height: NodeCellGrid.cellSize)
            .contentShape(Rectangle())
            .help(cell.summary)
            .accessibilityElement(children: .ignore)
            // "gpu003, Partly used: …": the name once, then the state.
            .accessibilityLabel(cell.node.node)
            .accessibilityValue(cell.spokenValue)
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    /// The capacity roles: idle, in use (paler when partly), out of service.
    nonisolated static func fill(_ state: NodeCellState) -> Color {
        switch state {
        case .idle: return GPUSlotPalette.idle
        case .partlyUsed: return GPUSlotPalette.partlyUsed
        case .full: return GPUSlotPalette.allocated
        case .unavailable: return GPUSlotPalette.unavailable
        case .unknown: return GPUSlotPalette.unknown
        }
    }
}

/// The second cue, beside colour, for how much of a node is in use
/// (Differentiate Without Colour): an empty ring when idle, half a disc
/// when partly used, a full disc when full. Unavailable has its slash and
/// unknown its dashed outline already.
struct OccupancyMark: View {
    enum Kind: Equatable {
        case empty, half, full
    }

    let kind: Kind

    init?(_ state: NodeCellState) {
        guard let kind = Self.kind(for: state) else {
            return nil
        }
        self.kind = kind
    }

    nonisolated static func kind(for state: NodeCellState) -> Kind? {
        switch state {
        case .idle: return .empty
        case .partlyUsed: return .half
        case .full: return .full
        case .unavailable, .unknown: return nil
        }
    }

    var body: some View {
        let color = Color.primary.opacity(Opacity.dimmed)
        ZStack {
            switch kind {
            case .empty:
                Circle().strokeBorder(color, lineWidth: 1.5)
            case .half:
                Circle().strokeBorder(color, lineWidth: 1.5)
                HalfDisc().fill(color)
            case .full:
                Circle().fill(color)
            }
        }
        .frame(width: 8, height: 8)
        .accessibilityHidden(true)
    }
}

/// What the cell colours mean, with how many nodes each has, and the ring.
struct NodeMapLegend: View {
    let cells: [NodeCell]

    var body: some View {
        let counts = Dictionary(grouping: cells, by: \.state).mapValues(\.count)
        let shown = NodeCellState.allCases.filter { $0 != .unknown || (counts[$0] ?? 0) > 0 }
        let mine = cells.filter(\.hasMyJob).count
        let reserved = cells.filter { $0.reservation != nil }.count
        OverviewFlowLegend {
            ForEach(shown, id: \.self) { state in
                HStack(spacing: Spacing.tight) {
                    NodeCellView(cell: Self.sample(state))
                        .scaleEffect(0.5)
                        .frame(width: 10, height: 10)
                        .accessibilityHidden(true)
                    Text("\(state.title) \(groupedNumber(counts[state] ?? 0))")
                        .fixedSize()
                }
                .help(state.help)
            }
            if mine > 0 {
                HStack(spacing: Spacing.tight) {
                    RoundedRectangle(cornerRadius: Radius.cell, style: .continuous)
                        .strokeBorder(AppColor.yours, lineWidth: 1.5)
                        .frame(width: 10, height: 10)
                    Text("Your jobs \(groupedNumber(mine))")
                        .fixedSize()
                }
                .help("Nodes where one of your jobs runs")
            }
            if reserved > 0 {
                HStack(spacing: Spacing.tight) {
                    ReservationCornerMark()
                        .fill(AppColor.textSecondary)
                        .frame(width: 10, height: 10)
                        .overlay(RoundedRectangle(cornerRadius: Radius.cell, style: .continuous).strokeBorder(AppColor.textSecondary, lineWidth: 1))
                    Text("Reserved \(groupedNumber(reserved))")
                        .fixedSize()
                }
                .help("Nodes a current or coming reservation holds (a window over every node marks none: its line says so)")
            }
        }
        .font(AppFont.caption)
        .foregroundStyle(AppColor.textSecondary)
        // Read once: the sample cells say nothing, the counts are the value.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Node map legend")
        .accessibilityValue(Self.spokenValue(counts: counts, shown: shown, mine: mine) + (reserved > 0 ? ", \(pluralized(reserved, "node")) reserved" : ""))
    }

    nonisolated static func spokenValue(counts: [NodeCellState: Int], shown: [NodeCellState], mine: Int) -> String {
        var parts = shown.map { "\($0.title) \(groupedNumber(counts[$0] ?? 0))" }
        if mine > 0 {
            parts.append("your jobs on \(pluralized(mine, "node"))")
        }
        return parts.joined(separator: ", ")
    }

    private static func sample(_ state: NodeCellState) -> NodeCell {
        NodeCell(sampleState: state)
    }
}

extension NodeCell {
    /// A stand-in cell for the legend.
    init(sampleState: NodeCellState) {
        self.init(node: NodeSummary(node: "sample"), role: .cpu, state: sampleState, hasMyJob: false)
    }

    init(node: NodeSummary, role: PartitionRole, state: NodeCellState, hasMyJob: Bool) {
        self.node = node
        self.role = role
        self.state = state
        self.hasMyJob = hasMyJob
    }
}

/// A left-aligned row that wraps, for legends.
struct OverviewFlowLegend<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        LegendFlowLayout(spacing: Spacing.group, lineSpacing: Spacing.tight) {
            content
        }
    }
}

private struct LegendFlowLayout: Layout {
    var spacing: CGFloat
    var lineSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? .infinity
        let frames = arrange(maxWidth: maxWidth, subviews: subviews)
        return CGSize(width: frames.map(\.maxX).max() ?? 0, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (index, frame) in arrange(maxWidth: bounds.width, subviews: subviews).enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrange(maxWidth: CGFloat, subviews: Subviews) -> [CGRect] {
        var frames: [CGRect] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
        return frames
    }
}

// MARK: - Node list

/// The map's nodes as a table: a click on a column header sorts, a click on
/// a row shows the node in the inspector.
private struct CapacityNodeList: View {
    let cells: [NodeCell]
    @Binding var sort: NodeListSort
    @Binding var selection: String?

    /// The keyboard's row, as on the map: ↑ ↓ move it, Return shows it.
    @State private var cursor: String?
    @FocusState private var listFocused: Bool

    var body: some View {
        let _ = RenderCounter.tick("CapacityNodeList")
        let sorted = sort.sorted(cells)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: JobListColumn.spacing) {
                ForEach(NodeListColumn.allCases) { column in
                    Button {
                        withAnimation(AppMotion.selection) {
                            sort = sort.toggled(column)
                        }
                    } label: {
                        HStack(spacing: Spacing.tight) {
                            Text(column.title)
                            if sort.column == column {
                                Image(systemName: sort.ascending ? "chevron.up" : "chevron.down")
                                    .font(AppSymbol.control)
                            }
                        }
                        .font(AppFont.caption.weight(sort.column == column ? .semibold : .regular))
                        .foregroundStyle(sort.column == column ? AppColor.textPrimary : AppColor.textSecondary)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .frame(width: Self.width(column), alignment: .leading)
                }
                Spacer(minLength: 0)
            }
            .jobListRowWidth()
            .padding(.horizontal, JobListColumn.rowInset)
            .padding(.vertical, Spacing.iconToLabel)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(AppColor.hairline)
                    .frame(height: 1)
            }
            ForEach(sorted) { cell in
                CapacityNodeListRow(cell: cell, isSelected: selection == cell.id, isCursor: listFocused && cursor == cell.id)
                    .onTapGesture {
                        cursor = cell.id
                        selection = cell.id
                    }
            }
        }
        .focusable()
        .focused($listFocused)
        .focusEffectDisabled()
        .onMoveCommand { direction in
            let step: NodeMapNavigation.Direction? = direction == .up ? .up : (direction == .down ? .down : nil)
            if let step {
                cursor = NodeMapNavigation.move(from: cursor ?? selection, step, groups: [sorted.map(\.id)], columns: 1)
            }
        }
        .onKeyPress(.return) {
            guard let cursor else {
                return .ignored
            }
            selection = cursor
            return .handled
        }
        .onChange(of: listFocused) {
            if listFocused, cursor == nil {
                cursor = selection ?? sorted.first?.id
            }
        }
    }

    static func width(_ column: NodeListColumn) -> CGFloat {
        switch column {
        case .name: return 150
        case .nodeClass: return 92
        case .state: return 120
        case .gpus: return 92
        case .cpus: return 100
        case .memory: return 84
        }
    }
}

private struct CapacityNodeListRow: View {
    let cell: NodeCell
    let isSelected: Bool
    /// The keyboard's row while the list has focus: the focus ring.
    var isCursor = false

    @State private var isHovered = false

    var body: some View {
        let _ = RenderCounter.tick("CapacityNodeListRow")
        let node = cell.node
        HStack(spacing: JobListColumn.spacing) {
            HStack(spacing: Spacing.iconToLabel) {
                NodeCellView(cell: cell)
                    .scaleEffect(0.6)
                    .frame(width: 12, height: 12)
                Text(node.node)
                    .font(AppFont.identifier)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(width: CapacityNodeList.width(.name), alignment: .leading)
            Text(NodeClass.shortTitle(for: cell.role))
                .frame(width: CapacityNodeList.width(.nodeClass), alignment: .leading)
            Text(node.stateInfo.legendText)
                .lineLimit(1)
                .frame(width: CapacityNodeList.width(.state), alignment: .leading)
                .help(node.stateInfo.helpText)
            Text(node.gpuCount > 0 ? (node.knownGPUAllocated.map { "\(min($0, node.gpuCount)) of \(node.gpuCount)" } ?? "? of \(node.gpuCount)") : missingValuePlaceholder)
                .frame(width: CapacityNodeList.width(.gpus), alignment: .leading)
            Text(cpuText)
                .frame(width: CapacityNodeList.width(.cpus), alignment: .leading)
            Text(node.memoryMB.map { formatMemoryGB(Double($0) / 1024) } ?? missingValuePlaceholder)
                .frame(width: CapacityNodeList.width(.memory), alignment: .leading)
            Spacer(minLength: 0)
        }
        .jobListRowWidth()
        .font(AppFont.supporting.monospacedDigit())
        .foregroundStyle(AppColor.textPrimary)
        .padding(.horizontal, JobListColumn.rowInset)
        .padding(.vertical, Spacing.tight)
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                    .fill(AppColor.selectionFill)
            } else if isHovered {
                RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                    .fill(AppColor.hoverFill)
            }
        }
        .overlay {
            if isCursor {
                RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
            }
        }
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .help(cell.summary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(node.node)
        .accessibilityValue("\(NodeClass.shortTitle(for: cell.role)), \(cell.spokenValue)")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    private var cpuText: String {
        guard let total = cell.node.cpuTotal else {
            return missingValuePlaceholder
        }
        let idle = cell.node.cpuIdle ?? max(total - (cell.node.cpuAllocated ?? 0) - (cell.node.cpuOther ?? 0), 0)
        return "\(groupedNumber(idle)) of \(groupedNumber(total))"
    }
}

// MARK: - Unavailable nodes

/// The nodes that accept no work, each with Slurm's reason, in a
/// collapsible list; beside the count, the history of unavailable GPU
/// nodes (the only kind history points record).
struct CapacityUnavailableSection: View {
    let nodes: [UnavailableNode]
    let total: Int
    /// The chart observes it; this section does not.
    let session: ClusterSession
    let window: TrendWindow
    /// The chart has a point in the window: it gets a column of its own.
    let drawsHistory: Bool
    @Binding var isExpanded: Bool

    var body: some View {
        let _ = RenderCounter.tick("CapacityUnavailableSection")
        VStack(alignment: .leading, spacing: Spacing.item) {
            if drawsHistory {
                ViewThatFits(in: .horizontal) {
                    // The heading on the chart's top line, as the GPU
                    // section's pools are, not centred against it.
                    HStack(alignment: .top, spacing: Spacing.section) {
                        heading
                        Spacer(minLength: 0)
                        history
                            .frame(width: 320)
                    }
                    VStack(alignment: .leading, spacing: Spacing.item) {
                        heading
                        history
                    }
                }
            } else {
                // No points: the caption goes under the count, as on a
                // narrow page, instead of keeping a column for an empty chart.
                heading
                history
            }
            if isExpanded {
                if nodes.isEmpty {
                    Text("Every node accepts work.")
                        .font(AppFont.body)
                        .foregroundStyle(AppColor.textSecondary)
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(nodes) { node in
                            HStack(alignment: .firstTextBaseline, spacing: JobListColumn.spacing) {
                                Text(node.name)
                                    .font(AppFont.identifier)
                                    .frame(width: 150, alignment: .leading)
                                StatusDotLabel(text: node.state, color: AppColor.unavailable)
                                    .frame(width: 180, alignment: .leading)
                                Text(node.reason ?? "no reason given")
                                    .font(AppFont.supporting)
                                    .foregroundStyle(node.reason == nil ? AppColor.textSecondary : AppColor.textPrimary)
                                    .lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled)
                            }
                            .jobListRowWidth()
                            .padding(.horizontal, JobListColumn.rowInset)
                            .padding(.vertical, Spacing.tight)
                            .accessibilityElement(children: .combine)
                        }
                    }
                    .transition(.opacity)
                }
            }
        }
        .animation(AppMotion.disclosure, value: isExpanded)
    }

    private var heading: some View {
        Button {
            isExpanded.toggle()
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.item) {
                Image(systemName: "chevron.right")
                    .font(AppSymbol.control)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .foregroundStyle(AppColor.textSecondary)
                Text("Unavailable nodes")
                    .font(AppFont.sectionTitle)
                Text(groupedNumber(nodes.count))
                    .font(AppFont.figure)
                    .legibleForeground(nodes.isEmpty ? AppColor.textPrimary : StatusTone.unavailable.color)
                Text("of \(groupedNumber(total))")
                    .font(AppFont.caption.monospacedDigit())
                    .foregroundStyle(AppColor.textSecondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isExpanded ? "Hide the list" : "List each node that accepts no work, with Slurm's reason")
        .accessibilityAddTraits(.isHeader)
    }

    private var history: some View {
        SessionHistoryChart(session: session, window: window) { [window] slice in
            let series = slice.series { Double($0.unavailableGpuNodes) }
            return CaptionedTrendChart(
                series: series,
                color: StatusTone.unavailable.color,
                isCount: true,
                height: 64,
                caption: "Unavailable GPU nodes · \(slice.coverageCaption(window, of: series))",
                captionLineLimit: 2,
                help: "History points record unavailable GPU nodes only, so the line leaves other nodes out.",
                accessibilityLabel: "Unavailable GPU node history"
            )
        }
    }
}
