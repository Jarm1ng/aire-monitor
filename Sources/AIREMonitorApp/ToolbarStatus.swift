import HPCCore
import SwiftUI

// The window toolbar's status control: on a cluster page a dot, the state
// and the age of the figures on screen ("Live · 12 s"), whose popover
// holds the session, the last refresh and the cluster's session actions;
// on the overview every cluster at once ("2 live"). It replaces the bare
// state word and the "⋯" menu the toolbar carried before.

// MARK: - Data age

/// How old the figures on screen are, in the app's units without "ago":
/// "12 s", "4 min", "2 h", "3 d".
enum DataAge {
    static func figure(_ seconds: TimeInterval) -> String {
        let value = max(Int(seconds), 0)
        switch value {
        case ..<60:
            return "\(value) s"
        case ..<3600:
            return "\(value / 60) min"
        case ..<86_400:
            return "\(value / 3600) h"
        default:
            return "\(value / 86_400) d"
        }
    }

    /// The same for VoiceOver: "12 seconds", "1 minute", "3 days".
    static func spoken(_ seconds: TimeInterval) -> String {
        let value = max(Int(seconds), 0)
        switch value {
        case ..<60:
            return pluralized(value, "second")
        case ..<3600:
            return pluralized(value / 60, "minute")
        case ..<86_400:
            return pluralized(value / 3600, "hour")
        default:
            return pluralized(value / 86_400, "day")
        }
    }
}

/// When an age's text can change: each second in its first minute, then on
/// each minute after `since`, then each hour; minutes at most while the
/// window is in the background. A page whose figures stopped coming does
/// not wake the toolbar every second.
struct DataAgeSchedule: TimelineSchedule {
    let since: Date

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> Entries {
        Entries(since: since, upcoming: startDate, isLowFrequency: mode == .lowFrequency)
    }

    struct Entries: Sequence, IteratorProtocol {
        let since: Date
        var upcoming: Date
        let isLowFrequency: Bool

        mutating func next() -> Date? {
            let current = upcoming
            let age = current.timeIntervalSince(since)
            let step: TimeInterval
            if age < 59, !isLowFrequency {
                step = 1
            } else if age < 3599 {
                step = 60
            } else {
                step = 3600
            }
            var following = since.addingTimeInterval((floor(Swift.max(age, 0) / step) + 1) * step)
            if following <= current {
                following = current.addingTimeInterval(step)
            }
            upcoming = following
            return current
        }
    }
}

// MARK: - Cluster status

/// What the cluster page's status control says: the state's dot and word,
/// and while the page shows figures, their age.
struct ToolbarStatus: Equatable {
    let clusterName: String
    let title: String
    let tint: Color
    let showsProgress: Bool
    /// When the figures on screen were collected; nil when none are shown.
    let since: Date?

    /// "Live · 12 s", "Cached · 3 h", "Signing in".
    func text(now: Date) -> String {
        guard let since else {
            return title
        }
        return "\(title) · \(DataAge.figure(now.timeIntervalSince(since)))"
    }

    /// "Live, figures from 12 seconds ago".
    func spoken(now: Date) -> String {
        guard let since else {
            return title
        }
        return "\(title), figures from \(DataAge.spoken(now.timeIntervalSince(since))) ago"
    }
}

extension ToolbarStatus {
    @MainActor
    init(session: ClusterSession) {
        let presentation = session.presentation
        clusterName = session.displayName
        title = presentation.title
        tint = presentation.tint
        showsProgress = presentation.showsProgress
        since = session.isEnabled ? session.snapshot.flatMap { SlurmTimestamp.parse($0.collectedAt) } : nil
    }
}

// MARK: - Refresh timing

/// One part of the last refresh, for the popover's stacked bar.
struct RefreshTimingSegment: Equatable, Identifiable {
    let id: String
    let title: String
    let milliseconds: Int
    /// Its share of the whole refresh, 0...1.
    let fraction: Double
}

