import HPCCore
import SwiftUI

// One cluster as a block, as the overview shows it: its state, my jobs,
// idle GPUs per model with the meter, and the fullest space. The desktop
// widget draws it for each cluster; the wording comes from the same
// `OverviewFormat` as the overview's block.

/// The cluster's monogram on a disc in its identity colour.
public struct MonogramBadge: View {
    let monogram: String
    let color: Color
    let size: CGFloat

    public init(monogram: String, color: Color, size: CGFloat = 22) {
        self.monogram = monogram
        self.color = color
        self.size = size
    }

    public var body: some View {
        Text(monogram)
            .font(.system(size: size * 0.5, weight: .semibold, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(color.gradient, in: Circle())
            .overlay(Circle().stroke(Color.white.opacity(Opacity.selectionStrong), lineWidth: 1))
            // The cluster name is printed beside the badge almost everywhere;
            // labelling the badge too makes VoiceOver say it twice.
            .accessibilityHidden(true)
    }
}

/// What a cluster's block says, from its snapshot alone.
public struct ClusterBlockModel: Equatable, Sendable {
    /// The fullest space.
    public struct Space: Equatable, Sendable {
        public let label: String
        /// "85%", "92% files", "over quota".
        public let figure: String
        /// "3,468 GiB of 4,096 GiB", "shared by all clusters".
        public let detail: String
        /// Plain while the space is fine, toned from its warning threshold
        /// (never green).
        public let tone: StatusTone
    }

    public let name: String
    public let monogram: String
    public let stateText: String
    public let stateTone: StatusTone
    /// The figures are older than the live rule allows: drawn dimmed.
    public let isStale: Bool
    /// nil without a snapshot.
    public let jobsText: String?
    public let pools: [GPUPool]
    /// The snapshot lists nodes, none with a GPU.
    public let reportsNoGPUs: Bool
    public let space: Space?

    public static func make(
        name: String,
        monogram: String,
        stateText: String,
        stateTone: StatusTone,
        isStale: Bool,
        snapshot: ClusterSnapshot?
    ) -> ClusterBlockModel {
        guard let snapshot else {
            return ClusterBlockModel(
                name: name, monogram: monogram, stateText: stateText, stateTone: stateTone, isStale: isStale,
                jobsText: nil, pools: [], reportsNoGPUs: false, space: nil
            )
        }
        let fleet = GPUFleet(nodes: snapshot.nodes)
        let space = OverviewFormat.fullest(snapshot.sortedStorage).map { item in
            Space(
                label: item.label,
                figure: OverviewFormat.storageFigure(item),
                detail: OverviewFormat.storageDetail(item),
                tone: item.usageTone
            )
        }
        return ClusterBlockModel(
            name: name,
            monogram: monogram,
            stateText: stateText,
            stateTone: stateTone,
            isStale: isStale,
            jobsText: OverviewFormat.jobsText(JobQueueCounts(jobs: snapshot.jobs)),
            pools: fleet.pools,
            reportsNoGPUs: !snapshot.nodes.isEmpty && fleet.isEmpty,
            space: space
        )
    }

    /// A one-sentence summary for VoiceOver.
    public var spokenSummary: String {
        var parts = [name, stateText]
        if let jobsText {
            parts.append(jobsText)
        }
        for pool in pools {
            parts.append("\(pool.idleFigure) of \(pool.total) \(pool.label) idle")
        }
        if let space {
            parts.append("\(space.label) \(space.figure)")
        }
        return parts.joined(separator: ", ")
    }
}

/// A cluster's block: badge, name and state, then label and figure rows.
public struct ClusterBlockView: View {
    let model: ClusterBlockModel
    let accent: Color

    @Environment(\.colorScheme) private var colorScheme

    public init(model: ClusterBlockModel, accent: Color) {
        self.model = model
        self.accent = accent
    }

    /// The label column, as on the overview's block.
    static let labelWidth: CGFloat = 64

    /// Fixed row heights, so a block's height is known before it is drawn
    /// (the widget sizes its window from them).
    public enum Metrics {
        public static let header: CGFloat = 20
        public static let textRow: CGFloat = 16
        /// The idle figure over the 4 pt meter.
        public static let poolRow: CGFloat = 26
    }

    /// The height `model` draws at.
    nonisolated public static func height(for model: ClusterBlockModel) -> CGFloat {
        var rows: [CGFloat] = []
        if model.jobsText != nil {
            rows.append(Metrics.textRow)
        }
        rows += model.pools.map { _ in Metrics.poolRow }
        if model.reportsNoGPUs {
            rows.append(Metrics.textRow)
        }
        if model.space != nil {
            rows.append(Metrics.textRow)
        }
        guard !rows.isEmpty else {
            return Metrics.header
        }
        return Metrics.header + Spacing.item + rows.reduce(0, +) + Spacing.iconToLabel * CGFloat(rows.count - 1)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Spacing.item) {
            HStack(spacing: Spacing.iconToLabel) {
                MonogramBadge(monogram: model.monogram, color: accent, size: 20)
                Text(model.name)
                    .font(AppFont.bodyEmphasised)
                    .lineLimit(1)
                Spacer(minLength: Spacing.item)
                StatusDotLabel(text: model.stateText, color: model.stateTone.color)
            }
            .frame(height: Metrics.header)
            VStack(alignment: .leading, spacing: Spacing.iconToLabel) {
                if let jobsText = model.jobsText {
                    row("My jobs", height: Metrics.textRow) {
                        Text(jobsText)
                            .font(AppFont.supporting.monospacedDigit().weight(.medium))
                    }
                }
                ForEach(model.pools) { pool in
                    row(pool.label, height: Metrics.poolRow) {
                        VStack(alignment: .leading, spacing: Spacing.tight) {
                            HStack(alignment: .firstTextBaseline, spacing: Spacing.tight) {
                                Text(pool.idleFigure)
                                    .font(AppFont.supporting.monospacedDigit().weight(.medium))
                                    .foregroundStyle(pool.idleTint.legibleText(in: colorScheme))
                                Text("of \(pool.total) idle")
                                    .font(AppFont.caption.monospacedDigit())
                                    .foregroundStyle(AppColor.textSecondary)
                            }
                            GPUPoolMeter(pool: pool, height: MeterSize.row)
                        }
                        .help(pool.breakdownHelp)
                    }
                }
                if model.reportsNoGPUs {
                    row("GPUs", height: Metrics.textRow) {
                        Text("none reported")
                            .font(AppFont.caption)
                            .foregroundStyle(AppColor.textSecondary)
                    }
                }
                if let space = model.space {
                    row(space.label, height: Metrics.textRow) {
                        HStack(alignment: .firstTextBaseline, spacing: Spacing.tight) {
                            Text(space.figure)
                                .font(AppFont.supporting.monospacedDigit().weight(.medium))
                                .foregroundStyle(space.tone == .normal ? AppColor.textPrimary : space.tone.color.legibleText(in: colorScheme))
                            Text(space.detail)
                                .font(AppFont.caption.monospacedDigit())
                                .foregroundStyle(AppColor.textSecondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .opacity(model.isStale ? Opacity.dimmed : 1)
            .contentTransition(.numericText())
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(model.name)
        .accessibilityValue(model.spokenSummary)
    }

    private func row<Content: View>(_ label: String, height: CGFloat, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.item) {
            Text(label)
                .font(AppFont.caption)
                .foregroundStyle(AppColor.textSecondary)
                .lineLimit(1)
                .frame(width: Self.labelWidth, alignment: .leading)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: height, alignment: .top)
    }
}
