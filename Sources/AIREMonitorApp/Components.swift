import HPCCore
import SwiftUI

// MARK: - Headers and titles

struct SectionTitle: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.hairline) {
            Text(title)
                .font(AppFont.sectionTitle)
            Text(subtitle)
                .font(AppFont.caption)
                .foregroundStyle(AppColor.textSecondary)
        }
        .accessibilityElement(children: .combine)
    }
}

struct SectionHeader: View {
    let title: String
    let subtitle: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(AppFont.sectionTitle)
            Spacer()
            Text(subtitle)
                .font(AppFont.caption.monospacedDigit())
                .foregroundStyle(AppColor.textSecondary)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The card at the top of every tab: icon, title, subtitle and the tab's
/// own controls. The icon is the symbol alone, hierarchical, in the
/// secondary colour: a page is never tinted by its topic.
///
/// Sized for the narrowest detail column (`ContentView.minimumDetailSize`):
/// the trailing controls keep their ideal width, so an action label never
/// truncates to "New Fol…"; the title block takes what is left — at least
/// 160 pt, and before the spacer — with a one-line title and a subtitle
/// that wraps to a second line before it truncates.
struct PageHeader<Trailing: View>: View {
    let title: String
    let subtitle: String
    let systemImage: String
    let trailing: Trailing

    init(
        title: String,
        subtitle: String,
        systemImage: String,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .center, spacing: Spacing.group) {
            Image(systemName: systemImage)
                .font(AppSymbol.placeholder)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(AppColor.textSecondary)
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: Spacing.tight) {
                Text(title)
                    .font(AppFont.sectionTitle)
                    .lineLimit(1)
                Text(subtitle)
                    .font(AppFont.caption)
                    .foregroundStyle(AppColor.textSecondary)
                    .lineLimit(2)
                    .truncationMode(.tail)
            }
            .frame(minWidth: 160, alignment: .leading)
            .layoutPriority(1)
            .help(subtitle)

            Spacer(minLength: Spacing.group)
            trailing
                .fixedSize()
        }
        .groupSurface(padding: Spacing.group)
    }
}

// MARK: - Chips and badges

/// Label-and-value chip, neutral: the label in the secondary colour, the
/// value in the primary one, on the chip fill. Only a value that is a
/// status takes its status colour (with its icon).
struct InfoChip: View {
    let label: String
    let value: String
    let systemImage: String
    /// The value's status, when the value is one; nil for a plain figure.
    var tone: StatusTone?

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: Spacing.iconToLabel) {
            Image(systemName: systemImage)
                .foregroundStyle(tone?.color ?? AppColor.textSecondary)
            Text(label)
                .foregroundStyle(AppColor.textSecondary)
            Text(value)
                .monospacedDigit()
                .foregroundStyle(tone.map { $0.color.legibleText(in: colorScheme) } ?? Color.primary)
        }
        .font(AppFont.caption)
        .lineLimit(1)
        .chipSurface(horizontal: Spacing.item, vertical: Spacing.iconToLabel)
        .animation(AppMotion.ease, value: value)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value)
    }
}

/// Compact relative-age chip for a snapshot timestamp: neutral, with the
/// age in its status colour: green while fresh (under a minute), orange
/// while minutes old, red once it is an hour stale.
/// Re-renders on a 30s cadence so the age keeps ticking without external
/// state; generic over any `collectedAt`-style string so headers can adopt it.
struct StalenessBadge: View {
    let collectedAt: String

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            badge(reference: context.date)
        }
    }

    @Environment(\.colorScheme) private var colorScheme

    @MainActor
    private func badge(reference: Date) -> some View {
        let text = SlurmTimestamp.relativeText(collectedAt, reference: reference)
        let color = ageColor(reference: reference)
        return HStack(spacing: Spacing.iconToLabel) {
            Image(systemName: "clock")
                .foregroundStyle(color)
            Text(text)
                .monospacedDigit()
                .foregroundStyle(color.legibleText(in: colorScheme))
        }
        .font(AppFont.caption)
        .chipSurface(vertical: Spacing.tight)
        .lineLimit(1)
        .fixedSize()
        .animation(AppMotion.ease, value: text)
        .help("Snapshot collected \(SlurmTimestamp.absoluteText(collectedAt))")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Snapshot age")
        .accessibilityValue(text)
    }

    @MainActor
    private func ageColor(reference: Date) -> Color {
        guard let collected = SlurmTimestamp.parse(collectedAt) else {
            return .secondary
        }
        let age = reference.timeIntervalSince(collected)
        if age < 60 {
            return .green
        }
        if age < HPCDefaults.snapshotOldAfter {
            return .orange
        }
        return .red
    }
}

