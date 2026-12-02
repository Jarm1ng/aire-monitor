import HPCCore
import SwiftUI

// What the Capacity page's GPU pools, node map and node inspector share:
// the slot palette, what a GPU node or slot offers, the per-model pool
// meter with its legend, the fleet's one-line summary, and which per-node
// metrics a cluster tracks at all.

enum GPUSlotPalette {
    static let idle = AppColor.idle.opacity(Opacity.solid)
    static let partlyUsed = AppColor.partlyInUse
    static let allocated = AppColor.inUse.opacity(Opacity.solid)
    static let stranded = AppColor.stranded
    static let unavailable = AppColor.unavailable.opacity(Opacity.partial)
    static let unknown = Color.primary.opacity(Opacity.track)

    static let idleName = "green"
    static let partlyUsedName = "light cyan"
    static let allocatedName = "cyan"
    static let unavailableName = "grey with a slash"
    static let unknownName = "outlined"
}

/// What a GPU node offers a new job, for heatmap cells and the legend.
/// Decided by startability, the same rule as `GPUFleet`: a node whose CPUs
/// are all taken is "full" even with a GPU idle, because nothing can start
/// there.
enum GPUNodeCategory: CaseIterable {
    case allIdle
    case partlyUsed
    case full
    case unavailable
    case unknown

    init(node: NodeSummary) {
        guard node.stateInfo.isAvailable else {
            self = .unavailable
            return
        }
        let total = node.gpuCount
        guard total > 0, let allocated = node.knownGPUAllocated else {
            self = .unknown
            return
        }
        if allocated >= total || node.cpusFull {
            self = .full
        } else if allocated > 0 {
            self = .partlyUsed
        } else {
            self = .allIdle
        }
    }

    var title: String {
        switch self {
        case .allIdle: return "All idle"
        case .partlyUsed: return "Partly used"
        case .full: return "Full"
        case .unavailable: return "Unavailable"
        case .unknown: return "Unknown"
        }
    }

    var help: String {
        switch self {
        case .allIdle: return "Every GPU idle and the node accepts work"
        case .partlyUsed: return "Some GPUs allocated, some still free to start a job"
        case .full: return "No GPU can start a job: all allocated, or the node's CPUs are all taken"
        case .unavailable: return "Drained, down, reserved or not responding"
        case .unknown: return "No GPU allocation in this snapshot (node details missing)"
        }
    }

    var color: Color {
        switch self {
        case .allIdle: return GPUSlotPalette.idle
        case .partlyUsed: return GPUSlotPalette.partlyUsed
        case .full: return GPUSlotPalette.allocated
        case .unavailable: return GPUSlotPalette.unavailable
        case .unknown: return GPUSlotPalette.unknown
        }
    }

    var colorName: String {
        switch self {
        case .allIdle: return GPUSlotPalette.idleName
        case .partlyUsed: return GPUSlotPalette.partlyUsedName
        case .full: return GPUSlotPalette.allocatedName
        case .unavailable: return GPUSlotPalette.unavailableName
        case .unknown: return GPUSlotPalette.unknownName
        }
    }
}

/// One GPU slot on a node card.
enum GPUSlotKind: Equatable {
    case allocated
    case idle
    /// Idle, but the node's CPUs are all taken.
    case stranded
    /// Idle on a node that accepts no work.
    case unavailable
    /// Allocation not reported.
    case unknown

    /// Slots of a node in display order: allocated first, then what the
    /// rest are — matching how `GPUFleet` counts the node.
    static func slots(for node: NodeSummary) -> [GPUSlotKind] {
        let total = node.gpuCount
        guard total > 0 else {
            return []
        }
        let available = node.stateInfo.isAvailable
        guard let allocatedCount = node.knownGPUAllocated else {
            return Array(repeating: available ? .unknown : .unavailable, count: total)
        }
        let allocated = min(allocatedCount, total)
        let rest: GPUSlotKind = !available ? .unavailable : (node.cpusFull ? .stranded : .idle)
        return Array(repeating: .allocated, count: allocated) + Array(repeating: rest, count: total - allocated)
    }

    var color: Color {
        switch self {
        case .allocated: return GPUSlotPalette.allocated
        case .idle: return GPUSlotPalette.idle
        case .stranded: return GPUSlotPalette.stranded
        case .unavailable: return GPUSlotPalette.unavailable
        case .unknown: return GPUSlotPalette.unknown
        }
    }
}

