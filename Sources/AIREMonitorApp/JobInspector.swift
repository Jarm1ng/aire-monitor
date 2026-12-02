import AppKit
import HPCCore
import SwiftUI

// The inspector: the system's trailing column, 320 to 400 pt, shown from
// the toolbar (⌥⌘I) or by selecting a job. It replaces the modal job
// sheet: it follows the selection, and with nothing selected it says so in
// one line.

/// Whether the window's inspector is shown, and which job the overview
/// shows in it (a cluster page shows its own selection). One object on the
/// model, so deep links (notifications, the menu bar) can open it.
@MainActor
final class InspectorPresentation: ObservableObject {
    @Published var isPresented = false
    /// The job selected in the overview's "My jobs".
    @Published var overviewJob: JobReference?

    static let minimumWidth: CGFloat = 320
    static let idealWidth: CGFloat = 340
    static let maximumWidth: CGFloat = 400
}

extension View {
    /// The window's inspector on this page, at the inspector's widths.
    /// The page also tells the window whether it shows one
    /// (`InspectorShownKey`), for the window's width rule.
    func dashboardInspector<Content: View>(isPresented: Binding<Bool>, @ViewBuilder content: () -> Content) -> some View {
        inspector(isPresented: isPresented) {
            content()
                .inspectorColumnWidth(
                    min: InspectorPresentation.minimumWidth,
                    ideal: InspectorPresentation.idealWidth,
                    max: InspectorPresentation.maximumWidth
                )
        }
        .preference(key: InspectorShownKey.self, value: isPresented.wrappedValue)
    }
}

/// Whether the page on screen shows the inspector. Opening it on a window
/// at its minimum width makes the window grow (AppKit's split view does
/// that); narrowing the window below the page's minimum plus the
/// inspector's closes it (`InspectorWidthRule`).
struct InspectorShownKey: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

/// The toolbar's inspector button. ⌥⌘I is View > Show Inspector, which
/// does the same.
struct InspectorToggleButton: View {
    @ObservedObject var inspector: InspectorPresentation

    var body: some View {
        Button {
            withAnimation(AppMotion.ease) {
                inspector.isPresented.toggle()
            }
        } label: {
            Label(inspector.isPresented ? "Hide Inspector" : "Show Inspector", systemImage: "sidebar.trailing")
        }
        .help(inspector.isPresented ? "Hide the inspector (⌥⌘I)" : "Show the inspector (⌥⌘I)")
    }
}

// MARK: - Content

/// One job in the inspector, from its cluster's session: the current
/// snapshot's version while it is queued, the last-seen copy once it left.
struct JobInspector: View {
    @ObservedObject var session: ClusterSession
    @ObservedObject var dashboard: ClusterDashboardState
    let jobID: String?
    let actions: JobActions
    @Binding var isSampling: Bool

    var body: some View {
        let jobs = session.snapshot?.jobs ?? []
        Group {
            if let jobID, let resolved = resolve(jobID, in: jobs) {
                JobInspectorContent(
                    profile: session.profile,
                    job: resolved.job,
                    isGone: resolved.isGone,
                    lastSeen: resolved.isGone ? dashboard.selectedJobSighting?.at : nil,
                    runningSiblings: JobsDashboard.runningSiblings(of: resolved.job, in: jobs),
                    usage: session.jobUsage[resolved.job.jobId],
                    usageSeries: session.jobUsageHistory.series(for: resolved.job.jobId),
                    cancelStatus: dashboard.cancelStatus[resolved.job.jobId],
                    actions: actions,
                    isSampling: $isSampling
                )
                // A new job starts at the top, not at the old one's scroll.
                .id(JobReference(clusterID: session.id, jobID: resolved.job.jobId))
            } else {
                JobInspectorPlaceholder(text: jobID == nil ? "No job selected" : "This job is no longer listed")
            }
        }
        .onChange(of: jobs) { _, newJobs in
            dashboard.noteJobs(newJobs)
        }
    }