/// A Slurm state as a plain-language label beside a status dot: "Running", "Mixed",
/// "Drained" — never the raw code ("MIX-", "DRAIN*", "down$"), whose
/// suffixes mean something but explain nothing. Node flags show as a small
/// glyph, and the tooltip carries the raw code and what each flag means.
struct StatePill: View {
    /// Which Slurm vocabulary `state` comes from. `.automatic` reads exact
    /// job states first (they are long upper-case words such as RUNNING),
    /// then anything else as a node state — right for every existing caller,
    /// but a caller that knows should say so.
    enum Kind {
        case automatic
        case job
        case node
    }

    let state: String
    var kind: Kind = .automatic
    /// Set by `init(job:)`: the whole job, so a held one can read "Held".
    private var job: Job?

    init(state: String, kind: Kind = .automatic) {
        self.state = state
        self.kind = kind
    }

    /// A job's pill with the Jobs tab's held rule (`StatePillPresentation(job:)`).
    init(job: Job) {
        self.state = job.state
        self.kind = .job
        self.job = job
    }

    var body: some View {
        let presentation = job.map(StatePillPresentation.init(job:)) ?? StatePillPresentation(raw: state, kind: kind)
        StatusDotLabel(text: presentation.label, color: presentation.color, glyph: presentation.flagGlyph)
            .animation(AppMotion.ease, value: state)
            .help(presentation.help)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("State")
            .accessibilityValue(presentation.accessibilityValue)
    }
}

/// What a StatePill shows for one raw state. Separate from the view so the
/// wording is unit-testable.
struct StatePillPresentation: Equatable {
    private(set) var label: String
    let flagGlyph: String?
    private(set) var help: String
    private(set) var accessibilityValue: String
    let slurmState: SlurmState
    /// Read as a job state (true) or a node / partition state.
    let readsAsJob: Bool
    /// Replaces the state colour where the pill shows a derived state (a
    /// held job's grey).
    private var colorOverride: Color?

    /// A job that ended badly (FAILED, TIMEOUT…) is `.failed`, red; a node
    /// that accepts no work is `.unavailable`, grey.
    var color: Color {
        colorOverride ?? slurmState.color
    }

    /// A job's pill. Slurm's state, except that a pending job held by the
    /// user or an administrator reads "Held" in grey, exactly as on the
    /// Jobs tab (`JobRow.statusText`/`statusColor`): it will not start
    /// however much capacity frees up, so it must never look like an
    /// ordinary orange "Pending" job.
    init(job: Job) {
        self.init(raw: job.state, kind: .job)
        guard let reason = job.pendingReason, reason.isHeld else {
            return
        }
        label = "Held"
        colorOverride = .gray
        help = "\(job.state) — \(reason.explanation)"
        accessibilityValue = "Held, \(reason.explanation)"
    }

    init(raw: String, kind: StatePill.Kind) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let jobState = JobState(trimmed)
        let readsAsJob: Bool
        switch kind {
        case .job:
            readsAsJob = true
        case .node:
            readsAsJob = false
        case .automatic:
            if case .other = jobState {
                readsAsJob = false
            } else {
                readsAsJob = true
            }
        }

