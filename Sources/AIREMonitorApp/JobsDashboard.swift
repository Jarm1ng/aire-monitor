import HPCCore
import SwiftUI

/// One cluster's Jobs page: a summary line, the queue's recent history,
/// and one list of the jobs (Running, then Pending) with a column header
/// that sorts. Selecting a job shows it in the inspector. Everything is
/// scoped to `profile`: Slurm ids are only unique within one cluster.
struct JobsDashboard: View, Equatable {
    let profile: ClusterProfile
    let jobs: [Job]
    /// When the snapshot was taken: a running job's end without Slurm's
    /// end time is the limit left then.
    let collectedAt: Date?
    @ObservedObject var dashboard: ClusterDashboardState
    /// Not observed here: the summary line and the queue chart observe it
    /// themselves (`JobsPageTop`), so they follow every refresh while the
    /// page and its rows wait for a job to change.
    let session: ClusterSession
    let trendWindow: TrendWindow
    /// The last usage sample per job, and whether sampling is on (the
    /// Usage column shows only then).
    var usage: [String: JobUsageSummary] = [:]
    var isSampling = false
    /// The user's jobs that left the queue in the last 24 h
    /// (`FinishedJob.shown`), and whether that query is not answering.
    var finished: [FinishedJob] = []
    var finishedUnavailable = false
    /// Queued jobs that cannot finish before the next maintenance window.
    var maintenance: [String: MaintenanceConflict] = [:]
    let actions: JobActions
    /// Show the selected job in the inspector.
    var onOpen: () -> Void = {}

    @State private var listWidth: CGFloat = 0

    /// What the page draws from: the jobs, their usage, the window and
    /// whether sampling is on. Left out: the snapshot's time, which moves
    /// every refresh (the summary line follows it itself), and the actions,
    /// which act on the same session whichever closure carries them.
    nonisolated static func == (lhs: JobsDashboard, rhs: JobsDashboard) -> Bool {
        lhs.profile.id == rhs.profile.id && lhs.jobs == rhs.jobs && lhs.usage == rhs.usage
            && lhs.isSampling == rhs.isSampling && lhs.trendWindow == rhs.trendWindow
            && lhs.finished == rhs.finished && lhs.finishedUnavailable == rhs.finishedUnavailable
            && lhs.maintenance == rhs.maintenance && lhs.session === rhs.session
    }

    var body: some View {
        let _ = RenderCounter.tick("JobsDashboard")
        // Built once per render: states, GPU requests and dates are read
        // many times by the rows, the sort and the summary.
        let items = JobListItem.items(for: jobs, profile: profile, usage: usage, collectedAt: collectedAt, maintenance: maintenance)
        let finishedItems = JobListItem.finishedItems(finished, profile: profile)
        let sections = JobListSection.sections(items + finishedItems, sort: dashboard.jobSort, filter: dashboard.jobFilter)
        let layout = JobListLayout(width: listWidth, showsUsage: isSampling, showsCluster: false)

        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    JobsPageTop(session: session, window: trendWindow)

                    if items.isEmpty {
                        EmptyStateView(content: EmptyStateContent(
                            systemImage: "checkmark.circle",
                            title: "No jobs in the queue",
                            line: "Jobs you submit on \(profile.displayName) appear here after the next refresh."
                        )) { _ in }
                        .frame(minHeight: 200)
                    }
                    if !items.isEmpty || !finishedItems.isEmpty {
                        Section {
                            if sections.isEmpty {
                                Text("No job matches \u{201C}\(dashboard.jobFilter)\u{201D}.")
                                    .font(AppFont.body)
                                    .foregroundStyle(AppColor.textSecondary)
                                    .padding(.horizontal, JobListColumn.rowInset)
                                    .padding(.vertical, Spacing.group)
                            }
                            JobListRows(
                                sections: sections,
                                layout: layout,
                                selection: selection,
                                finishedExpanded: $dashboard.finishedJobsShown,
                                cancelStatus: { dashboard.cancelStatus[$0.job.jobId] },
                                onOpen: { _ in onOpen() },
                                onKeyboardMove: { id in
                                    withAnimation(AppMotion.selection) {
                                        proxy.scrollTo(id)
                                    }
                                },
                                menu: { item in
                                    JobRowMenu(item: item, actions: actions)
                                }
                            )
                        } header: {
                            JobListHeaderRow(layout: layout, sort: $dashboard.jobSort)
                                .background(AppColor.windowBackground)
                        }
                    }
                    if finishedUnavailable {
                        SchedulingUnavailableCaption(what: JobListSection.Kind.finished.title)
                            .padding(.horizontal, JobListColumn.rowInset)
                            .padding(.top, Spacing.group)
                    }
                }
                .background {
                    GeometryReader { geometry in
                        Color.clear.preference(key: JobListWidthKey.self, value: geometry.size.width)
                    }
                }
                .padding(.horizontal, Spacing.pageMargin)
                .padding(.bottom, Spacing.pageMargin)
            }
            .onPreferenceChange(JobListWidthKey.self) { width in
                if abs(width - listWidth) >= 1 {
                    listWidth = width
                }
            }
        }
    }

    /// The list's selection as the dashboard keeps it (a Slurm id), as the
    /// rows tag it (cluster and id).
    private var selection: Binding<JobReference?> {
        Binding(
            get: { dashboard.selectedJobID.map { JobReference(clusterID: profile.id, jobID: $0) } },
            set: { dashboard.selectJob($0?.jobID, in: jobs) }
        )
    }

    /// Running tasks of the same job array, named in the cancel dialog of
    /// the pending remainder so it is clear they keep running.
    nonisolated static func runningSiblings(of job: Job, in jobs: [Job]) -> [Job] {
        guard job.isArrayRemainder else {
            return []
        }
        let arrayID = job.arrayJobID.map(String.init) ?? job.jobId
        return jobs
            .filter { candidate in
                guard candidate.jobId != job.jobId, candidate.jobState.occupiesNodes else {
                    return false
                }
                if let candidateArray = candidate.arrayJobID {
                    return String(candidateArray) == arrayID
                }
                return candidate.jobId.hasPrefix("\(arrayID)_")
            }
            .sorted(by: jobDisplayOrder)
    }
}