    /// The live job, or the copy last seen before it left the queue.
    private func resolve(_ id: String, in jobs: [Job]) -> (job: Job, isGone: Bool)? {
        if let live = jobs.first(where: { $0.jobId == id }) {
            return (live, false)
        }
        if let sighting = dashboard.selectedJobSighting, sighting.job.jobId == id {
            return (sighting.job, true)
        }
        return nil
    }
}

/// The inspector's one line when there is nothing to show.
struct JobInspectorPlaceholder: View {
    let text: String

    var body: some View {
        Text(text)
            .font(AppFont.body)
            .foregroundStyle(AppColor.textSecondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(Spacing.groupLarge)
    }
}

/// The sections: header, actions, timeline, usage, resources, paths.
struct JobInspectorContent: View {
    let profile: ClusterProfile
    let job: Job
    var isGone = false
    var lastSeen: Date?
    var runningSiblings: [Job] = []
    var usage: JobUsageSummary?
    var usageSeries: [JobUsagePoint] = []
    var cancelStatus: JobCancelStatus?
    let actions: JobActions
    @Binding var isSampling: Bool

    @Environment(\.colorScheme) private var colorScheme

    private var row: JobRow { JobRow(job: job, profile: profile) }

    var body: some View {
        let row = self.row
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.groupLarge) {
                header(row)
                if isGone {
                    goneNote
                }
                actionsSection
                Divider()
                timeline(row)
                if row.state.occupiesNodes && !isGone && !job.isArrayRemainder {
                    Divider()
                    usageSection
                }
                Divider()
                resources(row)
                Divider()
                paths
            }
            .padding(Spacing.groupLarge)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Job \(job.displayJobID) details")
    }

    // MARK: Header

    private func header(_ row: JobRow) -> some View {
        VStack(alignment: .leading, spacing: Spacing.iconToLabel) {
            Text(job.name.isEmpty ? missingValuePlaceholder : job.name)
                .font(AppFont.sectionTitle)
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .help(job.name)
            HStack(spacing: Spacing.iconToLabel) {
                Text(job.displayJobID)
                    .font(AppFont.identifier)
                    .foregroundStyle(AppColor.textSecondary)
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("·")
                    .foregroundStyle(AppColor.textSecondary)
                ClusterBadge(profile: profile, size: 16)
                Text(profile.displayName)
                    .font(AppFont.supporting)
                    .lineLimit(1)
            }
            StatusDotLabel(
                text: isGone ? "Gone" : row.statusText,
                color: isGone ? AppColor.unavailable : row.statusColor
            )
            .help(isGone ? "No longer in the queue; last state \(job.state)" : row.statusHelp)
        }
        .accessibilityElement(children: .combine)
    }