        self.readsAsJob = readsAsJob
        if readsAsJob {
            label = jobState.label
            flagGlyph = nil
            slurmState = SlurmState(job: trimmed)
            help = trimmed.isEmpty ? "No state reported" : "Slurm job state \(trimmed.uppercased())"
            accessibilityValue = label
            return
        }

        // Partition availability ("up"/"down") also arrives here.
        if trimmed.lowercased() == "up" {
            label = "Up"
            flagGlyph = nil
            slurmState = .idle
            help = "Partition is up and accepting jobs"
            accessibilityValue = label
            return
        }

        let info = NodeStateInfo(trimmed)
        label = info.displayLabel
        slurmState = SlurmState(node: trimmed)
        flagGlyph = Self.glyph(for: info)
        var explanation = info.flagDescriptions
        switch info.base {
        case .mixed:
            explanation.insert("some of the node's CPUs are allocated", at: 0)
        case .allocated:
            explanation.insert("every CPU on the node is allocated", at: 0)
        case .idle, .planned:
            explanation.insert("no CPUs allocated", at: 0)
        case .draining:
            explanation.insert("finishing its jobs; accepts no new work", at: 0)
        case .drained:
            explanation.insert("accepts no new work", at: 0)
        default:
            break
        }
        let details = explanation.joined(separator: ", ")
        if trimmed.isEmpty {
            help = "No state reported"
        } else {
            help = details.isEmpty ? "Slurm node state \(trimmed)" : "Slurm node state \(trimmed) — \(details)"
        }
        accessibilityValue = info.flagDescriptions.isEmpty
            ? label
            : "\(label), \(info.flagDescriptions.joined(separator: ", "))"
    }

    /// The most important flag gets the glyph: a node that is not
    /// responding matters more than one that is merely planned.
    private static func glyph(for info: NodeStateInfo) -> String? {
        if info.notResponding {
            return "exclamationmark.circle"
        }
        if info.maintenanceReservation {
            return "wrench.and.screwdriver"
        }
        if info.rebootPending {
            return "arrow.clockwise"
        }
        if info.poweringDown || info.powerSaving {
            return "moon.zzz"
        }
        if info.plannedByBackfill {
            return "calendar.badge.clock"
        }
        return nil
    }
}

// MARK: - Metrics

