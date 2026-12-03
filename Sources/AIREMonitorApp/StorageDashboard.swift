import HPCCore
import SwiftUI

/// What a Storage card's history charts: the share used (with the 75 % and
/// 90 % lines) or the space free, from the same stored points.
enum StorageChartMeasure: String, CaseIterable, Identifiable {
    case used
    case free

    static let storageKey = "storageChartMeasure"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .used: return "% used"
        case .free: return "GiB free"
        }
    }
}

/// The Storage page's choice between the two, beside the trend window.
struct StorageMeasurePicker: View {
    @Binding var measure: StorageChartMeasure
    var isMenu = false

    var body: some View {
        Group {
            if isMenu {
                picker.pickerStyle(.menu)
            } else {
                picker.pickerStyle(.segmented)
            }
        }
        .labelsHidden()
        .fixedSize()
        .help("Chart the share used or the space free")
        .accessibilityLabel("Storage chart")
    }

    private var picker: some View {
        Picker("Storage chart", selection: $measure) {
            ForEach(StorageChartMeasure.allCases) { option in
                Text(option.title).tag(option)
            }
        }
    }
}

/// One cluster's Storage tab. `storage` arrives pre-sorted (home, scratch,
/// flash, others). Icons and identity colours come from
/// `StorageSummary.kind`, never from a particular cluster's labels or mount
/// points, so AIRE's /mnt/scratch, Calder's /scratch-calder and future
/// /scratch-aire, /flash-* spaces render without code changes. How full a
/// space is shows only through the shared status tone
/// (`StorageSummary.usageTone`: 75 % warning, 90 % or over quota critical),
/// so a healthy Flash never wears a warning colour.
struct StorageDashboard: View, Equatable {
    let profile: ClusterProfile
    let storage: [StorageSummary]
    /// Not observed here: each space's chart observes it itself
    /// (`SessionHistoryChart`), so a new point re-renders only the charts.
    let session: ClusterSession

    /// The spaces' figures: a refresh that changed none leaves the page
    /// alone.
    nonisolated static func == (lhs: StorageDashboard, rhs: StorageDashboard) -> Bool {
        lhs.profile.id == rhs.profile.id && lhs.storage == rhs.storage && lhs.session === rhs.session
    }

    /// Shared with the Jobs and Capacity pages, so every chart covers the
    /// same period.
    @AppStorage(TrendWindow.storageKey) private var window: TrendWindow = .hour
    @AppStorage(StorageChartMeasure.storageKey) private var measure: StorageChartMeasure = .used

    private var overQuotaCount: Int {
        storage.filter { $0.overQuota == true }.count
    }

    var body: some View {
        let _ = RenderCounter.tick("StorageDashboard")

        VStack(alignment: .leading, spacing: Spacing.groupLarge) {
            if overQuotaCount > 0 {
                StatusDotLabel(
                    text: overQuotaCount == 1 ? "1 space over quota" : "\(overQuotaCount) spaces over quota",
                    color: StatusTone.critical.color
                )
            }

            if storage.isEmpty {
                EmptyVisual(
                    title: "No storage snapshot yet",
                    subtitle: "\(profile.displayName) quota information will appear after the next successful refresh.",
                    systemImage: "externaldrive.badge.questionmark"
                )
            } else {
                StorageColumnsLayout(minimumColumnWidth: 290, spacing: Spacing.group) {
                    ForEach(storage) { item in
                        StorageCard(item: item, history: historyKind(for: item), session: session, window: window, measure: measure)
                            .equatable()
                    }
                }
            }
        }
    }

    /// Which history a space's chart draws, nil when history keeps
    /// nothing for it: TrendPoint keeps one value per kind (the first
    /// home/scratch/flash space of each snapshot), so a kind that appears
    /// more than once gets no chart rather than a borrowed one.
    private func historyKind(for item: StorageSummary) -> StorageKind? {
        guard storage.filter({ $0.kind == item.kind }).count == 1, item.kind != .other else {
            return nil
        }
        return item.kind
    }
}

