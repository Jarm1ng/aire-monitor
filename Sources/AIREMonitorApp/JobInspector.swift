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
/// does the same. It stays in its place on a page without an inspector
/// (Storage, Files, Terminal), dimmed: a customisable toolbar keeps its
/// items where the user put them.
struct InspectorToggleButton: View {
    @ObservedObject var inspector: InspectorPresentation
    var isAvailable = true

    var body: some View {
        Button {
            withAnimation(AppMotion.inspector) {
                inspector.isPresented.toggle()
            }
        } label: {
            Label(inspector.isPresented && isAvailable ? "Hide inspector" : "Show inspector", systemImage: "sidebar.trailing")
        }
        .disabled(!isAvailable)
        .help(help)
    }

    private var help: String {
        guard isAvailable else {
            return "The inspector shows a job on Jobs and a node on Capacity"
        }
        return inspector.isPresented ? "Hide the inspector (⌥⌘I)" : "Show the inspector (⌥⌘I)"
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
        let details = session.scheduling
        let finished = details.finishedJobs.rows ?? []
        Group {
            if let jobID, let resolved = resolve(jobID, in: jobs, finished: finished) {
                let now = Date()
                JobInspectorContent(
                    profile: session.profile,
                    job: resolved.job,
                    isGone: resolved.isGone,
                    lastSeen: resolved.isGone ? dashboard.selectedJobSighting?.at : nil,
                    finalRecord: resolved.isGone ? finished.first { $0.jobId == resolved.job.jobId } : nil,
                    priority: resolved.isGone ? nil : details.priority(of: resolved.job),
                    priorityAnsweredAt: details.priorities.answeredAt,
                    maintenance: resolved.isGone ? nil : MaintenanceConflict.conflicts(
                        jobs: [resolved.job],
                        windows: ReservationSchedule.windows(details.reservations.rows ?? [], now: now),
                        nodes: session.snapshot?.nodes ?? [],
                        now: now
                    )[resolved.job.jobId],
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

    /// The live job, the copy last seen before it left the queue, or the
    /// record of one that ended (the Finished section).
    private func resolve(_ id: String, in jobs: [Job], finished: [FinishedJob]) -> (job: Job, isGone: Bool)? {
        if let live = jobs.first(where: { $0.jobId == id }) {
            return (live, false)
        }
        if let sighting = dashboard.selectedJobSighting, sighting.job.jobId == id {
            return (sighting.job, true)
        }
        if let record = finished.first(where: { $0.jobId == id }) {
            return (record.asJob, true)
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
    /// The job's record from Slurm's accounting once it left the queue.
    var finalRecord: FinishedJob?
    /// A queued job's priority and its parts (sprio), when known.
    var priority: JobPriority?
    var priorityAnsweredAt: Date?
    /// A queued job that cannot finish before the next maintenance window.
    var maintenance: MaintenanceConflict?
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
                if let finalRecord {
                    FinalRecordNote(record: finalRecord)
                } else if isGone {
                    goneNote
                }
                actionsSection
                Divider()
                timeline(row)
                if row.state.occupiesNodes && !isGone && !job.isArrayRemainder {
                    Divider()
                    usageSection
                }
                // Rows with no value are left out, and a section left with
                // none goes too; the timeline keeps its rows.
                let breakdown = row.state.isPending ? priority.flatMap(PriorityBreakdown.init) : nil
                // sprio's figure replaces squeue's when the parts are known.
                let schedulingFields = JobSchedulingText.fields(for: job, isPending: row.state.isPending)
                    .filter { breakdown == nil || $0.label != "Priority" }
                if !schedulingFields.isEmpty || breakdown != nil || maintenance != nil {
                    Divider()
                    InspectorSection("Scheduling") {
                        if let maintenance {
                            Label(maintenance.sentence(limit: job.timeLimit), systemImage: "wrench.and.screwdriver")
                                .font(AppFont.caption)
                                .legibleForeground(StatusTone.warning.color)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let breakdown {
                            InspectorRow(label: "Priority") {
                                PriorityBreakdownView(breakdown: breakdown, answeredAt: priorityAnsweredAt)
                            }
                        }
                        ForEach(schedulingFields) { field in
                            InspectorRow(label: field.label, value: field.value, help: field.help, monospaced: field.monospaced)
                        }
                    }
                }
                let resourceFields = Self.resourceFields(for: job, row: row, runningSiblings: runningSiblings)
                if !resourceFields.isEmpty {
                    Divider()
                    InspectorSection("Resources") {
                        ForEach(resourceFields) { field in
                            InspectorRow(label: field.label, value: field.value, help: field.help, monospaced: field.monospaced)
                        }
                    }
                }
                let pathFields = Self.pathFields(for: job)
                if !pathFields.isEmpty {
                    Divider()
                    InspectorSection("Paths") {
                        ForEach(pathFields) { field in
                            InspectorPathRow(label: field.label, value: field.value, help: field.help)
                        }
                    }
                }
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
            if let finalRecord {
                StatusDotLabel(text: finalRecord.outcome.word, color: finalRecord.outcome.tone.color)
                    .help(finalRecord.outcome.help)
            } else {
                StatusDotLabel(
                    text: isGone ? "Gone" : row.statusText,
                    color: isGone ? AppColor.unavailable : row.statusColor,
                    isHollow: !isGone && row.statusIsHollow
                )
                .help(isGone ? "No longer in the queue; last state \(job.state)" : row.statusHelp)
            }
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
        .animation(AppMotion.banner, value: cancelStatus)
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
        // A job that left the queue (its last sighting, or a finished
        // record) has nothing to cancel, whatever the actions say.
        .disabled(isGone || !actions.canCancel(job))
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
                // A duration, in the body font: the monospaced identifier
                // font draws "3 h" with a full-cell space.
                InspectorRow(label: "Time limit", value: formatSlurmTimeLimit(job.timeLimit), help: job.timeLimit, monospaced: false)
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
                                color: walltime.isNearLimit ? AppColor.warningFill : AppColor.inUse,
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

    /// The Resources rows that have a value.
    nonisolated static func resourceFields(for job: Job, row: JobRow, runningSiblings: [Job]) -> [InspectorField] {
        var fields: [InspectorField?] = []
        if let reason = row.reason {
            fields.append(.present("Reason", reason.explanation, help: "Slurm reason: \(reason.raw)", monospaced: false))
        }
        fields.append(.present("Partition", job.partition))
        // %R is a node list only for jobs on nodes; for a queued job it is
        // the reason shown above.
        fields.append(.present("Node list", row.nodeListText))
        fields.append(.present(job.isArrayRemainder ? "Nodes per task" : "Nodes", job.nodes))
        fields.append(.present(job.isArrayRemainder ? "CPUs per task" : "CPUs", job.numCpus.map(String.init)))
        if let gpu = row.gpu {
            fields.append(.present(job.isArrayRemainder ? "GPUs per task" : "GPUs", gpu.summary, monospaced: false))
        }
        fields.append(.present("Memory", JobSchedulingText.memory(job), monospaced: false))
        // Slurm's --cpus-per-task. On an array remainder "CPUs per task"
        // above already names each array task's CPUs.
        fields.append(.present(
            job.isArrayRemainder ? "CPUs per Slurm task" : "CPUs per task",
            job.cpusPerTask.map(String.init),
            help: "Slurm's --cpus-per-task"
        ))
        fields.append(.present(slurmTasksLabel(for: job), job.numTasks.map(String.init), help: slurmTasksHelp(for: job)))
        if job.arrayJobID != nil || job.isArrayRemainder {
            fields.append(.present("Array", job.arrayJobID.map(String.init) ?? job.jobId))
            if job.isArrayRemainder {
                fields.append(.present("Queued tasks", queuedTasksText(job), monospaced: false))
                fields.append(.present(
                    "Running tasks",
                    runningSiblings.isEmpty ? "none right now" : JobCancelWording.list(runningSiblings, limit: 8),
                    monospaced: false
                ))
            }
        }
        fields.append(.present("Requested TRES", job.reqTres))
        fields.append(.present("Allocated TRES", job.allocTres))
        fields.append(.present("TRES per node", job.tresPerNode))
        return fields.compactMap { $0 }
    }

    nonisolated private static func queuedTasksText(_ job: Job) -> String {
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

    /// The Paths rows that have a value.
    nonisolated static func pathFields(for job: Job) -> [InspectorField] {
        let outputHelp = job.isArrayRemainder ? "Each task writes its own file; %a is the task id." : nil
        let fields: [InspectorField?] = [
            .present("Work directory", job.workDir),
            .present("Command", job.command),
            .present(outputLabel("Stdout", for: job), outputPath(job.stdoutPath, for: job), help: outputHelp),
            .present(outputLabel("Stderr", for: job), outputPath(job.stderrPath, for: job), help: outputHelp)
        ]
        return fields.compactMap { $0 }
    }

    /// Slurm expands `%a` in a pending remainder's output path to NO_VAL
    /// (4294967294); show the per-task template instead of a path that will
    /// never exist.
    nonisolated private static func outputPath(_ path: String?, for job: Job) -> String? {
        guard job.isArrayRemainder, let path else {
            return path
        }
        return path.replacingOccurrences(of: "4294967294", with: "%a")
    }

    nonisolated private static func outputLabel(_ base: String, for job: Job) -> String {
        job.isArrayRemainder ? "\(base) (per task)" : base
    }
}

/// One label and value of an inspector section. A row whose value is
/// missing is left out instead of drawing a dash, and a section left with
/// no row is left out too.
struct InspectorField: Equatable, Identifiable, Sendable {
    let label: String
    let value: String
    var help: String?
    var monospaced = true

    var id: String { label }

    /// The field, or nil when `value` is missing (nil or blank).
    static func present(_ label: String, _ value: String?, help: String? = nil, monospaced: Bool = true) -> InspectorField? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return InspectorField(label: label, value: value, help: help, monospaced: monospaced)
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