struct MetricView: View {
    let title: String
    let value: String
    var subtitle: String?
    var systemImage: String?
    /// The figure's status colour, when the figure counts a status (running
    /// or pending jobs); nil for a plain figure, drawn in the primary colour.
    var tone: Color?
    /// Tooltip for the tile; the subtitle when nil, so a caption cut short
    /// in the narrowest column can still be read in full on hover.
    var help: String? = nil

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.tight) {
            HStack(spacing: Spacing.iconToLabel) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .foregroundStyle(tone ?? AppColor.textSecondary)
                }
                Text(title)
                    .foregroundStyle(AppColor.textSecondary)
                    // One line, so a long title ("Idle H200 GPUs") never
                    // makes one tile taller than its neighbours.
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 0)
            }
            .font(AppFont.caption)
            Text(value)
                .font(AppFont.sectionTitle.monospacedDigit())
                .foregroundStyle(tone.map { $0.legibleText(in: colorScheme) } ?? Color.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            if let subtitle {
                Text(subtitle)
                    .font(AppFont.caption)
                    .foregroundStyle(AppColor.textSecondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .groupSurface()
        .help(help ?? subtitle ?? "")
        .animation(AppMotion.spring, value: value)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(subtitle.map { "\(value), \($0)" } ?? value)
    }
}

struct InsightCard: View {
    let title: String
    let value: String
    let subtitle: String
    /// The status colour of the icon, when the card states a status; nil
    /// for the secondary colour.
    var tone: Color?
    let systemImage: String
    var helpText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.item) {
            HStack(spacing: Spacing.iconToLabel) {
                Image(systemName: systemImage)
                    .foregroundStyle(tone ?? AppColor.textSecondary)
                Text(title)
                    .font(AppFont.caption)
                    .foregroundStyle(AppColor.textSecondary)
                Spacer(minLength: 0)
            }
            Text(value)
                .font(AppFont.sectionTitle.monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.72)
            Text(subtitle)
                .font(AppFont.caption)
                .foregroundStyle(AppColor.textSecondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .groupSurface()
        .help(helpText ?? "")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue("\(value), \(subtitle)")
    }
}

// MARK: - Meters

struct MeterSegment: Identifiable {
    let id: String
    let value: Int
    let color: Color
    /// Drawn with the hatch (`DiagonalStripes`): a share that accepts no
    /// work. Grey alone could pass for "stranded" or "unknown".
    var isHatched = false

    /// A share that accepts no work: grey with the hatch, on every meter.
    static func unavailable(id: String = "Unavailable", value: Int, color: Color = AppColor.unavailable) -> MeterSegment {
        MeterSegment(id: id, value: value, color: color, isHatched: true)
    }
}

/// A share of a whole, split into segments: capsules on the track, with
/// `Spacing.hairline` between segments.
struct SegmentedMeter: View {
    let segments: [MeterSegment]
    var height: CGFloat = MeterSize.primary

    private var total: Int {
        segments.reduce(0) { $0 + max($1.value, 0) }
    }

    private var visibleSegments: [MeterSegment] {
        segments.filter { $0.value > 0 }
    }

    var body: some View {
        GeometryReader { proxy in
            let visible = visibleSegments
            if total == 0 || visible.isEmpty {
                Capsule()
                    .fill(AppColor.track)
            } else {
                let widths = segmentWidths(for: visible, in: proxy.size.width)
                HStack(spacing: SegmentedMeter.segmentSpacing) {
                    ForEach(Array(zip(visible, widths)), id: \.0.id) { segment, width in
                        Capsule()
                            .fill(segment.color)
                            .overlay {
                                if segment.isHatched {
                                    DiagonalStripes()
                                        .stroke(Color.primary.opacity(Opacity.partial), lineWidth: 1)
                                        .clipShape(Capsule())
                                }
                            }
                            .frame(width: width)
                            .transition(AppMotion.appear)
                    }
                }
                .clipShape(Capsule())
            }
        }
        .frame(height: height)
        .animation(AppMotion.spring, value: total)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Distribution")
        .accessibilityValue(
            visibleSegments
                .map { "\($0.id) \($0.value)" }
                .joined(separator: ", ")
        )
    }

    private static let segmentSpacing: CGFloat = Spacing.hairline

    /// Distributes the width proportionally, honoring inter-segment spacing so the
    /// bar never overflows its container; tiny segments keep a visible minimum and
    /// everything is rescaled when minimums push the sum past the available width.
    private func segmentWidths(for visible: [MeterSegment], in totalWidth: CGFloat) -> [CGFloat] {
        let count = CGFloat(visible.count)
        let available = max(totalWidth - SegmentedMeter.segmentSpacing * (count - 1), 0)
        let sum = CGFloat(visible.reduce(0) { $0 + $1.value })
        guard sum > 0, available > 0 else {
            return visible.map { _ in 0 }
        }
        let minimum = min(4, available / count)
        var widths = visible.map { max(available * CGFloat($0.value) / sum, minimum) }
        let widthSum = widths.reduce(0, +)
        if widthSum > available {
            widths = widths.map { $0 * available / widthSum }
        }
        return widths
    }
}

/// A single share: a capsule on the track, the share in `color`. An
/// unknown fraction shows only the track, never an empty "0 %".
struct CapsuleMeter: View {
    let fraction: Double?
    let color: Color
    var height: CGFloat = MeterSize.primary
    /// When set, the meter is an accessibility element with this label and
    /// its share in percent; otherwise it is hidden, and the figure beside
    /// it speaks for it.
    var accessibilityLabel: String?

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(AppColor.track)
                if let fraction {
                    Capsule()
                        .fill(color)
                        .frame(width: max(proxy.size.width * min(max(fraction, 0), 1), fraction > 0 ? height : 0))
                }
            }
        }
        .frame(height: height)
        .animation(AppMotion.spring, value: fraction)
        .accessibilityElement(children: .ignore)
        .accessibilityHidden(accessibilityLabel == nil)
        .accessibilityLabel(accessibilityLabel ?? "")
        .accessibilityValue(fraction.map { "\(Int(($0 * 100).rounded())) percent" } ?? "unknown")
    }
}