/// One space: what it is and how it is measured, used / free / limit as
/// figures over one meter in the status colour, the file count against its
/// limit, and the usage history with the 75 % and 90 % lines.
struct StorageCard: View, Equatable {
    let item: StorageSummary
    /// The kind of space whose history the card charts; nil for none.
    var history: StorageKind? = nil
    /// The chart observes it; the card does not.
    var session: ClusterSession? = nil
    var window: TrendWindow = .hour
    var measure: StorageChartMeasure = .used

    nonisolated static func == (lhs: StorageCard, rhs: StorageCard) -> Bool {
        lhs.item == rhs.item && lhs.history == rhs.history && lhs.window == rhs.window && lhs.measure == rhs.measure
            && lhs.session === rhs.session
    }

    /// The space's share in use over the window (empty when it has no
    /// points: the card then shows the caption alone).
    nonisolated static func series(_ kind: StorageKind, in slice: TrendSlice, measure: StorageChartMeasure = .used) -> TrendSeries? {
        switch (kind, measure) {
        case (.home, .used):
            return slice.series(maxPoints: 240, \.homeUsedPercent)
        case (.scratch, .used):
            return slice.series(maxPoints: 240, \.scratchUsedPercent)
        case (.flash, .used):
            return slice.series(maxPoints: 240, \.flashUsedPercent)
        case (.home, .free):
            return slice.series(maxPoints: 240, \.homeAvailableGB)
        case (.scratch, .free):
            return slice.series(maxPoints: 240, \.scratchAvailableGB)
        case (.flash, .free):
            return slice.series(maxPoints: 240, \.flashAvailableGB)
        case (.other, _):
            return nil
        }
    }

    private var percent: Double {
        min(max(item.usedPercent ?? 0, 0), 100)
    }

    private var isOverQuota: Bool {
        item.overQuota == true
    }

    private var tone: StatusTone {
        item.usageTone
    }

    /// Status colour for everything that says how full the space is.
    private var statusColor: Color {
        StorageCard.statusColor(for: item)
    }

    /// Whole-filesystem numbers (df) are not a personal quota: say "Size"
    /// rather than implying the user may fill the entire filesystem.
    private var limitTitle: String {
        item.quotaType == "df" && item.source != "unavailable" ? "Size" : "Limit"
    }