/// The last refresh in parts: the local check of the session, the shell
/// starting on the login node, each section of the remote script, the
/// network around it, and the rest (the collector's own work). From the
/// snapshot's `timings` and `duration_ms`; parts under 4 % join "Other".
enum RefreshTiming {
    /// Remote sections, in the order the script runs them.
    private static let groups: [(id: String, title: String, sections: Set<String>)] = [
        ("shell", "Shell start", ["prelude", "remote"]),
        ("partitions", "Partitions", ["partitions"]),
        ("nodes", "Nodes", ["nodes"]),
        ("jobs", "Jobs", ["jobs_json", "jobs", "job_details"]),
        ("node_details", "Node details", ["node_details"]),
        ("storage", "Storage", ["storage"]),
        ("usage", "Job usage", ["job_usage"]),
        ("scheduling", "Scheduling", ["reservations", "finished_jobs", "fair_share", "priorities"])
    ]
    /// Keys the collector measures on the Mac, not on the login node.
    private static let localKeys: Set<String> = ["probe", "round_trip", "jobs_fallback_round_trip"]
    static let minimumShare = 0.04

    static func segments(timings: [String: Int], durationMs: Int?) -> [RefreshTimingSegment] {
        var parts: [(id: String, title: String, milliseconds: Int)] = []
        if let probe = timings["probe"], probe > 0 {
            parts.append(("check", "Session check", probe))
        }
        var remoteTotal = 0
        var unknownRemote = 0
        let known = groups.reduce(into: Set<String>()) { $0.formUnion($1.sections) }
        for (key, value) in timings where !localKeys.contains(key) {
            remoteTotal += max(value, 0)
            if !known.contains(key) {
                unknownRemote += max(value, 0)
            }
        }
        for group in groups {
            let value = group.sections.reduce(0) { $0 + max(timings[$1] ?? 0, 0) }
            if value > 0 {
                parts.append((group.id, group.title, value))
            }
        }
        // The network: both round trips (the jobs fallback's second one
        // runs its own sections, counted above) less the remote sections.
        if timings["round_trip"] != nil || timings["jobs_fallback_round_trip"] != nil {
            let network = (timings["round_trip"] ?? 0) + (timings["jobs_fallback_round_trip"] ?? 0) - remoteTotal
            if network > 0 {
                parts.append(("network", "Network", network))
            }
        }
        var other = unknownRemote
        let measured = parts.reduce(0) { $0 + $1.milliseconds } + unknownRemote
        let total = max(durationMs ?? measured, measured)
        other += total - measured
        guard total > 0 else {
            return []
        }
        var kept: [(id: String, title: String, milliseconds: Int)] = []
        for part in parts {
            if Double(part.milliseconds) / Double(total) < minimumShare {
                other += part.milliseconds
            } else {
                kept.append(part)
            }
        }
        if other > 0 {
            kept.append(("other", "Other", other))
        }
        return kept.map {
            RefreshTimingSegment(id: $0.id, title: $0.title, milliseconds: $0.milliseconds, fraction: Double($0.milliseconds) / Double(total))
        }
    }

    /// "40 ms", "2.3 s", "12 s".
    static func secondsText(_ milliseconds: Int) -> String {
        let value = max(milliseconds, 0)
        if value < 1000 {
            return "\(value) ms"
        }
        let seconds = Double(value) / 1000
        if seconds < 10 {
            return String(format: "%.1f s", seconds)
        }
        return "\(Int(seconds.rounded())) s"
    }
}

// MARK: - Popover rows

/// The status popover's Session and Refresh groups, as label and value
/// rows. The Session group is about this cluster only: how long its
/// session has been up (when known; the popover's first line already says
/// whether it is live), the route, whether it is shared. Automatic sign-in
/// and quiet hours stay in the session bar. A pure function of its input,
/// so each state is unit-tested.
struct ClusterStatusDetails: Equatable {
    struct Row: Equatable, Identifiable {
        let id: String
        let label: String
        let value: String
        var isWarning = false
    }

