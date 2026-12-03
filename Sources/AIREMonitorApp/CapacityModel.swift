import Foundation
import HPCCore

// The rules behind the Capacity page: what each partition can start now,
// what each node offers (its cell on the node map), how the map is
// filtered and the node list sorted, and which nodes accept no work and
// why. Pure values and functions, unit-tested; the views only lay them out.

// MARK: - Node classes

/// The group a node is drawn in on the node map: GPU first (the scarce pool
/// people come for), then CPU, high memory, teaching, other.
enum NodeClass {
    static let displayOrder: [PartitionRole] = [.gpu, .cpu, .highMemory, .teaching, .other]

    /// 1. GPU when the node has GPUs or sits in a partition the profile calls
    ///    GPU (a drained GPU node can report no GPUs but still belongs there);
    /// 2. otherwise the most specialised role the profile gives any of its
    ///    partitions — high-memory, then teaching, then CPU — because a node
    ///    in both a general and a specialist partition is distinct for the
    ///    specialist reason, and this keeps the result independent of the
    ///    order Slurm lists partitions in;
    /// 3. otherwise (partitions the profile does not know) CPU when it has
    ///    CPUs, else Other, so a new partition is never invisible.
    static func role(of node: NodeSummary, on profile: ClusterProfile) -> PartitionRole {
        let hinted = Set(node.partitions.compactMap { profile.role(forPartition: $0) })
        if node.gpuCount > 0 || hinted.contains(.gpu) {
            return .gpu
        }
        for role in [PartitionRole.highMemory, .teaching, .cpu, .other] where hinted.contains(role) {
            return role
        }
        return (node.cpuTotal ?? 0) > 0 ? .cpu : .other
    }

    /// "GPU nodes", "High-memory nodes".
    static func title(for role: PartitionRole) -> String {
        switch role {
        case .gpu: return "GPU nodes"
        case .cpu: return "CPU nodes"
        case .highMemory: return "High-memory nodes"
        case .teaching: return "Teaching nodes"
        case .other: return "Other nodes"
        }
    }

    /// "GPU", "high memory": the class filter's words.
    static func shortTitle(for role: PartitionRole) -> String {
        switch role {
        case .gpu: return "GPU"
        case .cpu: return "CPU"
        case .highMemory: return "High memory"
        case .teaching: return "Teaching"
        case .other: return "Other"
        }
    }
}

// MARK: - What can start now

/// One partition as "what can start now" reads it: whether it accepts
/// work, how long a job may run, and the idle GPUs (per model), idle CPU
/// cores and usable nodes behind it.
struct PartitionStartRow: Identifiable, Equatable {
    let name: String
    let role: PartitionRole
    let isDefault: Bool
    /// Slurm's default partition, but nothing there can start: a job
    /// submitted without `--partition` waits.
    let isDefaultTrap: Bool
    let health: PartitionHealth
    /// "2 days", "no limit", or the placeholder.
    let maxWalltime: String
    /// What a job gets without --time ("1 h"), when sinfo says and it is
    /// not the maximum itself.
    var defaultWalltime: String? = nil
    /// The partition's GPUs per model, as every pool is counted (idle means
    /// startable: on an available node with CPUs free).
    let gpuPools: [GPUPool]
    /// Idle cores on the partition's nodes that accept work; nil when no
    /// node reports CPU figures.
    let idleCores: Int?
    let usableNodes: Int
    let totalNodes: Int

    var id: String { name }

