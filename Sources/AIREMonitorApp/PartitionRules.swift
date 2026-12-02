import HPCCore
import SwiftUI

// One partition as sinfo describes it: its rows grouped, its role, whether
// it can start work (PartitionHealth), and the Default mark. The Capacity
// page's "What can start now" is built from these (CapacityModel.swift).

struct PartitionGroup: Identifiable {
    let name: String
    let rows: [PartitionSummary]
    /// The profile's hint, nil for a partition the profile does not know.
    let hint: PartitionHint?
    /// The hinted role, or — for an unknown partition — one derived from
    /// its data: GPU gres means a GPU partition, anything else is CPU.
    let role: PartitionRole

    init(name: String, rows: [PartitionSummary], profile: ClusterProfile) {
        self.name = name
        self.rows = rows
        hint = profile.hint(forPartition: name)
        if let hinted = hint?.role {
            role = hinted
        } else if rows.contains(where: { slurmGPUTotal(from: $0.gres) > 0 || $0.gres.lowercased().contains("gpu") }) {
            role = .gpu
        } else {
            role = .cpu
        }
        health = PartitionHealth(rows: rows)
        sortedRows = rows.sorted { lhs, rhs in
            let left = NodeStateInfo(lhs.state).displayRank
            let right = NodeStateInfo(rhs.state).displayRank
            return left != right ? left < right : lhs.state < rhs.state
        }
    }

    var id: String { name }

    /// Whether the partition can start work now, from both sinfo's
    /// administrative flag (%a) and the state of its nodes.
    let health: PartitionHealth

    /// State rows in display order: busy, idle, then unavailable flavours.
    let sortedRows: [PartitionSummary]

    /// Slurm's default partition, where a job submitted without
    /// `--partition` goes. False when unknown (a cache from before the
    /// collector kept sinfo's `*`).
    var isDefault: Bool {
        rows.contains { $0.isDefault == true }
    }

    /// A default partition that cannot start anything is a trap, not a
    /// detail: a job submitted without `--partition` waits there. Calder's
    /// default became the drained cpu_genoa on 2026-11-11.
    var isDefaultWithoutUsableNodes: Bool {
        isDefault && !health.acceptsWork
    }

    var defaultHelp: String {
        guard isDefaultWithoutUsableNodes else {
            return "Slurm's default partition: a job submitted without --partition goes here."
        }
        if case .down(let state) = health {
            // Drained or inactive partitions refuse new jobs outright.
            return "Slurm's default partition, but Slurm reports it as \(state): a job submitted without --partition does not start. Name a partition with --partition."
        }
        return "Slurm's default partition, but none of its nodes accepts work: a job submitted without --partition waits here. Name a partition with --partition."
    }

    /// Nodes in this partition. Rows of ONE partition never overlap, so the
    /// sum is exact here (unlike a sum across partitions).
    var totalNodes: Int {
        rows.reduce(0) { $0 + ($1.nodeCount ?? 0) }
    }

    var cpusPerNode: Int? {
        rows.compactMap(\.cpusPerNode).first
    }

    var memoryMBPerNode: Int? {
        rows.compactMap(\.memoryMBPerNode).first
    }

    var gres: String {
        rows.first(where: { $0.gres != "(null)" })?.gres ?? "none"
    }

    var gpusPerNode: Int {
        rows.map { slurmGPUTotal(from: $0.gres) }.max() ?? 0
    }

    /// "H200", "L40S"; nil for CPU partitions or a gres without a model.
    var gpuModel: String? {
        rows.lazy.compactMap { slurmGPUModelDisplayName(from: $0.gres) }.first
    }