    struct Input {
        var clusterName: String
        /// When this cluster's live session was signed in (its master's
        /// socket's birth time, as the session bar shows it); nil while it
        /// is not live or the time is unknown.
        var sessionSince: Date?
        var now: Date
        /// "Direct (VPN)", "rash jump".
        var route: String
        /// Whether sessions are shared with Terminal and Claude sessions,
        /// and whether this cluster's is among them now.
        var isSharing: Bool
        var isShared: Bool
        /// The account's fair-share factor ("0.81"; scheduling details),
        /// or the quiet word that the query is not answering.
        var fairShare: String? = nil
        var fairShareUnavailable = false
        /// Scheduling details are on (the cadence names them).
        var schedulesDetails = false
        var collectedAt: Date?
        var durationMs: Int?
        var currentInterval: TimeInterval
        var baseInterval: TimeInterval
        var storageInterval: TimeInterval
        var usageInterval: TimeInterval
        var samplesUsage: Bool
        /// The Storage page is open: storage then comes with every refresh.
        var isStorageOpen = false
        var isPaused: Bool
        var isEnabled: Bool
        var failure: RefreshFailure?
        var calendar: Calendar = .current
    }

    let session: [Row]
    let refresh: [Row]

    init(_ input: Input) {
        var session: [Row] = []
        // "Up 19 h 57 min": the master's age, orange from the age the
        // session bar suggests renewing at. Left out when not known.
        if let since = input.sessionSince {
            let age = max(input.now.timeIntervalSince(since), 0)
            session.append(Row(id: "up", label: "Up", value: SessionAge.text(age), isWarning: age >= SessionAge.renewSuggestedAfter))
        }
        session.append(Row(id: "route", label: "Route", value: input.route))
        let shared: String
        if !input.isSharing {
            shared = "Off"
        } else if input.isShared {
            shared = "With Terminal and Claude sessions"
        } else {
            shared = "Once signed in"
        }
        session.append(Row(id: "shared", label: "Shared", value: shared))
        if let fairShare = input.fairShare {
            session.append(Row(id: "fairShare", label: "Fair share", value: fairShare))
        } else if input.fairShareUnavailable {
            session.append(Row(id: "fairShare", label: "Fair share", value: SchedulingDetails.unavailableText.prefix(1).uppercased() + SchedulingDetails.unavailableText.dropFirst()))
        }
        self.session = session

        var refresh: [Row] = []
        if let collectedAt = input.collectedAt {
            var value = collectedAt.formatted(Date.FormatStyle(date: .omitted, time: .standard).locale(Locale.current))
            if let duration = input.durationMs, duration > 0 {
                value += " · took \(RefreshTiming.secondsText(duration))"
            }
            refresh.append(Row(id: "last", label: "Last", value: value))
        } else {
            refresh.append(Row(id: "last", label: "Last", value: "None yet"))
        }
        refresh.append(Row(id: "cadence", label: "Cadence", value: Self.cadence(input)))
        if let failure = input.failure {
            let time = failure.date.formatted(date: .omitted, time: .shortened)
            let count = failure.consecutiveCount > 1 ? ", \(failure.consecutiveCount) in a row" : ""
            refresh.append(Row(id: "failure", label: "Failed", value: "\(failure.message) (\(time)\(count))", isWarning: true))
        }
        self.refresh = refresh
    }

    /// "Figures every 10 s · storage every 5 min, and with each refresh
    /// while Storage is open · usage every minute while a job runs"; the
    /// backed-off interval while refreshes fail.
    static func cadence(_ input: Input) -> String {
        guard input.isEnabled else {
            return "Monitoring is off"
        }
        guard !input.isPaused else {
            return "Paused: no background refreshes"
        }
        var figures = "Figures every \(interval(input.currentInterval))"
        if input.currentInterval > input.baseInterval {
            figures += " while refreshes fail (normally \(interval(input.baseInterval)))"
        }
        let usage = input.samplesUsage ? "usage every \(interval(input.usageInterval)) while a job runs" : "usage sampling off"
        let storage = input.isStorageOpen
            ? "storage with each refresh while Storage is open (otherwise every \(interval(input.storageInterval)))"
            : "storage every \(interval(input.storageInterval)), and with each refresh while Storage is open"
        var parts = [figures, storage, usage]
        if input.schedulesDetails {
            parts.append("scheduling details every \(interval(SchedulingSchedule.interval))")
        }
        return parts.joined(separator: " · ")
    }