    /// One row per partition in the profile's order (unknown partitions
    /// after, GPU before CPU). Node figures come from the nodes listing the
    /// partition, so a node in two partitions counts in both rows; without
    /// node details the counts fall back to sinfo's rows.
    static func rows(profile: ClusterProfile, partitions: [PartitionSummary], nodes: [NodeSummary]) -> [PartitionStartRow] {
        let groups = Dictionary(grouping: partitions, by: \.partition)
            .map { PartitionGroup(name: $0.key, rows: $0.value, profile: profile) }
            .sorted(by: PartitionGroup.displayOrder)
        return groups.map { group in
            let members = nodes.filter { $0.partitions.contains(group.name) }
            let usable: Int
            let total: Int
            if members.isEmpty {
                switch group.health {
                case .up:
                    usable = group.totalNodes
                    total = group.totalNodes
                case let .degraded(usableNodes, totalNodes):
                    usable = usableNodes
                    total = totalNodes
                case .noUsableNodes(let totalNodes):
                    usable = 0
                    total = totalNodes
                case .down:
                    usable = 0
                    total = group.totalNodes
                }
            } else {
                total = members.count
                usable = group.health.acceptsWork ? members.filter { $0.stateInfo.isAvailable }.count : 0
            }
            let available = members.filter { $0.stateInfo.isAvailable }
            let reporting = available.filter { $0.cpuTotal != nil }
            let idleCores: Int? = reporting.isEmpty ? nil : reporting.reduce(0) { sum, node in
                sum + (node.cpuIdle ?? max((node.cpuTotal ?? 0) - (node.cpuAllocated ?? 0) - (node.cpuOther ?? 0), 0))
            }
            return PartitionStartRow(
                name: group.name,
                role: group.role,
                isDefault: group.isDefault,
                isDefaultTrap: group.isDefaultWithoutUsableNodes,
                health: group.health,
                maxWalltime: group.timeLimit.map(formatSlurmTimeLimit) ?? missingValuePlaceholder,
                defaultWalltime: Self.defaultWalltime(group.defaultTime, maximum: group.timeLimit),
                gpuPools: GPUFleet(nodes: members).pools,
                idleCores: idleCores,
                usableNodes: usable,
                totalNodes: total
            )
        }
    }

    /// "5 of 7": the usable nodes against all of the partition's.
    var nodesText: String {
        "\(groupedNumber(usableNodes)) of \(groupedNumber(totalNodes))"
    }

    /// The default time in words, or nil when unknown or equal to the
    /// maximum (then it says nothing the maximum does not).
    static func defaultWalltime(_ raw: String?, maximum: String?) -> String? {
        guard let raw, !raw.trimmingCharacters(in: .whitespaces).isEmpty else {
            return nil
        }
        let text = formatSlurmTimeLimit(raw)
        guard text != missingValuePlaceholder, text != maximum.map(formatSlurmTimeLimit) else {
            return nil
        }
        return text
    }

    /// The row as one sentence for VoiceOver (its name is the label):
    /// "default partition, up, jobs run up to 2 days, 0 of 56 H200 GPUs
    /// idle, 368 idle cores, 5 of 7 nodes usable".
    var spokenSentence: String {
        var parts: [String] = []
        if isDefault {
            parts.append(isDefaultTrap ? "default partition, but nothing here can start" : "default partition")
        }
        parts.append(health.pillText.prefix(1).lowercased() + health.pillText.dropFirst())
        if maxWalltime != missingValuePlaceholder {
            parts.append(maxWalltime == "no limit" ? "no time limit" : "jobs run up to \(maxWalltime)")
        }
        if let defaultWalltime {
            parts.append("\(defaultWalltime) without --time")
        }
        for pool in gpuPools {
            parts.append(pool.idleIsUnknown ? pool.idleSpokenSummary : "\(pool.idle) of \(pool.total) \(pool.label) GPUs idle")
        }
        if let idleCores {
            parts.append("\(groupedNumber(idleCores)) idle cores")
        }
        parts.append("\(nodesText) nodes usable")
        return parts.joined(separator: ", ")
    }
}

/// The columns of "What can start now" and how wide each is. The partition
/// column takes the room the others leave; when narrow, the maximum
/// walltime goes first, then the idle CPU cores. Partition, state, idle
/// GPUs and usable nodes always stay.
enum CapacityStartColumn: String, CaseIterable, Identifiable {
    case partition
    case state
    case walltime
    case gpus
    case cores
    case nodes

    var id: String { rawValue }

    var title: String {
        switch self {
        case .partition: return "Partition"
        case .state: return "State"
        case .walltime: return "Max walltime"
        case .gpus: return "Idle GPUs"
        case .cores: return "Idle cores"
        case .nodes: return "Usable nodes"
        }
    }

    /// The narrowest each column gets (the partition column's minimum).
    var width: CGFloat {
        switch self {
        case .partition: return 120
        case .state: return 104
        case .walltime: return 84
        case .gpus: return 156
        case .cores: return 84
        case .nodes: return 84
        }
    }

    static let dropOrder: [CapacityStartColumn] = [.walltime, .cores]

    static func visible(forWidth width: CGFloat) -> [CapacityStartColumn] {
        var columns = allCases
        for candidate in dropOrder where requiredWidth(columns) > width {
            columns.removeAll { $0 == candidate }
        }
        return columns
    }