private struct JobListWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

// MARK: - Above the list

/// The summary line and the queue's history above the list. It observes the
/// session itself: both follow every refresh (the soonest end moves with
/// the snapshot's time, the chart with each new point) without the page or
/// its rows re-rendering.
struct JobsPageTop: View {
    @ObservedObject var session: ClusterSession
    let window: TrendWindow

    var body: some View {
        let _ = RenderCounter.tick("JobsPageTop")
        let items = JobListItem.items(
            for: session.snapshot?.jobs ?? [],
            profile: session.profile,
            collectedAt: session.snapshot.flatMap { SlurmTimestamp.parse($0.collectedAt) }
        )
        let header = JobsPageHeader(
            hasJobs: !items.isEmpty,
            historyHasPoints: CaptionedTrendChart.drawsPlot(
                QueueHistoryChart.series(TrendTimeline.cached(for: session.history).slice(window))
            )
        )
        if header.showsSummary {
            JobsSummaryLineView(line: JobsSummaryLine(items: items))
                .equatable()
                .padding(.bottom, Spacing.groupLarge)
        }
        if header.showsQueueHistory {
            QueueHistoryChart(history: session.history, window: window)
                .padding(.bottom, Spacing.groupLarge)
        }
    }
}

// MARK: - Summary line

/// Running, Pending (and Held when any), the GPUs the running jobs hold,
/// and the soonest end: figures in the figure style, labels in caption,
/// hairlines between. Ticks each 30 s so "in 37 min" keeps moving.
struct JobsSummaryLineView: View, Equatable {
    let line: JobsSummaryLine

    var body: some View {
        let _ = RenderCounter.tick("JobsSummaryLineView")
        // On the minute, so its clock does not restart with each render.
        TimelineView(.everyMinute) { context in
            let figures = figures(now: context.date)
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: Spacing.groupLarge) {
                    figureRow(figures)
                }
                VStack(alignment: .leading, spacing: Spacing.group) {
                    HStack(alignment: .top, spacing: Spacing.groupLarge) {
                        figureRow(Array(figures.prefix(figures.count - 2)))
                    }
                    HStack(alignment: .top, spacing: Spacing.groupLarge) {
                        figureRow(Array(figures.suffix(2)))
                    }
                }
            }
        }
    }

    struct Figure: Identifiable {
        let label: String
        let value: String
        var help: String?
        var id: String { label }
    }

    private func figures(now: Date) -> [Figure] {
        var figures = [
            Figure(label: "Running", value: groupedNumber(line.counts.running), help: "Jobs on nodes now (array tasks counted individually)"),
            Figure(label: "Pending", value: groupedNumber(line.counts.pending), help: "Waiting for resources, priority or a dependency; held jobs are counted apart")
        ]
        if line.counts.held > 0 {
            figures.append(Figure(label: "Held", value: groupedNumber(line.counts.held), help: "Will not start until released"))
        }
        figures.append(Figure(label: line.gpuLabel, value: line.gpuFigure, help: "GPUs your running jobs hold, per model"))
        figures.append(Figure(
            label: "Soonest end",
            value: line.soonestEndFigure(now: now),
            help: line.soonestEndJobName.map { "\($0) reaches its time limit first" } ?? "No running job with a time limit"
        ))
        return figures
    }

    @ViewBuilder
    private func figureRow(_ figures: [Figure]) -> some View {
        ForEach(Array(figures.enumerated()), id: \.element.id) { index, figure in
            if index > 0 {
                Divider()
                    .frame(height: 36)
            }
            VStack(alignment: .leading, spacing: Spacing.hairline) {
                Text(figure.value)
                    .font(AppFont.figure)
                    .lineLimit(1)
                Text(figure.label)
                    .font(AppFont.caption)
                    .foregroundStyle(AppColor.textSecondary)
                    .lineLimit(1)
            }
            .fixedSize()
            .help(figure.help ?? "")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(figure.label)
            .accessibilityValue(figure.value)
        }
    }
}