    /// Raw `sinfo %l` value ("2-00:00:00", "infinite"); nil when the
    /// snapshot predates the column.
    var timeLimit: String? {
        rows.lazy
            .compactMap(\.timeLimit)
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// "8 × H200" — the per-node GPU shape of a GPU partition.
    var gpuShapeText: String? {
        guard gpusPerNode > 0 else {
            return nil
        }
        return "\(gpusPerNode) × \(gpuModel ?? "GPU")"
    }

    /// The profile's one-line summary, or a description built from data for
    /// partitions the profile does not know ("H200 GPU partition").
    var summary: String {
        if let summary = hint?.summary, !summary.isEmpty {
            return summary
        }
        switch role {
        case .gpu:
            return gpuModel.map { "\($0) GPU partition" } ?? "GPU partition"
        case .cpu:
            return "CPU partition"
        case .highMemory:
            return "high-memory partition"
        case .teaching:
            return "teaching partition"
        case .other:
            return "partition"
        }
    }

    /// High-memory and teaching queues: the specialist pools beside the
    /// general CPU and GPU partitions.
    var isSpecialist: Bool {
        role == .highMemory || role == .teaching
    }

    var systemImage: String {
        role.systemImage
    }

    /// Profile order first (lower `sortRank` wins); partitions the profile
    /// does not know follow, GPU before CPU, then by name.
    static func displayOrder(_ lhs: PartitionGroup, _ rhs: PartitionGroup) -> Bool {
        if lhs.sortKey != rhs.sortKey {
            return lhs.sortKey < rhs.sortKey
        }
        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
    }

    private var sortKey: Int {
        if let rank = hint?.sortRank {
            return rank
        }
        let roleOrder: [PartitionRole] = [.gpu, .cpu, .highMemory, .teaching, .other]
        return 10_000 + (roleOrder.firstIndex(of: role) ?? roleOrder.count)
    }
}

/// Whether a partition can start a job now. sinfo's availability column
/// (%a) is only the administrative switch: a partition whose every node is
/// drained still reports "up", so node states decide the rest.
enum PartitionHealth: Equatable {
    /// Up, and every node accepts work.
    case up
    /// Up, but only some nodes accept work.
    case degraded(usable: Int, total: Int)
    /// Up, but no node can start anything (all drained, down, reserved…).
    case noUsableNodes(total: Int)
    /// Administratively not "up": the %a text ("down", "drain", "inact").
    case down(String)

    init(rows: [PartitionSummary]) {
        let upRows = rows.filter { $0.availability.trimmingCharacters(in: .whitespaces).lowercased() == "up" }
        guard !upRows.isEmpty else {
            let state = rows.lazy
                .map { $0.availability.trimmingCharacters(in: .whitespaces).lowercased() }
                .first { !$0.isEmpty } ?? "down"
            self = .down(state == "inact" ? "inactive" : state)
            return
        }
        // A row without a node count (older caches) still stands for at
        // least one node; counting it as zero would read "no usable nodes".
        let total = rows.reduce(0) { $0 + max($1.nodeCount ?? 1, 0) }
        let usable = upRows
            .filter { NodeStateInfo($0.state).isAvailable }
            .reduce(0) { $0 + max($1.nodeCount ?? 1, 0) }
        if usable == 0 {
            self = .noUsableNodes(total: total)
        } else if usable < total {
            self = .degraded(usable: usable, total: total)
        } else {
            self = .up
        }
    }

    /// Up or degraded: a job submitted here can start without waiting for
    /// an administrator.
    var acceptsWork: Bool {
        switch self {
        case .up, .degraded:
            return true
        case .noUsableNodes, .down:
            return false
        }
    }

    /// Every node out of service (drained, down, reserved) is the
    /// "accepts no work" class the palette draws grey everywhere (the
    /// Unavailable nodes tile, a wholly unavailable GPU pool's header chip,
    /// the capacity signal), not an alarm; red is kept for a partition
    /// Slurm itself reports down or inactive.
    var tone: StatusTone {
        switch self {
        case .up: return .normal
        case .degraded: return .warning
        case .noUsableNodes: return .unavailable
        case .down: return .critical
        }
    }

    /// Portfolio-row text: "up", "up · 5 of 7 usable", "no usable nodes",
    /// "down".
    var label: String {
        switch self {
        case .up:
            return "up"
        case let .degraded(usable, total):
            return "up · \(usable) of \(total) usable"
        case .noUsableNodes:
            return "no usable nodes"
        case .down(let state):
            return state
        }
    }

    /// Short pill text for cards.
    var pillText: String {
        switch self {
        case .up: return "Up"
        case let .degraded(usable, total): return "\(usable) of \(total) usable"
        case .noUsableNodes: return "No usable nodes"
        case .down(let state): return state
        }
    }

    var help: String {
        switch self {
        case .up:
            return "The partition is up and every node accepts work."
        case let .degraded(usable, total):
            return "Up, but only \(usable) of \(total) nodes accept work; the rest are drained, down or reserved."
        case .noUsableNodes(let total):
            return "The partition is up, but none of its \(pluralized(total, "node")) accepts work (drained, down or reserved), so jobs submitted here wait."
        case .down(let state):
            return "Slurm reports the partition as \(state): jobs can be submitted but will not start."
        }
    }
}

struct DefaultPartitionMark: View {
    let group: PartitionGroup

    var body: some View {
        StatusCapsule(
            text: "Default",
            color: group.isDefaultWithoutUsableNodes ? StatusTone.warning.color : AppColor.textSecondary,
            help: group.defaultHelp
        )
        .accessibilityLabel("Default partition")
    }
}