    var body: some View {
        let _ = RenderCounter.tick("StorageCard")
        VStack(alignment: .leading, spacing: Spacing.group) {
            HStack(alignment: .top, spacing: Spacing.item) {
                VStack(alignment: .leading, spacing: Spacing.tight) {
                    HStack(spacing: Spacing.item) {
                        // The kind's symbol is neutral; colour says how full
                        // the space is (ring, bars, values).
                        Label {
                            Text(item.label)
                                .foregroundStyle(.primary)
                        } icon: {
                            Image(systemName: item.kind.systemImage)
                                .foregroundStyle(AppColor.textSecondary)
                        }
                        .font(AppFont.sectionTitle)
                        if isOverQuota {
                            overQuotaBadge
                        }
                    }
                    Text(item.path)
                        .font(AppFont.identifier)
                        .foregroundStyle(AppColor.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(pathHelp)
                    if let caption = StorageCard.quotaCaption(for: item) {
                        Label(caption, systemImage: StorageCard.quotaIcon(for: item))
                            .font(AppFont.caption)
                            .foregroundStyle(AppColor.textSecondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .help(StorageCard.quotaHelp(for: item))
                    }
                    if let softQuota = StorageDetailText.softQuota(item) {
                        Text(softQuota)
                            .font(AppFont.caption)
                            .foregroundStyle(AppColor.textSecondary)
                            .help("Past the soft quota the grace period starts; at the hard limit writes stop")
                    }
                    if let filesystem = StorageDetailText.filesystem(item) {
                        Text(filesystem)
                            .font(AppFont.caption.monospacedDigit())
                            .foregroundStyle(AppColor.textSecondary)
                            .help("The whole filesystem behind this quota, from df: when it fills, writes fail whatever the quota says")
                    }
                    if let grace = StorageDetailText.grace(item) {
                        Label(grace, systemImage: "hourglass")
                            .font(AppFont.caption)
                            .legibleForeground(item.grace == "expired" ? StatusTone.critical.color : StatusTone.warning.color)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if item.kind.isSharedAcrossClusters {
                        Label("Shared by all Leeds clusters", systemImage: "link")
                            .font(AppFont.caption)
                            .foregroundStyle(AppColor.textSecondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .help("/users is one NFS export mounted on every Leeds cluster, so this quota is the same space and the same numbers on each of them.")
                    }
                }
                Spacer(minLength: 0)
            }

            figures
            usageMeter

            if let fileLimit = item.fileLimit ?? item.fileQuota, fileLimit > 0 {
                StorageFileBar(count: item.fileCount, limit: fileLimit)
            }

            if let history, let session {
                SessionHistoryChart(session: session, window: window) { [window, statusColor, measure] slice in
                    let trend = Self.series(history, in: slice, measure: measure)
                        ?? TrendSeries(samples: [], latest: nil, start: slice.start, end: slice.end)
                    switch measure {
                    case .used:
                        return CaptionedTrendChart(
                            series: trend,
                            color: statusColor,
                            isPercentage: true,
                            thresholds: storageThresholds,
                            height: 86,
                            caption: trend.isEmpty
                                ? "Space used · no points in \(window.phrase)"
                                : "Space used, \(window.phrase) · warning from 75 %, critical from 90 %",
                            captionLineLimit: 2,
                            help: "The space's share in use at each refresh, with the warning (75 %) and critical (90 %) lines.",
                            accessibilityLabel: "Usage history"
                        )
                    case .free:
                        return CaptionedTrendChart(
                            series: trend,
                            color: statusColor,
                            height: 86,
                            caption: trend.isEmpty
                                ? "Space free · no points in \(window.phrase)"
                                : "Space free in GiB, \(window.phrase)",
                            captionLineLimit: 2,
                            help: "The space left under the quota at each refresh, in GiB.",
                            accessibilityLabel: "Free space history"
                        )
                    }
                }
            }
        }
        // Fill the row height StorageColumnsLayout offers, so neighbouring
        // cards line up even when only some have a trend chart or file bar.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .groupSurface()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(item.label) storage")
        .accessibilityValue(accessibilitySummary)
    }

    /// Used, free and the limit as figures, hairlines between; the free
    /// figure turns critical over quota.
    private var figures: some View {
        HStack(alignment: .top, spacing: Spacing.group) {
            figure("Used", formatGB(item.usedGB), color: tone == .normal ? AppColor.textPrimary : statusColor)
            Divider()
                .frame(height: 30)
            figure("Free", formatGB(item.availableGB), color: isOverQuota ? StatusTone.critical.color : AppColor.textPrimary)
            Divider()
                .frame(height: 30)
            figure(limitTitle, formatGB(item.limitGB), color: AppColor.textSecondary)
            Spacer(minLength: 0)
        }
    }

    @Environment(\.colorScheme) private var colorScheme

    private func figure(_ title: String, _ value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: Spacing.hairline) {
            Text(value)
                .font(AppFont.sectionTitle.monospacedDigit())
                .foregroundStyle(color.legibleText(in: colorScheme))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(title)
                .font(AppFont.caption)
                .foregroundStyle(AppColor.textSecondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value)
    }

    /// One 6 pt meter in the status colour, with the share; a dashed note
    /// when the collector could not read the space, so "unknown" never
    /// passes for "0 % used".
    @ViewBuilder
    private var usageMeter: some View {
        if item.usedPercent != nil {
            HStack(spacing: Spacing.item) {
                CapsuleMeter(fraction: percent / 100, color: statusColor, height: MeterSize.primary)
                Text(isOverQuota ? "over quota" : percentText(item.usedPercent))
                    .font(AppFont.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(tone == .normal ? AppColor.textSecondary : statusColor.legibleText(in: colorScheme))
                    .fixedSize()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Space used")
            .accessibilityValue(isOverQuota ? "over quota" : percentText(item.usedPercent))
        } else {
            Text("Usage not available")
                .font(AppFont.caption)
                .foregroundStyle(AppColor.textSecondary)
        }
    }

    private var overQuotaBadge: some View {
        StatusDotLabel(text: "Over quota", color: StatusTone.critical.color)
            .help("Usage is above the soft quota. Writes start failing once the grace period expires or the hard limit is reached.")
    }

    private var pathHelp: String {
        var lines = [item.path]
        if let mount = item.mount, !mount.isEmpty {
            lines.append("Mount: \(mount)")
        }
        if !item.filesystem.isEmpty {
            lines.append("Filesystem: \(item.filesystem)")
        }
        return lines.joined(separator: "\n")
    }

    /// The block as one sentence: "85 percent used: 3,468 GiB used, 628
    /// GiB free of a 4,096 GiB limit; 4,889,915 of 6,000,000 files;
    /// warning, Lustre project quota".
    private var accessibilitySummary: String {
        var parts: [String] = []
        if item.usedPercent != nil {
            parts.append("\(Int((item.usedPercent ?? 0).rounded())) percent used")
        } else {
            parts.append("usage not available")
        }
        if item.usedGB != nil || item.limitGB != nil {
            parts[0] += ": \(formatGB(item.usedGB)) used, \(formatGB(item.availableGB)) free of a \(formatGB(item.limitGB)) \(limitTitle.lowercased())"
        }
        if let files = item.fileCount, let limit = item.fileLimit ?? item.fileQuota {
            parts.append("\(groupedNumber(files)) of \(groupedNumber(limit)) files")
        }
        if isOverQuota {
            parts.append("over quota")
        } else if item.fileCountDominates, let files = item.fileUsedPercent {
            parts.append("\(Int(files.rounded())) percent of the file limit")
        }
        switch tone {
        case .warning: parts.append("warning")
        case .critical: parts.append("critical")
        default: break
        }
        if let caption = StorageCard.quotaCaption(for: item) {
            parts.append(caption)
        }
        if item.kind.isSharedAcrossClusters {
            parts.append("shared by all Leeds clusters")
        }
        return parts.joined(separator: ", ")
    }

    // MARK: Shared presentation rules

    /// The colour of a space's meter and history line: the shared tone
    /// (space or file count, whichever is closer to its limit; over quota is
    /// critical), drawn in the in-use colour while healthy
    /// (`StatusTone.storageMeterColor`), never the kind colour, so an
    /// orange-ish identity can not pass for a warning.
    nonisolated static func statusColor(for item: StorageSummary) -> Color {
        item.usageTone.storageMeterColor
    }

    /// How the numbers were measured, e.g. "Lustre project quota · project
    /// 123456". Calder governs scratch/flash by Lustre *project* quotas and
    /// AIRE by per-user quotas; showing which avoids confusing the two.
    static func quotaCaption(for item: StorageSummary) -> String? {
        if item.source == "unavailable" {
            return item.unavailableCaption
        }
        switch item.quotaType {
        case "lustre-project":
            if let projectID = item.projectID {
                return "Lustre project quota · project \(projectID)"
            }
            return "Lustre project quota"
        case "lustre-user":
            return "Lustre user quota"
        case "nfs":
            return "NFS quota"
        case "df":
            return "Filesystem usage (df)"
        default:
            // Snapshots from before quota_type existed only carry `source`.
            switch item.source {
            case "quota":
                return "NFS quota"
            case "lfs quota":
                return "Lustre quota"
            case "df":
                return "Filesystem usage (df)"
            default:
                return nil
            }
        }
    }

    static func quotaIcon(for item: StorageSummary) -> String {
        if item.source == "unavailable" {
            return "questionmark.folder"
        }
        switch item.quotaType {
        case "lustre-project":
            return "folder.badge.person.crop"
        case "lustre-user":
            return "person.crop.circle"
        case "nfs":
            return "network"
        default:
            return "chart.pie"
        }
    }

    static func quotaHelp(for item: StorageSummary) -> String {
        if item.source == "unavailable" {
            return item.unavailableHelp
        }
        switch item.quotaType {
        case "lustre-project":
            return "Usage of the Lustre project this directory belongs to (lfs quota -p)."
        case "lustre-user":
            return "Your per-user usage on this Lustre filesystem (lfs quota -u)."
        case "nfs":
            return "Your quota on the NFS export (quota -s)."
        case "df":
            return "No personal quota could be read, so these are whole-filesystem totals from df, shared with every user."
        default:
            return "Quota source: \(item.source)"
        }
    }
}

/// Equal-width card columns that never leave a column empty: as many columns
/// as fit at `minimumColumnWidth`, capped at the number of cards, with every
/// row as tall as its tallest card. An adaptive LazyVGrid would show three
/// spaces as three cards plus a blank fourth slot on a wide window.
private struct StorageColumnsLayout: Layout {
    var minimumColumnWidth: CGFloat
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = resolvedWidth(proposal, itemCount: subviews.count)
        let columns = columnCount(width: width, itemCount: subviews.count)
        let heights = rowHeights(subviews: subviews, columns: columns, columnWidth: columnWidth(width: width, columns: columns))
        let height = heights.reduce(0, +) + spacing * CGFloat(max(heights.count - 1, 0))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let columns = columnCount(width: bounds.width, itemCount: subviews.count)
        let width = columnWidth(width: bounds.width, columns: columns)
        var y = bounds.minY
        for (row, height) in rowHeights(subviews: subviews, columns: columns, columnWidth: width).enumerated() {
            for column in 0..<columns {
                let index = row * columns + column
                guard index < subviews.count else {
                    break
                }
                subviews[index].place(
                    at: CGPoint(x: bounds.minX + CGFloat(column) * (width + spacing), y: y),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(width: width, height: height)
                )
            }
            y += height + spacing
        }
    }

    /// An unspecified or infinite width (ideal-size query) gets one minimum
    /// column per card.
    private func resolvedWidth(_ proposal: ProposedViewSize, itemCount: Int) -> CGFloat {
        if let width = proposal.width, width.isFinite {
            return width
        }
        let count = CGFloat(max(itemCount, 1))
        return minimumColumnWidth * count + spacing * (count - 1)
    }

    private func columnCount(width: CGFloat, itemCount: Int) -> Int {
        let fitting = Int((width + spacing) / (minimumColumnWidth + spacing))
        return min(max(fitting, 1), max(itemCount, 1))
    }

    private func columnWidth(width: CGFloat, columns: Int) -> CGFloat {
        max((width - spacing * CGFloat(columns - 1)) / CGFloat(columns), 0)
    }

    private func rowHeights(subviews: Subviews, columns: Int, columnWidth: CGFloat) -> [CGFloat] {
        stride(from: 0, to: subviews.count, by: columns).map { start in
            subviews[start..<min(start + columns, subviews.count)]
                .map { $0.sizeThatFits(ProposedViewSize(width: columnWidth, height: nil)).height }
                .max() ?? 0
        }
    }
}

struct StorageFileBar: View {
    let count: Int?
    let limit: Int

    private var ratio: Double {
        min(Double(count ?? 0) / Double(max(limit, 1)), 1)
    }

    private var tone: StatusTone {
        count == nil ? .unavailable : StatusTone(usedPercent: ratio * 100)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.tight) {
            HStack {
                Text("Files")
                Spacer()
                Text("\(count.map(groupedNumber) ?? missingValuePlaceholder) of \(groupedNumber(limit))")
                    .monospacedDigit()
                    .legibleForeground(tone == .normal || tone == .unavailable ? AppColor.textSecondary : tone.color)
            }
            .font(AppFont.caption)
            .foregroundStyle(AppColor.textSecondary)
            CapsuleMeter(fraction: ratio, color: tone.storageMeterColor, height: MeterSize.row, accessibilityLabel: "File count usage")
        }
    }
}