    static func requiredWidth(_ columns: [CapacityStartColumn]) -> CGFloat {
        columns.reduce(0) { $0 + $1.width } + CGFloat(max(columns.count - 1, 0)) * JobListColumn.spacing + 2 * JobListColumn.rowInset
    }

    /// The partition column's width: what the fixed columns leave.
    static func partitionWidth(_ columns: [CapacityStartColumn], totalWidth: CGFloat) -> CGFloat {
        let fixed = columns.filter { $0 != .partition }.reduce(0) { $0 + $1.width }
        let gaps = CGFloat(max(columns.count - 1, 0)) * JobListColumn.spacing
        return max(totalWidth - fixed - gaps - 2 * JobListColumn.rowInset, CapacityStartColumn.partition.width)
    }
}

// MARK: - Node cells

/// What a node offers a new job, for its cell on the node map and the node
/// list: idle, partly used, full, out of service, or unknown. GPU nodes are
/// judged by their GPUs (a node whose CPUs are all taken is full even with
/// a GPU idle: nothing can start there), every other node by its CPUs.
enum NodeCellState: Int, CaseIterable, Equatable, Sendable {
    case idle
    case partlyUsed
    case full
    case unavailable
    case unknown

    init(node: NodeSummary, role: PartitionRole) {
        guard node.stateInfo.isAvailable else {
            self = .unavailable
            return
        }
        if role == .gpu, node.gpuCount > 0 {
            switch GPUNodeCategory(node: node) {
            case .allIdle: self = .idle
            case .partlyUsed: self = .partlyUsed
            case .full: self = .full
            case .unavailable: self = .unavailable
            case .unknown: self = .unknown
            }
            return
        }
        if let total = node.cpuTotal, total > 0 {
            let idle = node.cpuIdle ?? max(total - (node.cpuAllocated ?? 0) - (node.cpuOther ?? 0), 0)
            if idle >= total {
                self = .idle
            } else if idle <= 0 {
                self = .full
            } else {
                self = .partlyUsed
            }
            return
        }
        // No CPU figures: Slurm's own word for the node.
        switch node.stateInfo.base {
        case .idle, .planned: self = .idle
        case .mixed: self = .partlyUsed
        case .allocated, .completing: self = .full
        default: self = .unknown
        }
    }

    var title: String {
        switch self {
        case .idle: return "Idle"
        case .partlyUsed: return "Partly used"
        case .full: return "Full"
        case .unavailable: return "Unavailable"
        case .unknown: return "Unknown"
        }
    }

    var help: String {
        switch self {
        case .idle: return "Nothing allocated: a job can start here now"
        case .partlyUsed: return "Partly allocated: a smaller job can still start"
        case .full: return "Nothing can start: every GPU or CPU is taken"
        case .unavailable: return "Accepts no work: drained, down, reserved or not responding"
        case .unknown: return "No allocation in this snapshot (node details missing)"
        }
    }
}

/// One node on the map: its class, what it offers, and whether one of my
/// jobs runs there (the accent ring).
struct NodeCell: Identifiable, Equatable {
    let node: NodeSummary
    let role: PartitionRole
    let state: NodeCellState
    let hasMyJob: Bool
    /// The current or coming reservations that hold it, as their lines
    /// ("Maintenance 14 Oct 08:00 to 18:00 · all nodes"); nil when none.
    var reservation: String? = nil

    var id: String { node.node }

    init(node: NodeSummary, profile: ClusterProfile, busyNodes: Set<String>, reservation: String? = nil) {
        self.node = node
        role = NodeClass.role(of: node, on: profile)
        state = NodeCellState(node: node, role: role)
        hasMyJob = busyNodes.contains(node.node)
        self.reservation = reservation
    }

    /// The same cell, tooltip and spoken value: the figures `summary` and
    /// `spokenValue` are made of, compared as they are (cheaper than the
    /// texts), and not the node's load, which moves every refresh.
    func drawsSame(as other: NodeCell) -> Bool {
        node.node == other.node.node && state == other.state && hasMyJob == other.hasMyJob && role == other.role
            && reservation == other.reservation
            && node.state == other.node.state && node.gres == other.node.gres && node.gpuCount == other.node.gpuCount
            && node.knownGPUAllocated == other.node.knownGPUAllocated && node.cpuTotal == other.node.cpuTotal
            && node.cpuIdle == other.node.cpuIdle && node.cpuAllocated == other.node.cpuAllocated
            && node.cpuOther == other.node.cpuOther && node.memoryMB == other.node.memoryMB
    }