    private var goneNote: some View {
        VStack(alignment: .leading, spacing: Spacing.hairline) {
            Label("No longer in the queue", systemImage: "tray")
                .font(AppFont.bodyEmphasised)
            Text(goneDetail)
                .font(AppFont.caption)
                .foregroundStyle(AppColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private var goneDetail: String {
        let seen = lastSeen.map { "Last seen \($0.formatted(date: .omitted, time: .shortened)), " } ?? ""
        return "\(seen)shown as it was then. It finished, was cancelled, or was removed; use sacct for its final state."
    }

    // MARK: Actions

    private var wording: JobCancelWording {
        JobCancelWording(job: job, clusterName: profile.displayName, runningSiblings: runningSiblings)
    }

    private var actionsSection: some View {
        VStack(alignment: .leading, spacing: Spacing.item) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Spacing.item) {
                    tailButton
                    browseButton
                    cancelButton
                }
                VStack(alignment: .leading, spacing: Spacing.item) {
                    HStack(spacing: Spacing.item) {
                        tailButton
                        browseButton
                    }
                    cancelButton
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            if let cancelStatus {
                HStack(spacing: Spacing.iconToLabel) {
                    if cancelStatus == .cancelling {
                        ProgressView()
                            .controlSize(.mini)
                    }
                    Text(JobCancelWording.statusText(cancelStatus, clusterName: profile.displayName))
                        .font(AppFont.caption)
                        .foregroundStyle(statusColor(cancelStatus))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                .transition(.opacity)
            }
        }
        .animation(AppMotion.ease, value: cancelStatus)
    }

    private func statusColor(_ status: JobCancelStatus) -> Color {
        if case .failed = status {
            return StatusTone.critical.color.legibleText(in: colorScheme)
        }
        return AppColor.textSecondary
    }

    private var tailButton: some View {
        Button {
            actions.tailOutput(job)
        } label: {
            Label("Tail output", systemImage: "text.alignleft")
        }
        .disabled(!actions.canTail(job))
        .help(actions.tailHelp(job))
    }

    private var browseButton: some View {
        Button {
            actions.browseWorkDir(job)
        } label: {
            Label("Browse workdir", systemImage: "folder")
        }
        .disabled(!actions.canBrowse(job))
        .help(actions.browseHelp(job))
    }

    private var cancelButton: some View {
        Button(role: .destructive) {
            actions.cancel(job)
        } label: {
            Label(cancelStatus == .cancelling ? "Cancelling…" : wording.actionTitle + "…", systemImage: "xmark.octagon")
        }
        .tint(.red)
        .disabled(!actions.canCancel(job))
        .help(isGone ? "This job is no longer in the queue" : wording.help)
        .accessibilityHint(wording.accessibilityHint)
    }

    // MARK: Timeline

    private func timeline(_ row: JobRow) -> some View {
        InspectorSection("Timeline") {
            InspectorTimestampRow(label: "Submitted", raw: job.submitTime)
            if row.state.isPending {
                // For a queued job Slurm's StartTime/EndTime are backfill
                // estimates, not facts; hidden when Slurm has none.
                if job.startTime != nil {
                    InspectorTimestampRow(label: "Expected start", raw: job.startTime, isEstimate: true)
                }
                if job.endTime != nil {
                    InspectorTimestampRow(label: "Expected end", raw: job.endTime, isEstimate: true)
                }
                InspectorRow(label: "Time limit", value: formatSlurmTimeLimit(job.timeLimit), help: job.timeLimit)
            } else {
                InspectorTimestampRow(label: "Started", raw: job.startTime)
                InspectorTimestampRow(label: row.state.occupiesNodes ? "Ends by" : "Ended", raw: job.endTime)
                let walltime = JobWalltime(elapsed: job.elapsed, limit: job.timeLimit)
                InspectorRow(label: "Walltime") {
                    VStack(alignment: .leading, spacing: Spacing.tight) {
                        Text(walltime.text)
                            .font(AppFont.supporting.monospacedDigit())
                            .foregroundStyle(walltime.isNearLimit ? StatusTone.warning.color.legibleText(in: colorScheme) : AppColor.textPrimary)
                        if walltime.fraction != nil {
                            CapsuleMeter(
                                fraction: walltime.fraction,
                                color: walltime.isNearLimit ? StatusTone.warning.color : AppColor.inUse,
                                height: MeterSize.row
                            )
                        }
                    }
                }
                .help("Elapsed \(job.elapsed) of \(job.timeLimit); the warning colour from 90 %")
            }
            InspectorRow(label: "Batch host", value: job.batchHost)
        }
    }

    // MARK: Usage

    private var usageSection: some View {
        InspectorSection("Usage") {
            VStack(alignment: .leading, spacing: Spacing.tight) {
                Toggle("Sample usage", isOn: $isSampling)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .font(AppFont.body)
                Text("Once a minute, read-only: nvidia-smi and the job's cgroup on its nodes.")
                    .font(AppFont.caption)
                    .foregroundStyle(AppColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .help("Once a minute, while a job of yours runs, the login node reaches its nodes over ssh (allowed only where you have a job) and reads nvidia-smi and the job's cgroup counters. Read-only: no job steps, nothing written; nvidia-smi runs for about a second inside the job's allocation.")

            if let usage {
                Label(usage.verdictText, systemImage: JobUsageTrend.verdictIcon(usage))
                    .font(AppFont.bodyEmphasised)
                    .foregroundStyle(JobUsageTrend.verdictColor(usage).legibleText(in: colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
                if let sustained = JobUsageTrend.sustainedText(usageSeries) {
                    Text(sustained)
                        .font(AppFont.caption)
                        .foregroundStyle(AppColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if usageSeries.count > 1 {
                    JobUsageTrendChart(trend: JobUsageTrend(series: usageSeries))
                        .frame(height: 120)
                }
                ForEach(usage.nodes) { node in
                    JobNodeUsageBlock(node: node)
                }
            } else {
                Text(isSampling
                     ? "Not sampled yet: the first sample arrives within about a minute of the job starting."
                     : "Sampling is off.")
                    .font(AppFont.caption)
                    .foregroundStyle(AppColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: Resources

    private func resources(_ row: JobRow) -> some View {
        InspectorSection("Resources") {
            if let reason = row.reason {
                InspectorRow(label: "Reason", value: reason.explanation, help: "Slurm reason: \(reason.raw)", monospaced: false)
            }
            InspectorRow(label: "Partition", value: job.partition)
            // %R is a node list only for jobs on nodes; for a queued job it
            // is the reason shown above.
            InspectorRow(label: "Node list", value: row.nodeListText)
            InspectorRow(label: job.isArrayRemainder ? "Nodes per task" : "Nodes", value: job.nodes)
            InspectorRow(label: job.isArrayRemainder ? "CPUs per task" : "CPUs", value: number(job.numCpus))
            if let gpu = row.gpu {
                InspectorRow(label: job.isArrayRemainder ? "GPUs per task" : "GPUs", value: gpu.summary, monospaced: false)
            }
            InspectorRow(label: JobInspectorContent.slurmTasksLabel(for: job), value: number(job.numTasks), help: JobInspectorContent.slurmTasksHelp(for: job))
            if job.arrayJobID != nil || job.isArrayRemainder {
                InspectorRow(label: "Array", value: job.arrayJobID.map(String.init) ?? job.jobId)
                if job.isArrayRemainder {
                    InspectorRow(label: "Queued tasks", value: queuedTasksText, monospaced: false)
                    InspectorRow(
                        label: "Running tasks",
                        value: runningSiblings.isEmpty ? "none right now" : JobCancelWording.list(runningSiblings, limit: 8),
                        monospaced: false
                    )
                }
            }
            InspectorRow(label: "Requested TRES", value: job.reqTres)
            InspectorRow(label: "Allocated TRES", value: job.allocTres)
            InspectorRow(label: "TRES per node", value: job.tresPerNode)
        }
    }

    private var queuedTasksText: String {
        var text = "\(job.arrayPendingTasks ?? missingValuePlaceholder) (\(pluralized(job.taskMultiplicity, "task")))"
        if let throttle = job.arrayThrottle {
            text += " · at most \(throttle) at once"
        }
        return text
    }

    /// Slurm's ntasks. For an array remainder it is per array task, so the
    /// bare word "Tasks" beside "Queued tasks 6" would contradict it.
    nonisolated static func slurmTasksLabel(for job: Job) -> String {
        job.isArrayRemainder ? "ntasks (per task)" : "Tasks"
    }

    nonisolated static func slurmTasksHelp(for job: Job) -> String? {
        guard job.isArrayRemainder else {
            return nil
        }
        return "Slurm's --ntasks for each array task; the array itself has \(pluralized(job.taskMultiplicity, "queued task"))."
    }

    // MARK: Paths

    private var paths: some View {
        InspectorSection("Paths") {
            InspectorPathRow(label: "Work directory", value: job.workDir)
            InspectorPathRow(label: "Command", value: job.command)
            InspectorPathRow(label: outputLabel("Stdout"), value: outputPath(job.stdoutPath), help: outputHelp)
            InspectorPathRow(label: outputLabel("Stderr"), value: outputPath(job.stderrPath), help: outputHelp)
        }
    }

    /// Slurm expands `%a` in a pending remainder's output path to NO_VAL
    /// (4294967294); show the per-task template instead of a path that will
    /// never exist.
    private func outputPath(_ path: String?) -> String? {
        guard job.isArrayRemainder, let path else {
            return path
        }
        return path.replacingOccurrences(of: "4294967294", with: "%a")
    }

    private func outputLabel(_ base: String) -> String {
        job.isArrayRemainder ? "\(base) (per task)" : base
    }

    private var outputHelp: String? {
        job.isArrayRemainder ? "Each task writes its own file; %a is the task id." : nil
    }
}

// MARK: - Inspector building blocks

/// A titled inspector section: no card (the inspector is its own column),
/// a small heading, rows under it.
struct InspectorSection<Content: View>: View {
    let title: String
    let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.item) {
            Text(title)
                .font(AppFont.bodyEmphasised)
                .accessibilityAddTraits(.isHeader)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// "Label   value": the label in caption on a fixed width, the value beside
/// it, selectable.
struct InspectorRow<Value: View>: View {
    let label: String
    let value: Value

    static var labelWidth: CGFloat { 96 }

    init(label: String, @ViewBuilder value: () -> Value) {
        self.label = label
        self.value = value()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.item) {
            Text(label)
                .font(AppFont.caption)
                .foregroundStyle(AppColor.textSecondary)
                .frame(width: Self.labelWidth, alignment: .leading)
            value
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }
}

extension InspectorRow where Value == InspectorValueText {
    init(label: String, value: String?, help: String? = nil, monospaced: Bool = true) {
        self.label = label
        self.value = InspectorValueText(value: value, help: help, monospaced: monospaced)
    }
}

/// A value as text: the identifier style for Slurm's own strings, the
/// body style for sentences; the placeholder when missing.
struct InspectorValueText: View {
    let value: String?
    var help: String?
    var monospaced = true

    var body: some View {
        Text(value.flatMap { $0.isEmpty ? nil : $0 } ?? missingValuePlaceholder)
            .font(monospaced ? AppFont.identifier : AppFont.supporting)
            .textSelection(.enabled)
            .lineLimit(4)
            .truncationMode(.middle)
            .fixedSize(horizontal: false, vertical: true)
            .help(help ?? "")
    }
}

/// A path or command: the label above, the value under it in full, and a
/// copy button.
struct InspectorPathRow: View {
    let label: String
    let value: String?
    var help: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.hairline) {
            Text(label)
                .font(AppFont.caption)
                .foregroundStyle(AppColor.textSecondary)
            HStack(alignment: .firstTextBaseline, spacing: Spacing.iconToLabel) {
                InspectorValueText(value: value, help: help)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let value, !value.isEmpty {
                    Button {
                        JobActions.copy(value)
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .buttonStyle(.borderless)
                    .help("Copy \(label.lowercased())")
                    .accessibilityLabel("Copy \(label.lowercased())")
                }
            }
        }
    }
}

/// A timestamp as a relative time ("41 min ago", "in 2 h") above the
/// absolute local time. Ticks on its own so the relative part never
/// freezes.
struct InspectorTimestampRow: View {
    let label: String
    let raw: String?
    /// A backfill estimate rather than a recorded time.
    var isEstimate = false

    var body: some View {
        if let raw, let date = SlurmTimestamp.parse(raw) {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                InspectorRow(label: label) {
                    VStack(alignment: .leading, spacing: Spacing.hairline) {
                        Text(SlurmTimestamp.distanceText(to: date, now: context.date))
                            .font(AppFont.supporting)
                        Text(date.formatted(date: .abbreviated, time: .standard))
                            .font(AppFont.caption.monospacedDigit())
                            .foregroundStyle(AppColor.textSecondary)
                            .textSelection(.enabled)
                    }
                }
                .help(isEstimate ? "Slurm's estimate; it moves as other jobs finish or arrive. Raw: \(raw)" : "Raw: \(raw)")
            }
        } else {
            InspectorRow(label: label, value: raw)
        }
    }
}