    /// "10 s", "5 min", "minute".
    static func interval(_ seconds: TimeInterval) -> String {
        let value = Int(seconds.rounded())
        if value == 60 {
            return "minute"
        }
        if value < 60 || value % 60 != 0 {
            return "\(value) s"
        }
        return "\(value / 60) min"
    }

}

extension ClusterStatusDetails.Input {
    @MainActor
    init(model: AppModel, session: ClusterSession, now: Date) {
        let bar = SessionBarPresentation(model: model, now: now)
        let snapshot = session.isEnabled ? session.snapshot : nil
        self.init(
            clusterName: session.displayName,
            // As the session bar's line: only a live session has an age.
            sessionSince: session.isEnabled && session.isLoggedIn
                ? model.sharingReport.session(named: session.id.rawValue)?.since
                : nil,
            now: now,
            route: bar.route,
            isSharing: model.sharingReport.isSharing,
            isShared: model.sharingReport.session(named: session.id.rawValue) != nil,
            fairShare: model.schedulingDetails
                ? session.scheduling.fairShare.rows.flatMap { FairShareText.figure($0, jobs: session.snapshot?.jobs ?? []) }
                : nil,
            fairShareUnavailable: model.schedulingDetails && session.scheduling.fairShare.isUnavailable,
            schedulesDetails: model.schedulingDetails,
            collectedAt: snapshot.flatMap { SlurmTimestamp.parse($0.collectedAt) },
            durationMs: snapshot?.durationMs,
            currentInterval: session.currentRefreshInterval,
            baseInterval: HPCDefaults.refreshInterval,
            storageInterval: ClusterSession.storageRefreshInterval,
            usageInterval: ClusterSession.jobUsageInterval,
            samplesUsage: model.sampleJobUsage,
            isStorageOpen: session.dashboard.selectedTab == .storage,
            isPaused: session.isPaused,
            isEnabled: session.isEnabled,
            failure: session.lastRefreshFailure,
            calendar: model.wallCalendar
        )
    }
}

// MARK: - Cluster status control

/// The cluster page's status control. A click opens the popover; the
/// age ticks on its own schedule (`DataAgeSchedule`), so the page around
/// it never re-renders for it.
struct ClusterStatusControl: View {
    let model: AppModel
    @ObservedObject var session: ClusterSession

    @Environment(\.signInFlow) private var signInFlow
    @State private var isPresented = false

    var body: some View {
        let _ = RenderCounter.tick("ClusterStatusControl")
        let status = ToolbarStatus(session: session)
        Button {
            isPresented.toggle()
        } label: {
            if let since = status.since {
                TimelineView(DataAgeSchedule(since: since)) { context in
                    label(status, now: context.date)
                }
            } else {
                label(status, now: Date())
            }
        }
        .help("\(session.displayName) is \(status.title.lowercased()): its session, the last refresh and its actions")
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            ClusterStatusPopover(model: model, session: session, signInFlow: signInFlow) {
                isPresented = false
            }
        }
    }

    private func label(_ status: ToolbarStatus, now: Date) -> some View {
        StatusDotLabel(text: status.text(now: now), color: status.tint, showsProgress: status.showsProgress)
            .monospacedDigit()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(status.clusterName) status")
            .accessibilityValue(status.spoken(now: now))
    }
}

/// The status popover: Session, Refresh, then the session actions. Its
/// focus rests on the popover itself, so no key pressed as it opens can
/// act; no button answers Return.
struct ClusterStatusPopover: View {
    let model: AppModel
    @ObservedObject var session: ClusterSession
    let signInFlow: SignInFlow?
    let dismiss: () -> Void

