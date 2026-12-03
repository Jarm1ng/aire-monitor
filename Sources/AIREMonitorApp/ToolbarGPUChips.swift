import HPCCore
import SwiftUI

// The toolbar's GPU chips: what is idle per GPU model, each chip a button
// whose popover shows its pool (the Capacity page's meter and figures, how
// many of the allocated GPUs are mine, the last hour of idle GPUs) and
// opens Capacity.

// MARK: - Rules

/// One chip per GPU model while a cluster has at most two; past that one
/// chip for the cluster, whose popover lists every pool. Pools are never
/// summed: the single chip names the largest pool and how many models more
/// ("4 H200 idle +2"), as the menu bar's "C 16+" does.
enum ToolbarGPUChipLayout: Equatable {
    case perPool([GPUPool])
    case combined([GPUPool])

    static let maximumChips = 2

    static func make(_ pools: [GPUPool]) -> ToolbarGPUChipLayout? {
        guard !pools.isEmpty else {
            return nil
        }
        return pools.count <= maximumChips ? .perPool(pools) : .combined(pools)
    }
}

/// GPUs my running jobs hold, per pool: the Jobs summary line's figures
/// (`JobsSummaryLine.gpusHeld`), keyed by the pool's label. A request that
/// names no model counts toward a pool only on a one-model cluster.
enum MyGPUs {
    static func byPool(jobs: [Job], profile: ClusterProfile, pools: [GPUPool]) -> [String: Int] {
        let line = JobsSummaryLine(items: JobListItem.items(for: jobs, profile: profile))
        var held: [String: Int] = [:]
        for holding in line.gpusHeld {
            if holding.model.isEmpty {
                if pools.count == 1 {
                    held[pools[0].label, default: 0] += holding.count
                }
            } else {
                held[holding.model, default: 0] += holding.count
            }
        }
        return held
    }

    /// "3 of the 31 allocated are yours", "none of the 31 allocated is
    /// yours", nil with nothing allocated.
    static func sentence(mine: Int, allocated: Int) -> String? {
        guard allocated > 0 else {
            return nil
        }
        switch mine {
        case 0:
            return "None of the \(allocated) allocated is yours"
        case allocated:
            return allocated == 1 ? "The 1 allocated is yours" : "All \(allocated) allocated are yours"
        default:
            return "\(mine) of the \(allocated) allocated \(mine == 1 ? "is" : "are") yours"
        }
    }
}

/// A pool's startable idle GPUs at one history point. Points record each
/// model since this build (`TrendPoint.gpuIdleByModel`: a model left out
/// had unknown allocation, a gap). Older points have only the cluster's
/// total, which is the pool's own only when the cluster has one model.
enum ToolbarGPUHistory {
    static func idle(of label: String, at point: TrendPoint, isOnlyPool: Bool) -> Double? {
        if let byModel = point.gpuIdleByModel {
            return byModel[label].map(Double.init)
        }
        return isOnlyPool ? gpuIdleCount(point) : nil
    }
}

// MARK: - Views

/// The chips for one cluster page. Plain values, Equatable: a refresh that
/// changes no pool and none of my GPUs renders nothing here.
struct ToolbarGPUChips: View, Equatable {
    let layout: ToolbarGPUChipLayout
    let mine: [String: Int]
    /// For the popovers' history only (they observe it themselves).
    let session: ClusterSession
    let openCapacity: () -> Void

    nonisolated static func == (lhs: ToolbarGPUChips, rhs: ToolbarGPUChips) -> Bool {
        lhs.layout == rhs.layout && lhs.mine == rhs.mine && lhs.session === rhs.session
    }

    var body: some View {
        let _ = RenderCounter.tick("ToolbarGPUChips")
        HStack(spacing: Spacing.iconToLabel) {
            switch layout {
            case .perPool(let pools):
                ForEach(pools) { pool in
                    ToolbarGPUChip(pools: [pool], isCombined: false, mine: mine, session: session, openCapacity: openCapacity)
                }
            case .combined(let pools):
                ToolbarGPUChip(pools: pools, isCombined: true, mine: mine, session: session, openCapacity: openCapacity)
            }
        }
        .fixedSize()
    }
}

/// One chip: "4 of 8 H200 idle", or for the whole cluster "4 H200 idle +2".
private struct ToolbarGPUChip: View {
    let pools: [GPUPool]
    let isCombined: Bool
    let mine: [String: Int]
    let session: ClusterSession
    let openCapacity: () -> Void

    @State private var isPresented = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if let primary = pools.first {
            Button {
                isPresented.toggle()
            } label: {
                HStack(spacing: Spacing.iconToLabel) {
                    Image(systemName: "memorychip")
                        .font(AppFont.caption.weight(.semibold))
                        .foregroundStyle(AppColor.textSecondary)
                    Text(primary.idleFigure)
                        .font(AppFont.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(primary.idleTint.legibleText(in: colorScheme))
                    Text(isCombined ? "\(primary.label) idle +\(pools.count - 1)" : "of \(primary.total) \(primary.label) idle")
                        .font(AppFont.caption.monospacedDigit())
                        .foregroundStyle(AppColor.textSecondary)
                }
                .lineLimit(1)
            }
            .help(isCombined
                ? pools.map(\.idleFigureSummary).joined(separator: "\n")
                : primary.breakdownHelp)
            .accessibilityLabel(isCombined ? "GPUs, \(pools.count) models" : "\(primary.label) GPUs")
            .accessibilityValue(pools.map { "\($0.idleSpokenSummary); \($0.breakdownSummary)" }.joined(separator: ". "))
            .popover(isPresented: $isPresented, arrowEdge: .bottom) {
                GPUPoolsPopover(pools: pools, mine: mine, session: session) {
                    isPresented = false
                    openCapacity()
                }
            }
        }
    }
}

/// Each pool: the Capacity page's meter and figures, my share of the
/// allocated GPUs, and its idle GPUs over the last hour; then Open
/// Capacity.
struct GPUPoolsPopover: View {
    let pools: [GPUPool]
    let mine: [String: Int]
    let session: ClusterSession
    let openCapacity: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.group) {
            ForEach(Array(pools.enumerated()), id: \.element.id) { index, pool in
                if index > 0 {
                    Divider()
                }
                poolSection(pool)
            }
            Button("Open Capacity", action: openCapacity)
                .help("Show \(session.displayName)'s Capacity page")
        }
        .padding(Spacing.groupLarge)
        .frame(width: 340)
    }

    private func poolSection(_ pool: GPUPool) -> some View {
        VStack(alignment: .leading, spacing: Spacing.iconToLabel) {
            // The Capacity page's meter, its figures under it.
            GPUPoolRow(pool: pool, showsHeader: true)
            if let sentence = MyGPUs.sentence(mine: mine[pool.label] ?? 0, allocated: pool.allocated) {
                Text(sentence)
                    .font(AppFont.supporting)
            }
            let isOnlyPool = pools.count == 1 && session.gpuFleet.pools.count == 1
            SessionHistoryChart(session: session, window: .hour) { slice in
                let series = slice.series { ToolbarGPUHistory.idle(of: pool.label, at: $0, isOnlyPool: isOnlyPool) }
                return CaptionedTrendChart(
                    series: series,
                    color: AppColor.idle,
                    isCount: true,
                    height: 48,
                    caption: "Idle \(pool.label) · \(slice.coverageCaption(.hour, of: series))",
                    captionLineLimit: 2,
                    help: "Startable idle \(pool.label) GPUs at each refresh of the last hour",
                    accessibilityLabel: "Idle \(pool.label) GPUs over the last hour"
                )
            }
        }
    }
}