// MARK: - Queue history

/// Running and queued jobs over the tab row's window, with its coverage as
/// a caption. History points record running and queued (pending and held
/// together).
struct QueueHistoryChart: View {
    let history: [TrendPoint]
    let window: TrendWindow

    var body: some View {
        let _ = RenderCounter.tick("QueueHistoryChart")
        let slice = TrendTimeline.cached(for: history).slice(window)
        let total = Self.series(slice)
        let running = slice.series { Double($0.runningJobs) }
        let queued = slice.series { Double($0.pendingJobs) }
        // Named for what the points hold: their pending count includes
        // held jobs (new points also keep the held count apart).
        let caption = "Running and queued jobs (queued counts pending and held together) · \(slice.coverageCaption(window, of: total))"
        VStack(alignment: .leading, spacing: Spacing.tight) {
            if CaptionedTrendChart.drawsPlot(total) {
                QueueTrendChart(running: running, queued: queued)
                    .frame(height: 104)
            }
            Text(caption)
                .font(AppFont.caption)
                .foregroundStyle(AppColor.textSecondary)
                .lineLimit(2)
                .help("Your running and queued jobs on this cluster at each refresh: queued counts pending and held jobs together, array tasks one by one.")
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Queue history")
        .accessibilityValue("Running: \(running.spokenSummary(isPercentage: false)). Queued: \(queued.spokenSummary(isPercentage: false)); \(caption)")
    }

    /// Every job in the queue at each point: whether the window has points.
    nonisolated static func series(_ slice: TrendSlice) -> TrendSeries {
        slice.series { Double($0.runningJobs + $0.pendingJobs) }
    }
}

/// Running and queued jobs as two lines over the window, a line's runs
/// never joined across a gap, on a count axis, with a legend.
struct QueueTrendChart: View {
    let running: TrendSeries
    let queued: TrendSeries

    nonisolated static func lines(running: TrendSeries, queued: TrendSeries) -> [ChartLine] {
        [line("Running", StatusTone.normal.color, running), line("Queued", AppColor.textSecondary, queued)]
    }

    nonisolated static func line(_ name: String, _ color: Color, _ series: TrendSeries) -> ChartLine {
        let runs = Dictionary(grouping: series.samples, by: \.segment)
            .sorted { $0.key < $1.key }
            .map { group in group.value.map { (date: $0.date, value: $0.value) } }
        return ChartLine(id: name, color: color, monotone: false, runs: runs)
    }

    var body: some View {
        let lines = Self.lines(running: running, queued: queued)
        let highest = (running.samples + queued.samples).map(\.value).max() ?? 1
        let domain = 0...max(highest * 1.15, 1)
        VStack(alignment: .leading, spacing: Spacing.iconToLabel) {
            GeometryReader { geometry in
                let valueTicks = AxisTicks.values(in: domain, desiredCount: 3, wholeNumbers: true)
                let labelWidth = valueTicks.map { ChartLabelMetrics.width(of: AxisTicks.label($0, among: valueTicks)) }.max() ?? 0
                let mapping = PlotMapping(
                    plot: ChartLabelMetrics.plot(in: geometry.size, trailing: labelWidth, timeLabels: true),
                    start: running.start,
                    end: running.end,
                    values: domain
                )
                ZStack(alignment: .topLeading) {
                    ChartAxes(
                        mapping: mapping,
                        timeTicks: AxisTicks.dates(from: running.start, to: running.end, desiredCount: 3),
                        valueTicks: valueTicks,
                        valueText: { AxisTicks.label($0, among: valueTicks) },
                        timeGridOpacity: Opacity.selectionStrong,
                        valueGridOpacity: Opacity.selection,
                        labelsAfterDashedLines: true
                    )
                    ForEach(lines) { line in
                        line.path(in: mapping)
                            .stroke(line.color, style: StrokeStyle(lineWidth: line.lineWidth, lineCap: .round, lineJoin: .round))
                    }
                }
            }
            ChartLegend(entries: lines.map { ($0.id, $0.color) })
        }
    }
}

// MARK: - Row model

/// One job prepared for display. Built once per render of the Jobs tab, so
/// cards and the table never re-parse TRES strings or states, and Equatable
/// so SwiftUI can skip cards whose job did not change.
struct JobRow: Identifiable, Equatable, Sendable {
    let job: Job
    let state: JobState
    let gpu: JobGPURequest?
    let isGPU: Bool
    let reason: SlurmPendingReason?