    @FocusState private var restsHere: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            content(ClusterStatusDetails(ClusterStatusDetails.Input(model: model, session: session, now: context.date)))
        }
        .padding(Spacing.groupLarge)
        .frame(width: 360)
        .focusable()
        .focusEffectDisabled()
        .focused($restsHere)
        .onAppear {
            restsHere = true
        }
    }

    private func content(_ details: ClusterStatusDetails) -> some View {
        let presentation = session.presentation
        let snapshot = session.isEnabled ? session.snapshot : nil
        return VStack(alignment: .leading, spacing: Spacing.group) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.iconToLabel) {
                StatusDotLabel(text: presentation.title, color: presentation.tint, showsProgress: presentation.showsProgress)
                    .font(AppFont.bodyEmphasised)
                Text(session.displayName)
                    .font(AppFont.bodyEmphasised)
                    .foregroundStyle(AppColor.textSecondary)
            }
            group("Session", rows: details.session)
            Divider()
            // The bar of the last refresh's parts goes under its row.
            group("Refresh", rows: details.refresh, timing: snapshot.map { RefreshTiming.segments(timings: $0.timings, durationMs: $0.durationMs) } ?? [])
            Divider()
            actions(presentation)
        }
    }

    /// The labels' column: wide enough for "Cadence", the same in both
    /// groups, so the values line up from Session down to Refresh.
    static let labelWidth: CGFloat = 64

    private func group(_ title: String, rows: [ClusterStatusDetails.Row], timing: [RefreshTimingSegment] = []) -> some View {
        VStack(alignment: .leading, spacing: Spacing.iconToLabel) {
            Text(title)
                .font(AppFont.caption.weight(.semibold))
                .foregroundStyle(AppColor.textSecondary)
                .accessibilityAddTraits(.isHeader)
            ForEach(rows) { row in
                HStack(alignment: .firstTextBaseline, spacing: Spacing.item) {
                    Text(row.label)
                        .font(AppFont.supporting)
                        .foregroundStyle(AppColor.textSecondary)
                        .frame(width: Self.labelWidth, alignment: .trailing)
                    Text(row.value)
                        .font(AppFont.supporting)
                        .legibleForeground(row.isWarning ? StatusTone.warning.color : AppColor.textPrimary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                .accessibilityElement(children: .combine)
                if row.id == "last", !timing.isEmpty {
                    RefreshTimingBar(segments: timing)
                        .padding(.leading, Self.labelWidth + Spacing.item)
                        .padding(.bottom, Spacing.tight)
                }
            }
        }
    }

    /// Refresh, then the cluster's session actions as the context menu
    /// lists them, as buttons. None has a keyboard shortcut.
    private func actions(_ presentation: ClusterPresentation) -> some View {
        let commands = ClusterSessionCommand.commands(model: model, session: session, signInFlow: signInFlow, includesPrimary: false)
        return VStack(alignment: .leading, spacing: Spacing.iconToLabel) {
            Button {
                run { session.refresh() }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .disabled(session.isRefreshing || !presentation.allowsRefresh)
            ForEach(commands) { command in
                Button {
                    run(command.perform)
                } label: {
                    if let image = command.systemImage {
                        Label(command.buttonTitle, systemImage: image)
                    } else {
                        Text(command.buttonTitle)
                    }
                }
                .disabled(!command.isEnabled)
                .optionalHelp(command.help)
            }
        }
        .buttonStyle(.borderless)
        .labelStyle(PopoverActionLabelStyle())
    }

    /// Closes the popover first, so a confirmation opens on the window.
    private func run(_ action: @escaping @MainActor () -> Void) {
        dismiss()
        DispatchQueue.main.async {
            action()
        }
    }
}

/// An action's icon in a column of its own, so the titles line up.
private struct PopoverActionLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: Spacing.item) {
            configuration.icon
                .frame(width: 18)
            configuration.title
        }
    }
}