/// The fleet's one-line summary and share in use, for the GPU pools section.
enum GPUFleetSummary {
    /// "73 of 84 L40S allocated"; for several models "31 of 59 GPUs
    /// allocated · H200 31 of 56 · L40 0 of 3", so the total never stands
    /// without its parts.
    /// GPUs of unknown allocation are named beside the pool they belong to
    /// ("H200 0 of 56 (40 unknown) · L40 0 of 3"), so "0 of 84 allocated"
    /// never stands alone when node details are missing, and a fleet-wide
    /// "· 40 unknown" after the last model never reads as that model's.
    nonisolated static func summaryText(_ fleet: GPUFleet) -> String {
        if fleet.pools.count == 1, let pool = fleet.primary {
            let unknown = pool.unknown > 0 ? " · \(pool.unknown) unknown" : ""
            return "\(pool.allocated) of \(pool.total) \(pool.model ?? "GPUs") allocated" + unknown
        }
        let parts = fleet.pools.map { pool in
            "\(pool.label) \(pool.allocated) of \(pool.total)" + (pool.unknown > 0 ? " (\(pool.unknown) unknown)" : "")
        }
        return (["\(fleet.allocated) of \(fleet.total) GPUs allocated"] + parts).joined(separator: " · ")
    }

    /// The share of the pool in use, or nil while any GPU's allocation is
    /// unknown: those GPUs are neither allocated nor idle, so allocated ÷
    /// total would understate the load — all the way to "0% in use" when
    /// node details failed outright. The meter still shows the known part.
    nonisolated static func utilization(_ pool: GPUPool) -> Double? {
        guard pool.total > 0, pool.unknown == 0 else {
            return nil
        }
        return Double(pool.allocated) / Double(pool.total)
    }
}

/// One GPU model's bar and legend: allocated | stranded | unavailable |
/// unknown | idle, each in GPUs.
struct GPUPoolRow: View {
    let pool: GPUPool
    var showsHeader = false

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.iconToLabel) {
            if showsHeader {
                HStack(alignment: .firstTextBaseline) {
                    Text(pool.label)
                        .font(AppFont.bodyEmphasised)
                    Text(pool.partitions.joined(separator: ", "))
                        .font(AppFont.caption)
                        .foregroundStyle(AppColor.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    // The partition names give way first.
                    Text(Self.allocationText(pool))
                        .font(AppFont.caption.monospacedDigit())
                        .foregroundStyle(AppColor.textSecondary)
                        .lineLimit(1)
                        .layoutPriority(1)
                }
            }
            GPUFleetBar(pool: pool)
        }
    }

    /// "31 of 56 allocated", naming GPUs of unknown allocation ("0 of 56
    /// allocated · 40 unknown") so the row never claims an empty pool the
    /// ring beside it deliberately leaves blank.
    nonisolated static func allocationText(_ pool: GPUPool) -> String {
        let base = "\(pool.allocated) of \(pool.total) allocated"
        return pool.unknown > 0 ? "\(base) · \(pool.unknown) unknown" : base
    }
}

/// Allocated | stranded | unavailable | unknown | idle for one GPU pool.
/// Only idle GPUs can start a job: stranded ones sit on nodes whose CPUs
/// are full, unavailable ones on nodes that accept no work, so neither is
/// ever counted as free.
struct GPUFleetBar: View {
    let pool: GPUPool

