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
            return AppColor.textSecondary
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