// MARK: - Unavailable marks

/// One diagonal line across the middle of a mark: the "unavailable" cue on
/// a heat-map cell, a legend swatch or a GPU slot. Drawn, not set in a
/// font, so it scales with the mark.
struct HatchMark: Shape {
    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height) * 0.5
        var path = Path()
        path.move(to: CGPoint(x: rect.midX - side / 2, y: rect.midY + side / 2))
        path.addLine(to: CGPoint(x: rect.midX + side / 2, y: rect.midY - side / 2))
        return path
    }
}

/// Diagonal hatching for "unavailable" GPUs: a cue that does not depend on
/// telling two greys apart.
struct DiagonalStripes: Shape {
    var spacing: CGFloat = 4

    func path(in rect: CGRect) -> Path {
        var path = Path()
        var x = rect.minX - rect.height
        while x < rect.maxX {
            path.move(to: CGPoint(x: x, y: rect.maxY))
            path.addLine(to: CGPoint(x: x + rect.height, y: rect.minY))
            x += spacing
        }
        return path
    }
}

struct RingMeter: View {
    /// Fraction 0…1, or nil when it is not known: the ring then shows only
    /// its track and the missing-value placeholder, never an empty "0%"
    /// that would read as nothing in use.
    let value: Double?
    let color: Color
    let label: String

    var body: some View {
        ZStack {
            Circle()
                .stroke(AppColor.track, lineWidth: 9)
            if let value {
                Circle()
                    .trim(from: 0, to: min(max(value, 0), 1))
                    .stroke(color, style: StrokeStyle(lineWidth: 9, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(AppMotion.spring, value: value)
            }
            VStack(spacing: Spacing.hairline) {
                Text(value.map { "\(Int(($0 * 100).rounded()))%" } ?? missingValuePlaceholder)
                    .font(AppFont.sectionTitle.monospacedDigit())
                Text(label)
                    .font(AppFont.caption)
                    .foregroundStyle(AppColor.textSecondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value.map { "\(Int(($0 * 100).rounded())) percent" } ?? "unknown")
    }
}

// MARK: - Empty state

struct EmptyVisual: View {
    let title: String
    let subtitle: String
    let systemImage: String

    var body: some View {
        VStack(spacing: Spacing.item) {
            Image(systemName: systemImage)
                .font(AppSymbol.emptyState)
                .foregroundStyle(AppColor.textSecondary)
            Text(title)
                .font(AppFont.bodyEmphasised)
            Text(subtitle)
                .font(AppFont.caption)
                .foregroundStyle(AppColor.textSecondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: 150)
        .groupSurface(padding: Spacing.groupLarge)
        .transition(AppMotion.appear)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Controls

/// Show/Hide Details. Always at its full size: a "Show…" stub explains
/// nothing, and PageHeader leaves the title at least 160 pt beside it even
/// in the narrowest detail column.
struct DetailsToggleButton: View {
    @Binding var showDetails: Bool

    private var title: String { showDetails ? "Hide Details" : "Show Details" }
    private var systemImage: String { showDetails ? "tablecells.badge.ellipsis" : "tablecells" }

    var body: some View {
        Button {
            showDetails.toggle()
        } label: {
            Label(title, systemImage: systemImage)
                .lineLimit(1)
        }
        .buttonStyle(.bordered)
        .fixedSize()
        .help(showDetails ? "Hide the detail table" : "Show every row in a sortable detail table")
        .accessibilityLabel(title)
    }
}