    /// Allocated | stranded | unavailable (hatched) | unknown | idle, in
    /// the heatmap's colours.
    nonisolated static func segments(_ pool: GPUPool) -> [MeterSegment] {
        [
            MeterSegment(id: "allocated", value: pool.allocated, color: GPUSlotPalette.allocated),
            MeterSegment(id: "stranded", value: pool.stranded, color: GPUSlotPalette.stranded),
            .unavailable(id: "unavailable", value: pool.unavailable, color: GPUSlotPalette.unavailable),
            MeterSegment(id: "unknown", value: pool.unknown, color: GPUSlotPalette.unknown),
            MeterSegment(id: "idle", value: pool.idle, color: GPUSlotPalette.idle)
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.iconToLabel) {
            SegmentedMeter(segments: Self.segments(pool), height: MeterSize.primary)
                .animation(AppMotion.spring, value: pool)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: Spacing.group) {
                    legendItems
                }
                VStack(alignment: .leading, spacing: Spacing.tight) {
                    legendItems
                }
            }
            .font(AppFont.caption.monospacedDigit())
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(pool.label) allocation")
        .accessibilityValue(accessibilityValue)
    }

    @ViewBuilder
    private var legendItems: some View {
        legendItem("\(pool.allocated) allocated", swatch: GPUSlotPalette.allocated, help: "Allocated to running jobs")
        if pool.stranded > 0 {
            legendItem("\(pool.stranded) stranded", swatch: GPUSlotPalette.stranded, help: "Idle, but the node's CPUs are all allocated, so no job can start on these GPUs")
        }
        if pool.unavailable > 0 {
            legendItem("\(pool.unavailable) unavailable", swatch: GPUSlotPalette.unavailable, striped: true, help: "Idle on nodes that accept no work (drained, down, reserved or not responding)")
        }
        if pool.unknown > 0 {
            legendItem("\(pool.unknown) unknown", swatch: GPUSlotPalette.unknown, help: "Allocation not reported for these GPUs this refresh")
        }
        // "? idle" while the allocation is unknown: a bare bold "0 idle"
        // would claim a full pool (the header chip already says "?").
        legendItem(
            "\(pool.idleFigure) idle",
            swatch: GPUSlotPalette.idle,
            help: pool.idleIsUnknown
                ? "Not known: allocation was not reported for these nodes, so no GPU is counted as idle"
                : "Idle on nodes that can start a job now"
        )
        .fontWeight(.semibold)
    }

    private func legendItem(_ text: String, swatch: Color, striped: Bool = false, help: String) -> some View {
        HStack(spacing: Spacing.iconToLabel) {
            RoundedRectangle(cornerRadius: Radius.cell)
                .fill(swatch)
                .overlay {
                    if striped {
                        DiagonalStripes()
                            .stroke(Color.primary.opacity(Opacity.partial), lineWidth: 0.8)
                            .clipShape(RoundedRectangle(cornerRadius: Radius.cell))
                    }
                }
                .overlay(RoundedRectangle(cornerRadius: Radius.cell).stroke(Color.primary.opacity(Opacity.selectionStrong), lineWidth: 0.5))
                .frame(width: 9, height: 9)
            Text(text)
                .fixedSize()
        }
        .foregroundStyle(AppColor.textSecondary)
        .help(help)
    }

    private var accessibilityValue: String {
        Self.accessibilityValue(pool)
    }

    nonisolated static func accessibilityValue(_ pool: GPUPool) -> String {
        var parts = ["\(pool.allocated) allocated", pool.idleIsUnknown ? "idle GPUs unknown" : "\(pool.idle) idle and startable"]
        if pool.stranded > 0 {
            parts.append("\(pool.stranded) stranded on nodes with no free CPU")
        }
        if pool.unavailable > 0 {
            parts.append("\(pool.unavailable) on unavailable nodes")
        }
        if pool.unknown > 0 {
            parts.append("\(pool.unknown) with unknown allocation")
        }
        return parts.joined(separator: ", ") + " of \(pool.total)"
    }
}

/// Which per-node metrics this cluster actually tracks, decided per
/// snapshot so every card agrees. Calder reports AllocMem=0 and
/// CurrentWatts=0 on every node (memory is not a consumable resource there
/// and there is no energy accounting); showing those zeros as "0W" and an
/// empty memory bar on busy nodes would read as "no memory in use".
struct NodeMetricCoverage: Equatable {
    /// Slurm allocates memory here: some node reports allocated memory.
    let memoryTracked: Bool
    /// Some node reports a power draw.
    let powerTracked: Bool

    init(nodes: [NodeSummary]) {
        memoryTracked = nodes.contains { ($0.memoryAllocatedMB ?? 0) > 0 }
        powerTracked = nodes.contains { ($0.currentWatts ?? 0) > 0 || ($0.averageWatts ?? 0) > 0 }
    }

    /// Watts worth showing for a node: nil when power is not tracked, or the
    /// node draws nothing measurable (AIRE's down nodes report 0).
    func watts(for node: NodeSummary) -> Int? {
        guard powerTracked, let watts = node.currentWatts, watts > 0 else {
            return nil
        }
        return watts
    }

    /// Memory Slurm can still allocate, in MiB; nil when untracked.
    func unallocatedMemoryMB(for node: NodeSummary) -> Int? {
        guard memoryTracked, let total = node.memoryMB, let allocated = node.memoryAllocatedMB else {
            return nil
        }
        return max(total - allocated, 0)
    }
}