    /// "gpu003 · 2 of 3 L40S in use · 8 of 24 CPUs idle · 754 GiB · Mixed",
    /// the cell's tooltip.
    var summary: String {
        var parts = [node.node] + figureParts
        parts.append(node.stateInfo.legendText)
        if hasMyJob {
            parts.append("your job runs here")
        }
        if let reservation {
            parts.append("reserved: \(reservation)")
        }
        return parts.joined(separator: " · ")
    }

    /// The cell for VoiceOver after its name (the label): the map's word,
    /// then what it offers — "Partly used: 2 of 3 L40S in use, 8 of 24
    /// CPUs idle, 754 GiB, Slurm's state Mixed; one of your jobs runs here".
    var spokenValue: String {
        let parts = figureParts + ["Slurm's state \(node.stateInfo.legendText)"]
        var sentence = "\(state.title): " + parts.joined(separator: ", ")
        if hasMyJob {
            sentence += "; one of your jobs runs here"
        }
        if let reservation {
            sentence += "; reserved: \(reservation)"
        }
        return sentence
    }

    private var figureParts: [String] {
        var parts: [String] = []
        if node.gpuCount > 0 {
            let model = slurmGPUModelDisplayName(from: node.gres) ?? "GPU"
            if let allocated = node.knownGPUAllocated {
                parts.append("\(min(allocated, node.gpuCount)) of \(node.gpuCount) \(model) in use")
            } else {
                parts.append("\(node.gpuCount) \(model), allocation unknown")
            }
        }
        if let total = node.cpuTotal {
            let idle = node.cpuIdle ?? max(total - (node.cpuAllocated ?? 0) - (node.cpuOther ?? 0), 0)
            parts.append("\(groupedNumber(idle)) of \(groupedNumber(total)) CPUs idle")
        }
        if let memory = node.memoryMB {
            parts.append(formatMemoryGB(Double(memory) / 1024))
        }
        return parts
    }

    /// Cells grouped by class in display order, each group in natural name
    /// order (node9 before node10).
    static func groups(_ cells: [NodeCell]) -> [(role: PartitionRole, cells: [NodeCell])] {
        let sorted = cells.sorted { $0.node.node.localizedStandardCompare($1.node.node) == .orderedAscending }
        let byRole = Dictionary(grouping: sorted, by: \.role)
        return NodeClass.displayOrder.compactMap { role in
            guard let members = byRole[role], !members.isEmpty else {
                return nil
            }
            return (role, members)
        }
    }
}

// MARK: - Node map filter

/// The node map's filters: a class, a name (every word must appear), and
/// the partition picked in "What can start now".
struct NodeMapFilter: Equatable {
    var role: PartitionRole?
    var name = ""
    var partition: String?

    func matches(_ cell: NodeCell) -> Bool {
        if let role, cell.role != role {
            return false
        }
        if let partition, !cell.node.partitions.contains(partition) {
            return false
        }
        let words = name.split(whereSeparator: { $0.isWhitespace }).map { $0.lowercased() }
        let nodeName = cell.node.node.lowercased()
        return words.allSatisfy { nodeName.contains($0) }
    }

    var isActive: Bool {
        role != nil || partition != nil || !name.trimmingCharacters(in: .whitespaces).isEmpty
    }
}

// MARK: - Node list

/// The node list's columns ("as list"), each sortable.
enum NodeListColumn: String, CaseIterable, Identifiable {
    case name
    case nodeClass
    case state
    case gpus
    case cpus
    case memory

    var id: String { rawValue }

    var title: String {
        switch self {
        case .name: return "Node"
        case .nodeClass: return "Class"
        case .state: return "State"
        case .gpus: return "GPUs in use"
        case .cpus: return "CPUs idle"
        case .memory: return "Memory"
        }
    }
}

struct NodeListSort: Equatable {
    var column: NodeListColumn
    var ascending: Bool

    static let `default` = NodeListSort(column: .name, ascending: true)

    func toggled(_ clicked: NodeListColumn) -> NodeListSort {
        clicked == column ? NodeListSort(column: column, ascending: !ascending) : NodeListSort(column: clicked, ascending: true)
    }