/// The last refresh as one thin stacked bar, its parts named under it.
struct RefreshTimingBar: View {
    let segments: [RefreshTimingSegment]

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.iconToLabel) {
            GeometryReader { proxy in
                let gaps = CGFloat(max(segments.count - 1, 0)) * Spacing.hairline
                let width = max(proxy.size.width - gaps, 0)
                HStack(spacing: Spacing.hairline) {
                    ForEach(Array(segments.enumerated()), id: \.element.id) { index, segment in
                        Rectangle()
                            .fill(Self.shade(index))
                            .frame(width: max(width * segment.fraction, 1))
                            .help("\(segment.title): \(RefreshTiming.secondsText(segment.milliseconds))")
                    }
                }
            }
            .frame(height: MeterSize.row)
            .clipShape(Capsule())
            // Each part stays on one line: it wraps between parts only.
            Text(segments.map { "\($0.title) \(RefreshTiming.secondsText($0.milliseconds))".replacingOccurrences(of: " ", with: "\u{00A0}") }.joined(separator: " · "))
                .font(AppFont.caption)
                .foregroundStyle(AppColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Time per part of the last refresh")
        .accessibilityValue(segments.map { "\($0.title), \(RefreshTiming.secondsText($0.milliseconds))" }.joined(separator: "; "))
    }

    /// Alternating steps of the in-use colour: the parts read apart without
    /// a palette of their own.
    nonisolated static func shade(_ index: Int) -> Color {
        AppColor.inUse.opacity(index.isMultiple(of: 2) ? 1 : Opacity.dimmed)
    }
}

// MARK: - Refresh button

/// The toolbar's Refresh: a spinner while a refresh the user can see runs
/// (asked for, or right after a sign-in; the silent background ones are
/// not shown), and an orange mark while the last refresh failed. Its
/// tooltip gives the last refresh's duration. ⌘R is View > Refresh.
struct ToolbarRefreshButton: View {
    @ObservedObject var session: ClusterSession

    var body: some View {
        let presentation = session.presentation
        let failed = session.lastRefreshFailure != nil
        Button {
            session.refresh()
        } label: {
            Label {
                Text(session.isRefreshing ? "Refreshing" : "Refresh")
            } icon: {
                RefreshGlyph(isRefreshing: session.isRefreshing, failed: failed)
            }
        }
        .disabled(session.isRefreshing || !presentation.allowsRefresh)
        .help(RefreshButtonHelp.text(
            clusterName: session.displayName,
            allowsRefresh: presentation.allowsRefresh,
            phase: presentation.phase,
            intervalText: ClusterStatusDetails.interval(session.currentRefreshInterval),
            lastDurationMs: session.isEnabled ? session.snapshot?.durationMs : nil,
            failure: session.lastRefreshFailure
        ))
    }
}

/// The arrow, a spinner in its place while refreshing, and a small orange
/// mark on it after a failed refresh.
struct RefreshGlyph: View {
    let isRefreshing: Bool
    let failed: Bool

    var body: some View {
        if isRefreshing {
            ProgressView()
                .controlSize(.small)
        } else {
            Image(systemName: "arrow.clockwise")
                .overlay(alignment: .topTrailing) {
                    if failed {
                        Circle()
                            .fill(StatusTone.warning.color)
                            .frame(width: 6, height: 6)
                            .offset(x: 3, y: -2)
                    }
                }
        }
    }
}

enum RefreshButtonHelp {
    static func text(
        clusterName: String,
        allowsRefresh: Bool,
        phase: ClusterPresentation.Phase,
        intervalText: String,
        lastDurationMs: Int?,
        failure: RefreshFailure?
    ) -> String {
        guard allowsRefresh else {
            switch phase {
            case .off:
                return "\(clusterName) monitoring is off"
            case .signingIn, .queued:
                return "Available once the sign-in finishes"
            case .checking:
                return "A check for an open session is already running"
            default:
                return "Sign in to \(clusterName) to refresh"
            }
        }
        var parts = ["Refresh \(clusterName) now (⌘R)"]
        if let failure {
            parts.append("the last refresh failed: \(failure.message)")
        } else if let lastDurationMs, lastDurationMs > 0 {
            parts.append("the last took \(RefreshTiming.secondsText(lastDurationMs))")
        }
        parts.append("refreshes every \(intervalText)")
        return parts.joined(separator: " · ")
    }
}

// MARK: - Overview status