    var id: String { job.id }

    init(job: Job, profile: ClusterProfile) {
        self.job = job
        state = job.jobState
        gpu = job.gpuRequest
        isGPU = job.isGPUJob(on: profile, gpuRequest: gpu)
        reason = state.isPending ? SlurmPendingReason(job.reasonOrNodeList) : nil
    }

    /// Rows in the one display order every surface shares.
    static func rows(for jobs: [Job], profile: ClusterProfile) -> [JobRow] {
        jobs.sorted(by: jobDisplayOrder).map { JobRow(job: $0, profile: profile) }
    }

    var isHeld: Bool { reason?.isHeld ?? false }

    /// Jobs this row stands for: the queued task count of an array
    /// remainder, otherwise 1.
    var multiplicity: Int { job.taskMultiplicity }

    /// GPUs this row holds or asks for (per task × tasks for a remainder).
    var gpuCount: Int { (gpu?.count ?? 0) * multiplicity }

    /// The one tone decision (`SlurmState(job:)`): running green, an
    /// ordinary queued job a hollow ring in the secondary colour, a held job
    /// and one that will never start orange.
    var slurmState: SlurmState { SlurmState(job: job) }

    /// Slurm's state in words ("Timeout", "Out of memory"), except "Held"
    /// and "Won't start": neither starts however much capacity frees up,
    /// so neither may look like an ordinary queued job.
    var statusText: String {
        switch slurmState {
        case .held, .neverStarts:
            return slurmState.label
        default:
            return state.label
        }
    }

    var statusColor: Color {
        slurmState.color
    }

    var statusIsHollow: Bool {
        slurmState.isHollow
    }

    var statusHelp: String {
        if let reason, slurmState == .held || slurmState == .neverStarts {
            return "\(job.state) — \(reason.explanation)"
        }
        return job.state
    }

    /// Node list for jobs on nodes; nil for queued jobs, whose `%R` column
    /// is a reason, not a node list.
    var nodeListText: String? {
        if let list = job.nodeList, !list.isEmpty {
            return list
        }
        if state.occupiesNodes, !job.reasonOrNodeList.isEmpty {
            return job.reasonOrNodeList
        }
        return nil
    }

    /// "1 GPU", "2 × H200", or "1 × H200 per task" for an array remainder.
    var gpuText: String? {
        guard let gpu else {
            return isGPU ? "GPU" : nil
        }
        return job.isArrayRemainder ? "\(gpu.summary) per task" : gpu.summary
    }

    var accessibilitySummary: String {
        var parts = [statusText, "partition \(job.partition)"]
        if job.isArrayRemainder {
            parts.append(pluralized(multiplicity, "queued task"))
        }
        if state.occupiesNodes {
            parts.append("elapsed \(elapsedText(job.elapsed))")
        } else if let reason {
            parts.append(reason.explanation)
        }
        if let gpuText {
            parts.append(gpuText)
        }
        return parts.joined(separator: ", ")
    }
}

// MARK: - GPU job detection

extension Job {
    /// Single source of truth for "is this a GPU job" on the Jobs tab.
    ///
    /// The TRES strings are authoritative and cluster-neutral. Without them
    /// (older caches, or a job squeue reported without details) the cluster
    /// profile's partition roles decide, and only partitions the profile does
    /// not know fall back to the historical "name contains gpu" heuristic —
    /// which still catches AIRE's `gpu` and Calder's `calder-gpu-hopper`.
    func isGPUJob(on profile: ClusterProfile) -> Bool {
        isGPUJob(on: profile, gpuRequest: gpuRequest)
    }

    /// Same rule with an already-parsed GPU request (TRES parsing is the
    /// expensive part).
    func isGPUJob(on profile: ClusterProfile, gpuRequest: JobGPURequest?) -> Bool {
        if gpuRequest != nil {
            return true
        }
        // A pending job may list several candidate partitions ("gpu,nodes").
        let candidates = partition
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return candidates.contains { name in
            if let role = profile.role(forPartition: name) {
                return role == .gpu
            }
            return name.lowercased().contains("gpu")
        }
    }
}