    /// Sorted by the column; ties (and missing figures, always last) by
    /// natural name order.
    func sorted(_ cells: [NodeCell]) -> [NodeCell] {
        cells.sorted { lhs, rhs in
            let left = key(lhs)
            let right = key(rhs)
            switch (left, right) {
            case let (l?, r?) where l != r:
                return ascending ? l < r : l > r
            case (nil, _?):
                return false
            case (_?, nil):
                return true
            default:
                break
            }
            if column == .name {
                let order = lhs.node.node.localizedStandardCompare(rhs.node.node)
                return ascending ? order == .orderedAscending : order == .orderedDescending
            }
            return lhs.node.node.localizedStandardCompare(rhs.node.node) == .orderedAscending
        }
    }

    /// A number for every column but the name (which compares as text).
    private func key(_ cell: NodeCell) -> Double? {
        let node = cell.node
        switch column {
        case .name:
            return 0
        case .nodeClass:
            return Double(NodeClass.displayOrder.firstIndex(of: cell.role) ?? NodeClass.displayOrder.count)
        case .state:
            return Double(cell.state.rawValue)
        case .gpus:
            guard node.gpuCount > 0 else {
                return nil
            }
            return node.knownGPUAllocated.map(Double.init)
        case .cpus:
            guard let total = node.cpuTotal else {
                return nil
            }
            return Double(node.cpuIdle ?? max(total - (node.cpuAllocated ?? 0) - (node.cpuOther ?? 0), 0))
        case .memory:
            return node.memoryMB.map(Double.init)
        }
    }
}

// MARK: - Unavailable nodes

/// A node that accepts no work, and why.
struct UnavailableNode: Identifiable, Equatable {
    let name: String
    /// "Drained · not responding".
    let state: String
    /// Slurm's reason (sinfo %E), or nil when none was given.
    let reason: String?
    let rank: Int

    var id: String { name }

    /// Every node that accepts no work: still-busy draining ones first,
    /// then by how long the state tends to last (NodeStateInfo's order),
    /// then by name.
    static func list(_ nodes: [NodeSummary]) -> [UnavailableNode] {
        nodes
            .filter { !$0.stateInfo.isAvailable }
            .map { node in
                let reason = node.reason.trimmingCharacters(in: .whitespacesAndNewlines)
                return UnavailableNode(
                    name: node.node,
                    state: node.stateInfo.legendText,
                    reason: reason.isEmpty || reason.lowercased() == "none" ? nil : reason,
                    rank: node.stateInfo.displayRank
                )
            }
            .sorted { lhs, rhs in
                lhs.rank != rhs.rank ? lhs.rank < rhs.rank : lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
    }
}

// MARK: - Keyboard

/// The node map with the arrow keys: left and right step through the cells
/// in reading order, up and down keep the column, across the classes too.
/// The list is the same rule with one cell a row.
enum NodeMapNavigation {
    enum Direction: Sendable {
        case left, right, up, down
    }

    /// The cell `direction` leads to from `current`, among `groups` (each
    /// class's cell ids in display order) drawn `columns` to a row. With
    /// no cursor yet, or one no longer shown: the first cell.
    static func move(from current: String?, _ direction: Direction, groups: [[String]], columns: Int) -> String? {
        let columns = max(columns, 1)
        let groups = groups.filter { !$0.isEmpty }
        guard let first = groups.first?.first else {
            return nil
        }
        guard let current,
              let g = groups.firstIndex(where: { $0.contains(current) }),
              let i = groups[g].firstIndex(of: current) else {
            return first
        }
        let group = groups[g]
        let column = i % columns
        let lastRowStart = (group.count - 1) / columns * columns
        switch direction {
        case .left:
            if i > 0 {
                return group[i - 1]
            }
            return g > 0 ? groups[g - 1].last : current
        case .right:
            if i + 1 < group.count {
                return group[i + 1]
            }
            return g + 1 < groups.count ? groups[g + 1].first : current
        case .up:
            if i >= columns {
                return group[i - columns]
            }
            guard g > 0 else {
                return current
            }
            let previous = groups[g - 1]
            let previousLastRow = (previous.count - 1) / columns * columns
            return previous[min(previousLastRow + column, previous.count - 1)]
        case .down:
            if i + columns < group.count {
                return group[i + columns]
            }
            if i < lastRowStart {
                // A shorter last row below: its last cell.
                return group.last
            }
            guard g + 1 < groups.count else {
                return current
            }
            let next = groups[g + 1]
            return next[min(column, next.count - 1)]
        }
    }

    /// How many cells a row of the map holds at `width`.
    static func columns(width: CGFloat, cellSize: CGFloat, spacing: CGFloat) -> Int {
        max(1, Int((width + spacing) / (cellSize + spacing)))
    }
}