/// The overview's status control in one line: "2 live", "1 of 2 live",
/// "None live", or "Monitoring off" with every cluster switched off.
struct OverviewStatusSummary: Equatable {
    struct Cluster: Equatable {
        let isEnabled: Bool
        let isLive: Bool
        /// Live, but Slurm itself is failing (the orange dot).
        let isDegraded: Bool
    }

    let text: String
    let tint: Color

    init(_ clusters: [Cluster]) {
        let enabled = clusters.filter(\.isEnabled)
        let live = enabled.filter(\.isLive)
        if enabled.isEmpty {
            text = "Monitoring off"
            tint = .gray
        } else if live.count == enabled.count {
            text = "\(live.count) live"
            tint = live.contains(where: \.isDegraded) ? .orange : .green
        } else if live.isEmpty {
            text = "None live"
            tint = .gray
        } else {
            text = "\(live.count) of \(enabled.count) live"
            tint = .orange
        }
    }
}

extension OverviewStatusSummary {
    @MainActor
    init(sessions: [ClusterSession]) {
        self.init(sessions.map { session in
            let phase = session.presentation.phase
            return Cluster(isEnabled: session.isEnabled, isLive: phase == .live, isDegraded: phase == .live && session.schedulerIssue != nil)
        })
    }
}

/// The overview's status control: every cluster's state, the age of its
/// figures and its one action (Connect, Turn on, Resume) in the popover.
struct OverviewStatusControl: View {
    @ObservedObject var model: AppModel

    @Environment(\.signInFlow) private var signInFlow
    @State private var isPresented = false

    var body: some View {
        let summary = OverviewStatusSummary(sessions: model.sessions)
        Button {
            isPresented.toggle()
        } label: {
            StatusDotLabel(text: summary.text, color: summary.tint)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Clusters")
                .accessibilityValue(summary.text)
        }
        .help("Each cluster's state, how old its figures are, and what it needs")
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            OverviewStatusPopover(model: model, signInFlow: signInFlow) {
                isPresented = false
            }
        }
    }
}

struct OverviewStatusPopover: View {
    @ObservedObject var model: AppModel
    let signInFlow: SignInFlow?
    let dismiss: () -> Void

    @FocusState private var restsHere: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: Spacing.item, verticalSpacing: Spacing.item) {
                ForEach(model.sessions) { session in
                    OverviewStatusRow(model: model, session: session, now: context.date) { action in
                        dismiss()
                        DispatchQueue.main.async {
                            perform(action, on: session)
                        }
                    }
                }
            }
        }
        .padding(Spacing.groupLarge)
        .frame(minWidth: 320, alignment: .leading)
        .focusable()
        .focusEffectDisabled()
        .focused($restsHere)
        .onAppear {
            restsHere = true
        }
    }

    /// The same calls as the overview's blocks and the sidebar make.
    private func perform(_ action: ClusterPresentation.Action, on session: ClusterSession) {
        switch action {
        case .connect:
            signInFlow?.connect([session.id])
        case .turnOn:
            session.isEnabled = true
        case .resume:
            if session.isPaused {
                session.togglePause()
            }
        }
    }
}

private struct OverviewStatusRow: View {
    let model: AppModel
    @ObservedObject var session: ClusterSession
    let now: Date
    let perform: (ClusterPresentation.Action) -> Void

    var body: some View {
        let status = ToolbarStatus(session: session)
        let presentation = session.presentation
        GridRow {
            ClusterBadge(profile: session.profile, size: 18)
            Text(session.displayName)
                .font(AppFont.bodyEmphasised)
            StatusDotLabel(text: status.text(now: now), color: status.tint, showsProgress: status.showsProgress)
                .monospacedDigit()
            Group {
                switch presentation.primaryAction {
                case .connect?:
                    // No Return shortcut: a stray Return must never send a
                    // Duo push.
                    Button("Connect") { perform(.connect) }
                case .turnOn?:
                    Button("Turn on") { perform(.turnOn) }
                        .disabled(model.isAnyLoginActive)
                case .resume?:
                    Button("Resume") { perform(.resume) }
                case nil:
                    Color.clear.frame(width: 1, height: 1)
                }
            }
            .gridColumnAlignment(.trailing)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(session.displayName)
    }
}
