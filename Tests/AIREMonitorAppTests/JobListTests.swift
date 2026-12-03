import Foundation
import HPCCore
import Testing
@testable import AIREMonitorApp

// The one job list's rules (Jobs page and the overview's "My jobs"):
// sections, orders, header sorting, the filter, which columns fit, and the
// summary line. Times are fixed dates so every expectation is exact.

private let aire = ClusterProfile.aire

/// Seconds and their compact wording, typed up front: a literal table of
/// sums takes the type checker too long.
private let compactDurations: [(Int, String)] = [
    (45, "45 s"), (60, "1 min"), (2220, "37 min"), (3600, "1 h"), (18_180, "5 h 03"),
    (84_060, "23 h 21"), (86_400, "1 day"), (100_859, "1 day 4 h"), (259_200, "3 days"), (-5, "0 s")
]
private let calder = ClusterProfile.calder

/// 2026-10-12 12:00:00 UTC, the "now" of these tests.
private let now = Date(timeIntervalSince1970: 1_791_806_400)

private func iso(_ offset: TimeInterval) -> String {
    let formatter = ISO8601DateFormatter()
    return formatter.string(from: now.addingTimeInterval(offset))
}

private func running(
    _ id: String,
    name: String = "train",
    partition: String = "gpu",
    node: String = "gpu003",
    elapsed: String = "1:00:00",
    limit: String = "1-00:00:00",
    endsIn: TimeInterval? = nil,
    gpus: String? = "cpu=8,gres/gpu=1,gres/gpu:nvidia_h200=1"
) -> Job {
    Job(
        jobId: id, partition: partition, name: name, state: "RUNNING",
        elapsed: elapsed, timeLimit: limit, nodes: "1", reasonOrNodeList: node,
        submitTime: iso(-86_400), endTime: endsIn.map(iso),
        nodeList: node, allocTres: gpus
    )
}

private func pending(
    _ id: String,
    name: String = "queued",
    partition: String = "gpu",
    reason: String = "(Priority)",
    submittedAgo: TimeInterval? = 3600
) -> Job {
    Job(
        jobId: id, partition: partition, name: name, state: "PENDING",
        elapsed: "0:00", timeLimit: "4:00:00", nodes: "1", reasonOrNodeList: reason,
        submitTime: submittedAgo.map { iso(-$0) }
    )
}

private func items(_ jobs: [Job], profile: ClusterProfile = aire, usage: [String: JobUsageSummary] = [:], collectedAt: Date? = now) -> [JobListItem] {
    JobListItem.items(for: jobs, profile: profile, usage: usage, collectedAt: collectedAt)
}

private func usage(_ id: String, gpu: Double?, cpusBusy: Double = 4, memoryMB: Double = 8192) -> JobUsageSummary {
    JobUsageSummary(displayID: id, sampledAt: now, nodes: [
        JobNodeUsage(
            jobID: id, displayID: id, node: "gpu003",
            cpusAllocated: 8, cpusBusy: cpusBusy,
            memoryUsedMB: memoryMB, memoryChargedMB: nil, memoryPeakMB: nil, memoryLimitMB: 16384,
            gpuIndices: gpu == nil ? [] : [0],
            gpus: gpu.map { [GPUUsage(index: 0, name: "NVIDIA H200", utilizationPercent: $0, memoryActivityPercent: nil, memoryUsedMB: 1000, memoryTotalMB: 141_000, powerWatts: nil, powerLimitWatts: nil, temperatureC: nil)] } ?? [],
            note: nil
        )
    ])
}

@Suite("Job list: sections")
struct JobListSectionTests {
    @Test("Running, then Pending with held jobs at its end, then Other; empty sections left out")
    func sectionOrder() {
        let jobs = [
            pending("30", reason: "(JobHeldUser)", submittedAgo: 9000),
            pending("31", submittedAgo: 600),
            running("10", endsIn: 3600),
            Job(jobId: "40", partition: "nodes", name: "paused", state: "SUSPENDED", elapsed: "2:00", timeLimit: "1:00:00", nodes: "1", reasonOrNodeList: "node010")
        ]
        let sections = JobListSection.sections(items(jobs))
        #expect(sections.map(\.kind) == [.running, .pending, .other])
        #expect(sections.map(\.title) == ["Running", "Pending", "Other"])
        // The held job waited longest but cannot start: it goes after 31.
        #expect(sections[1].items.map(\.job.jobId) == ["31", "30"])

        // Reversed, the time order still keeps held jobs last; and without
        // submit times too.
        let reversed = JobListSection.sections(items(jobs), sort: JobListSort(column: .time, ascending: false))
        #expect(reversed[1].items.map(\.job.jobId) == ["31", "30"])
        let undated = JobListSection.sections(items([pending("5", reason: "(JobHeldUser)", submittedAgo: nil), pending("90", submittedAgo: nil)]))
        #expect(undated[0].items.map(\.job.jobId) == ["90", "5"])

        let onlyPending = JobListSection.sections(items([pending("31")]))
        #expect(onlyPending.map(\.kind) == [.pending])
        #expect(JobListSection.sections([]).isEmpty)
    }

    @Test("A section header counts array tasks, and says so when rows stand for many jobs")
    func countText() {
        let remainder = Job(
            jobId: "8248307", partition: "gpu", name: "pack", state: "PENDING",
            elapsed: "0:00", timeLimit: "4:00:00", nodes: "1", reasonOrNodeList: "(Priority)",
            submitTime: iso(-60), arrayJobID: 8248307, arrayPendingTasks: "2-60", pendingTaskCount: 59
        )
        let sections = JobListSection.sections(items([remainder, pending("9"), running("8")]))
        #expect(sections[0].countText == "1")
        #expect(sections[1].jobCount == 60)
        #expect(sections[1].countText == "60 in 2 rows")
    }
}

@Suite("Job list: order")
struct JobListOrderTests {
    @Test("By default running jobs that end soonest come first")
    func soonestEndFirst() {
        let jobs = [running("1", endsIn: 7200), running("2", endsIn: 600), running("3", endsIn: 3600)]
        let section = JobListSection.sections(items(jobs))[0]
        #expect(section.items.map(\.job.jobId) == ["2", "3", "1"])
    }

    @Test("Without Slurm's end time, the end is the limit left when the snapshot was taken")
    func endFromLimitLeft() {
        // 23 h 30 of a day elapsed: ends 30 min after collection.
        let late = running("1", elapsed: "23:30:00", limit: "1-00:00:00")
        let early = running("2", elapsed: "1:00:00", limit: "1-00:00:00")
        let built = items([early, late])
        #expect(built.first { $0.job.jobId == "1" }?.endDate == now.addingTimeInterval(1800))
        #expect(JobListSection.sections(built)[0].items.map(\.job.jobId) == ["1", "2"])
        // No collection time and no end time: no end, sorted last.
        let unknown = items([early, running("3", endsIn: 60)], collectedAt: nil)
        #expect(unknown.first { $0.job.jobId == "2" }?.endDate == nil)
        #expect(JobListSection.sections(unknown)[0].items.map(\.job.jobId) == ["3", "2"])
    }

    @Test("By default pending jobs that have waited longest come first")
    func longestWaitingFirst() {
        let jobs = [pending("1", submittedAgo: 60), pending("2", submittedAgo: 7200), pending("3", submittedAgo: 600), pending("4", submittedAgo: nil)]
        let section = JobListSection.sections(items(jobs))[0]
        #expect(section.items.map(\.job.jobId) == ["2", "3", "1", "4"])
    }

    @Test("A header click sorts by that column; a second click reverses it")
    func headerToggle() {
        var sort = JobListSort.default
        #expect(sort == JobListSort(column: .time, ascending: true))
        sort = sort.toggled(.job)
        #expect(sort == JobListSort(column: .job, ascending: true))
        sort = sort.toggled(.job)
        #expect(sort == JobListSort(column: .job, ascending: false))
        sort = sort.toggled(.time)
        #expect(sort == JobListSort(column: .time, ascending: true))

        let jobs = [running("1", name: "beta", endsIn: 60), running("2", name: "Alpha", endsIn: 120), running("3", name: "gamma 10", endsIn: 180), running("4", name: "gamma 9", endsIn: 240)]
        let byName = JobListSection.sections(items(jobs), sort: JobListSort(column: .job, ascending: true))[0]
        #expect(byName.items.map(\.job.name) == ["Alpha", "beta", "gamma 9", "gamma 10"])
        let reversed = JobListSection.sections(items(jobs), sort: JobListSort(column: .job, ascending: false))[0]
        #expect(reversed.items.map(\.job.name) == ["gamma 10", "gamma 9", "beta", "Alpha"])
        let latestEnd = JobListSection.sections(items(jobs), sort: JobListSort(column: .time, ascending: false))[0]
        #expect(latestEnd.items.map(\.job.jobId) == ["4", "3", "2", "1"])
    }

    @Test("Sorting by usage keeps jobs without a sample last in both directions")
    func usageMissingLast() {
        let jobs = [running("1", endsIn: 60), running("2", endsIn: 120), running("3", endsIn: 180)]
        let samples = ["1": usage("1", gpu: 90), "3": usage("3", gpu: 10)]
        let up = JobListSection.sections(items(jobs, usage: samples), sort: JobListSort(column: .usage, ascending: true))[0]
        #expect(up.items.map(\.job.jobId) == ["3", "1", "2"])
        let down = JobListSection.sections(items(jobs, usage: samples), sort: JobListSort(column: .usage, ascending: false))[0]
        #expect(down.items.map(\.job.jobId) == ["1", "3", "2"])
    }

    @Test("Equal keys fall back to the default order, then the job id")
    func tieBreaks() {
        let jobs = [running("12", name: "same", endsIn: 600), running("9", name: "same", endsIn: 600), running("3", name: "same", endsIn: 60)]
        let byName = JobListSection.sections(items(jobs), sort: JobListSort(column: .job, ascending: true))[0]
        #expect(byName.items.map(\.job.jobId) == ["3", "9", "12"])
    }

    @Test("Usage is only kept for jobs on nodes")
    func usageOnlyOnNodes() {
        let built = items([running("1"), pending("2")], usage: ["1": usage("1", gpu: 50), "2": usage("2", gpu: 50)])
        #expect(built.first { $0.job.jobId == "1" }?.usage?.gpuPercent == 50)
        #expect(built.first { $0.job.jobId == "2" }?.usage == nil)
    }
}

@Suite("Job list: filter")
struct JobListFilterTests {
    private let jobs = items([
        running("8248307_0", name: "c3-d1a-pack", partition: "gpu"),
        pending("9863", name: "Résumé-dump", partition: "gpu_hopper", reason: "(JobHeldUser)"),
        pending("77", name: "tune", partition: "nodes")
    ])

    private func matching(_ text: String) -> [String] {
        jobs.filter(JobListFilter(text).matches).map(\.job.jobId)
    }

    @Test("Matches the name, id, partition or state, ignoring case and accents")
    func fields() {
        #expect(matching("") == ["8248307_0", "77", "9863"])
        #expect(matching("PACK") == ["8248307_0"])
        #expect(matching("8248307") == ["8248307_0"])
        #expect(matching("hopper") == ["9863"])
        #expect(matching("held") == ["9863"])
        #expect(matching("resume") == ["9863"])
        #expect(matching("running") == ["8248307_0"])
        // A held job is still Slurm's PENDING.
        #expect(matching("pending") == ["77", "9863"])
    }

    @Test("Every word must match")
    func allWords() {
        #expect(matching("gpu run") == ["8248307_0"])
        #expect(matching("gpu tune").isEmpty)
        #expect(JobListFilter("  ").isEmpty)
    }

    @Test("The filter applies before the sections: a section with no match goes")
    func sectionsFiltered() {
        let sections = JobListSection.sections(jobs, filter: "tune")
        #expect(sections.map(\.kind) == [.pending])
        #expect(sections[0].items.map(\.job.jobId) == ["77"])
    }
}

@Suite("Job list: columns")
struct JobListColumnTests {
    @Test("Columns drop in a fixed order when narrow: usage, then where")
    func dropOrder() {
        let all = JobListColumn.visible(forWidth: 2000, showsUsage: true, showsCluster: false)
        #expect(all == [.state, .job, .place, .time, .usage])
        let full = JobListColumn.requiredWidth(all)
        #expect(JobListColumn.visible(forWidth: full, showsUsage: true, showsCluster: false) == all)
        let noUsage = JobListColumn.visible(forWidth: full - 1, showsUsage: true, showsCluster: false)
        #expect(noUsage == [.state, .job, .place, .time])
        let narrow = JobListColumn.visible(forWidth: JobListColumn.requiredWidth(noUsage) - 1, showsUsage: true, showsCluster: false)
        #expect(narrow == [.state, .job, .time])
        // Never fewer: state, job and time stay however narrow.
        #expect(JobListColumn.visible(forWidth: 10, showsUsage: true, showsCluster: false) == [.state, .job, .time])
    }

    @Test("Usage only while sampling; the cluster column only across clusters, and it never drops")
    func optionalColumns() {
        #expect(!JobListColumn.visible(forWidth: 2000, showsUsage: false, showsCluster: false).contains(.usage))
        let overview = JobListColumn.visible(forWidth: 2000, showsUsage: true, showsCluster: true)
        #expect(overview == [.state, .cluster, .job, .place, .time, .usage])
        #expect(JobListColumn.visible(forWidth: 10, showsUsage: true, showsCluster: true) == [.state, .cluster, .job, .time])
    }

    @Test("Fixed columns keep their width; where takes 40 % of the rest up to 300 pt, the job column the rest")
    func widths() {
        let wide = JobListLayout(width: 1180, showsUsage: true, showsCluster: false)
        #expect(wide.columns == [.state, .job, .place, .time, .usage])
        #expect(wide.width(of: .state) == 92 && wide.width(of: .time) == 156 && wide.width(of: .usage) == 132)
        #expect(wide.width(of: .place) == 294)
        // Every pixel accounted for: columns, gaps and insets fill the row.
        let total = wide.columns.reduce(0) { $0 + wide.width(of: $1) } + 4 * JobListColumn.spacing + 2 * JobListColumn.rowInset
        #expect(total == 1180)
        let huge = JobListLayout(width: 2400, showsUsage: false, showsCluster: false)
        #expect(huge.width(of: .place) == JobListColumn.placeMaximumWidth)
        let narrow = JobListLayout(width: 620, showsUsage: true, showsCluster: false)
        #expect(narrow.columns == [.state, .job, .place, .time])
        #expect(narrow.width(of: .place) == 128 && narrow.width(of: .job) == 192)
        // Below the minimum the columns keep their minimums.
        let tiny = JobListLayout(width: 100, showsUsage: false, showsCluster: false)
        #expect(tiny.width(of: .job) == JobListColumn.job.width)
    }

    @Test("The Jobs page at the minimum window keeps where; usage drops")
    @MainActor
    func minimumWindow() {
        // The detail column at the minimum window, inside the page margins.
        let width = ContentView.minimumDetailSize.width - 2 * Spacing.pageMargin
        #expect(JobListColumn.visible(forWidth: width, showsUsage: true, showsCluster: false) == [.state, .job, .place, .time])
    }
}

@Suite("Job list: row wording")
struct JobListRowTests {
    @Test("The row menu starts with the job it acts on, a long name shortened in its middle")
    func menuTitle() {
        #expect(JobListFormat.menuTitle(for: running("8248307", name: "train-llama")) == "train-llama · 8248307")
        #expect(JobListFormat.menuTitle(for: Job(jobId: "12", state: "RUNNING", reasonOrNodeList: "gpu001")) == "Job 12")
        let long = running("9", name: "sweep-baseline-lr0.001-batch256-seed42-epochs300-score")
        let title = JobListFormat.menuTitle(for: long)
        #expect(title == "sweep-baseline-lr0.0…d42-epochs300-score · 9")
        #expect(title.count == 40 + " · 9".count)
        #expect(JobListFormat.middleShortened("abcdef", to: 6) == "abcdef")
        #expect(JobListFormat.middleShortened("abcdefg", to: 6) == "abc…fg")
    }

    @Test("A state word that only repeats its section's header is not toned")
    func stateWordTone() {
        let list = items([
            running("1"),
            Job(jobId: "2", partition: "gpu", state: "COMPLETING", reasonOrNodeList: "gpu001", nodeList: "gpu001"),
            pending("3"),
            pending("4", reason: "(JobHeldUser)"),
            Job(jobId: "5", partition: "gpu", state: "FAILED", reasonOrNodeList: "gpu001"),
            pending("6", reason: "(DependencyNeverSatisfied)")
        ])
        func repeats(_ id: String, _ section: JobListSection.Kind?) -> Bool? {
            list.first { $0.job.jobId == id }?.stateWordRepeatsHeader(in: section)
        }
        #expect(repeats("1", .running) == true)
        #expect(repeats("2", .running) == false, "Completing says more than the Running header")
        #expect(repeats("3", .pending) == true)
        #expect(repeats("4", .pending) == false, "Held says more than the Pending header")
        #expect(repeats("6", .pending) == false, "Won't start says more than the Pending header")
        #expect(repeats("5", .other) == false)
        // A list without headers (the overview): plain running and pending.
        #expect(repeats("1", nil) == true && repeats("3", nil) == true)
        #expect(repeats("2", nil) == false && repeats("4", nil) == false && repeats("5", nil) == false)
        #expect(repeats("6", nil) == false)
    }

    @Test("One tone per job: running green, queued a hollow secondary ring, held and never-starting orange")
    func jobTone() {
        let queued = JobRow(job: pending("1", reason: "(Priority)"), profile: .aire)
        #expect(queued.slurmState == .pending)
        #expect(queued.statusColor == AppColor.textSecondary)
        #expect(queued.statusIsHollow)
        #expect(queued.statusText == "Pending")

        let held = JobRow(job: pending("2", reason: "(JobHeldUser)"), profile: .aire)
        #expect(held.slurmState == .held)
        #expect(held.statusColor == StatusTone.warning.color)
        #expect(!held.statusIsHollow)
        #expect(held.statusText == "Held")
        #expect(held.statusHelp == "PENDING — Held by you — release it with scontrol release")

        let never = JobRow(job: pending("3", reason: "(DependencyNeverSatisfied)"), profile: .aire)
        #expect(never.slurmState == .neverStarts)
        #expect(never.statusColor == StatusTone.warning.color)
        #expect(!never.statusIsHollow)
        #expect(never.statusText == "Won't start")
        #expect(never.statusHelp.hasSuffix("Its dependency can never be satisfied — cancel or fix it"))

        let run = JobRow(job: running("4"), profile: .aire)
        #expect(run.slurmState == .running)
        #expect(run.statusColor == .green)
        #expect(!run.statusIsHollow)

        // A requeued job held after a launch failure is held, not queued.
        let requeued = Job(jobId: "5", partition: "gpu", state: "REQUEUED", reasonOrNodeList: "(launch failed requeued held)")
        #expect(SlurmState(job: requeued) == .held)
        // A running job's reason column holds its node list, never a hold.
        let onHoldNode = Job(jobId: "6", partition: "gpu", state: "RUNNING", reasonOrNodeList: "gpu-hold-01", nodeList: "gpu-hold-01")
        #expect(SlurmState(job: onHoldNode) == .running)
    }

    @Test("Walltime reads elapsed of limit, warning from 90 %")
    func walltime() {
        let wall = JobWalltime(elapsed: "23:21:00", limit: "1-00:00:00")
        #expect(wall.text == "23 h 21 of 1 day")
        #expect(wall.isNearLimit)
        #expect(abs((wall.fraction ?? 0) - 23.35 / 24) < 0.0001)
        let early = JobWalltime(elapsed: "21:35:00", limit: "1-00:00:00")
        #expect(!early.isNearLimit)
        let edge = JobWalltime(elapsed: "21:36:00", limit: "1-00:00:00")
        #expect(edge.isNearLimit)
        let unlimited = JobWalltime(elapsed: "5:00", limit: "infinite")
        #expect(unlimited.text == "5 min · no limit")
        #expect(unlimited.fraction == nil)
        #expect(!unlimited.isNearLimit)
    }

    @Test("Where: partition and node for a running job, the reason for a queued one")
    func place() {
        let built = items([running("1", partition: "gpu", node: "gpu003"), pending("2", reason: "(Dependency)")])
        #expect(built.first { $0.job.jobId == "1" }?.placeText == "gpu · gpu003")
        #expect(built.first { $0.job.jobId == "2" }?.placeText == "Waiting for another job to finish")
        #expect(built.first { $0.job.jobId == "2" }?.waitedText(now: now) == "waiting 1 h")
        #expect(built.first { $0.job.jobId == "1" }?.waitedText(now: now) == nil)
    }

    @Test("State words: held jobs read Held")
    func stateWords() {
        let built = items([pending("1", reason: "(JobHeldAdmin)"), pending("2"), running("3")])
        #expect(built.map(\.stateWord) == ["Running", "Pending", "Held"])
    }

    @Test("Compact durations", arguments: compactDurations)
    func durations(seconds: Int, expected: String) {
        #expect(JobListFormat.duration(seconds: seconds) == expected)
    }

    @Test("Usage figures: percent with no decimals, a dash without one")
    func usageFigures() {
        let figures = JobUsageFigures(usage("1", gpu: 91.6, cpusBusy: 12, memoryMB: 4096))
        #expect(JobUsageFigures.text(figures.gpuPercent) == "92%")
        // 12 busy of 8 allocated caps at 100 %.
        #expect(JobUsageFigures.text(figures.cpuPercent) == "100%")
        #expect(JobUsageFigures.text(figures.memoryPercent) == "25%")
        #expect(JobUsageFigures.text(nil) == "—")
        let cpuOnly = JobUsageFigures(usage("2", gpu: nil, cpusBusy: 2))
        #expect(cpuOnly.gpuPercent == nil)
        #expect(cpuOnly.sortValue == 25)
    }
}

@Suite("Job list: keyboard")
struct JobListNavigationTests {
    @Test("Arrows move one row in display order across sections, without wrapping")
    func arrows() {
        let sections = JobListSection.sections(items([running("1", endsIn: 60), running("2", endsIn: 120), pending("3")]))
        let order = JobListNavigation.order(of: sections)
        #expect(order.map(\.jobID) == ["1", "2", "3"])
        #expect(JobListNavigation.moved(nil, by: 1, in: order)?.jobID == "1")
        #expect(JobListNavigation.moved(nil, by: -1, in: order)?.jobID == "3")
        #expect(JobListNavigation.moved(order[1], by: 1, in: order)?.jobID == "3")
        #expect(JobListNavigation.moved(order[2], by: 1, in: order)?.jobID == "3")
        #expect(JobListNavigation.moved(order[0], by: -1, in: order)?.jobID == "1")
        // A selection no longer listed (filtered out, or gone) starts over.
        let gone = JobReference(clusterID: aire.id, jobID: "99")
        #expect(JobListNavigation.moved(gone, by: 1, in: order)?.jobID == "1")
        #expect(JobListNavigation.moved(nil, by: 1, in: []) == nil)
    }

    @Test("Ids name the cluster: the same Slurm id on two clusters is two rows")
    func idsAcrossClusters() {
        let a = items([running("42")], profile: aire)
        let c = items([running("42")], profile: calder)
        #expect(a[0].id != c[0].id)
        #expect(a[0].id == JobReference(clusterID: aire.id, jobID: "42"))
    }
}

@Suite("Jobs summary line")
struct JobsSummaryLineTests {
    @Test("Running, pending and held apart, as JobQueueCounts counts them")
    func counts() {
        let jobs = [running("1"), running("2"), pending("3"), pending("4", reason: "(JobHeldUser)"), pending("5", reason: "(Dependency)")]
        let line = JobsSummaryLine(items: items(jobs))
        #expect(line.counts == JobQueueCounts(jobs: jobs))
        #expect(line.counts.running == 2 && line.counts.pending == 2 && line.counts.held == 1)
    }

    @Test("GPUs the running jobs hold, per model and never added across models")
    func gpus() {
        let h200 = running("1", gpus: "cpu=8,gres/gpu=2,gres/gpu:nvidia_h200=2")
        let h200b = running("2", gpus: "gres/gpu:nvidia_h200=1")
        let l40 = running("3", gpus: "gres/gpu:nvidia_l40=1")
        let queued = Job(jobId: "4", partition: "gpu", state: "PENDING", reasonOrNodeList: "(Priority)", reqTres: "gres/gpu=8")
        let single = JobsSummaryLine(items: items([h200, h200b, queued], profile: calder))
        #expect(single.gpuFigure == "3")
        #expect(single.gpuLabel == "H200 GPUs held")
        let mixed = JobsSummaryLine(items: items([h200, l40], profile: calder))
        #expect(mixed.gpuFigure == "2 + 1")
        #expect(mixed.gpuLabel == "H200 + L40 GPUs held")
        let none = JobsSummaryLine(items: items([running("5", gpus: nil)]))
        #expect(none.gpuFigure == "0")
        #expect(none.gpuLabel == "GPUs held")
    }

    @Test("The soonest end among running jobs, as a time from now")
    func soonestEnd() {
        let line = JobsSummaryLine(items: items([running("1", name: "long", endsIn: 7200), running("2", name: "short", endsIn: 37 * 60 + 20)]))
        #expect(line.soonestEndJobName == "short")
        #expect(line.soonestEndFigure(now: now) == "in 37 min")
        #expect(line.soonestEndFigure(now: now.addingTimeInterval(3000)) == "now")
        #expect(JobsSummaryLine(items: items([pending("3")])).soonestEndFigure(now: now) == "—")
    }

    @Test("No job in the queue: no summary line, and the queue chart only while its window has points")
    func pageHeader() {
        let busy = JobsPageHeader(hasJobs: true, historyHasPoints: true)
        #expect(busy.showsSummary && busy.showsQueueHistory)
        // With jobs, the chart stays (as its caption alone).
        let busyNoPoints = JobsPageHeader(hasJobs: true, historyHasPoints: false)
        #expect(busyNoPoints.showsSummary && busyNoPoints.showsQueueHistory)
        let emptyWithHistory = JobsPageHeader(hasJobs: false, historyHasPoints: true)
        #expect(!emptyWithHistory.showsSummary && emptyWithHistory.showsQueueHistory)
        let empty = JobsPageHeader(hasJobs: false, historyHasPoints: false)
        #expect(!empty.showsSummary && !empty.showsQueueHistory)
    }
}

@Suite("Job inspector rows")
struct JobInspectorFieldTests {
    @Test("Resources and Paths leave out rows without a value, and a section left with none")
    func missingValues() {
        let bare = Job(jobId: "5", partition: "gpu", state: "RUNNING", nodes: "1", reasonOrNodeList: "gpu001", workDir: " ", nodeList: "gpu001")
        let resources = JobInspectorContent.resourceFields(for: bare, row: JobRow(job: bare, profile: aire), runningSiblings: [])
        #expect(resources.map(\.label) == ["Partition", "Node list", "Nodes"])
        #expect(JobInspectorContent.pathFields(for: bare).isEmpty, "no path at all: the section goes")

        let full = Job(
            jobId: "6", partition: "gpu", state: "RUNNING", nodes: "1", reasonOrNodeList: "gpu001",
            workDir: "/home/u/run", command: "/home/u/run/job.sh", stdoutPath: "/home/u/run/out.log",
            nodeList: "gpu001", numCpus: 8, numTasks: 1, reqTres: "cpu=8,gres/gpu=1", allocTres: "cpu=8,gres/gpu=1"
        )
        let fullResources = JobInspectorContent.resourceFields(for: full, row: JobRow(job: full, profile: aire), runningSiblings: [])
        #expect(fullResources.map(\.label) == ["Partition", "Node list", "Nodes", "CPUs", "GPUs", "Tasks", "Requested TRES", "Allocated TRES"])
        #expect(fullResources.first { $0.label == "CPUs" }?.value == "8")
        // Stderr is not reported: its row goes, the others stay.
        #expect(JobInspectorContent.pathFields(for: full).map(\.label) == ["Work directory", "Command", "Stdout"])
        #expect(InspectorField.present("Gres", "") == nil)
        #expect(InspectorField.present("Gres", "gpu:1")?.value == "gpu:1")
    }
}

@Suite("Inspector width rule")
struct InspectorWidthRuleTests {
    @Test("Narrowing the window across the minimum closes the inspector; growing never does")
    @MainActor
    func narrowing() {
        let minimum = ContentView.minimumWidthWithInspector
        #expect(minimum == 1200)
        #expect(InspectorWidthRule.closesInspector(isShown: true, from: 1220, to: 1199, minimum: minimum))
        #expect(!InspectorWidthRule.closesInspector(isShown: true, from: 1220, to: 1200, minimum: minimum))
        // AppKit growing the window to make room: never a reason to close.
        #expect(!InspectorWidthRule.closesInspector(isShown: true, from: 880, to: 1220, minimum: minimum))
        // Already narrow (the window is being grown in steps): not closed.
        #expect(!InspectorWidthRule.closesInspector(isShown: true, from: 1100, to: 1000, minimum: minimum))
        #expect(!InspectorWidthRule.closesInspector(isShown: false, from: 1440, to: 900, minimum: minimum))
    }
}

@Suite("Jobs page state")
@MainActor
struct JobsPageStateTests {
    @Test("A selected job's copy follows the queue and stays once it leaves; outcomes of gone jobs go")
    func sightingAndPruning() {
        let state = ClusterDashboardState()
        let first = running("1")
        let second = pending("2")
        state.selectJob("1", in: [first, second], now: now)
        #expect(state.selectedJobID == "1")
        #expect(state.selectedJobSighting?.job == first)
        state.cancelStatus["2"] = .sent
        state.cancelStatus["9"] = .failed("scancel: error")
        state.noteJobs([first, second], now: now.addingTimeInterval(60))
        #expect(state.selectedJobSighting?.at == now.addingTimeInterval(60))
        #expect(state.cancelStatus.keys.sorted() == ["2"])
        // The job leaves the queue: the selection and its last copy stay.
        state.noteJobs([second], now: now.addingTimeInterval(120))
        #expect(state.selectedJobID == "1")
        #expect(state.selectedJobSighting?.at == now.addingTimeInterval(60))
        // Selecting a job no longer listed keeps no stale copy of another.
        state.selectJob("77", in: [second])
        #expect(state.selectedJobSighting == nil)
        state.selectJob(nil, in: [second])
        #expect(state.selectedJobID == nil)
    }
}

@Suite("Cancel wording")
struct JobCancelWordingTests {
    @Test("A job is cancelled by id; a pending array remainder only its queued tasks")
    func wording() {
        let plain = JobCancelWording(job: running("8248690", name: "train"), clusterName: "AIRE", runningSiblings: [])
        #expect(plain.title == "Cancel AIRE job 8248690?")
        #expect(plain.message == "Cancel job 8248690 train? This runs scancel on AIRE only.")
        #expect(plain.actionTitle == "Cancel job")
        #expect(plain.menuTitle == "Cancel Job…")
        #expect(plain.keepTitle == "Keep job")
        let remainder = Job(
            jobId: "8248307", partition: "gpu", name: "pack", state: "PENDING",
            elapsed: "0:00", timeLimit: "4:00:00", nodes: "1", reasonOrNodeList: "(Priority)",
            arrayJobID: 8248307, arrayPendingTasks: "2-5", pendingTaskCount: 4
        )
        let tasks = (0..<6).map { Job(jobId: "8248307_\($0)", state: "RUNNING", arrayJobID: 8248307) }
        let array = JobCancelWording(job: remainder, clusterName: "AIRE", runningSiblings: tasks)
        #expect(array.title == "Cancel the queued tasks of AIRE array 8248307?")
        #expect(array.actionTitle == "Cancel queued tasks")
        #expect(array.menuTitle == "Cancel Queued Tasks…")
        #expect(array.message.contains("scancel --state=PENDING 8248307"))
        #expect(array.message.contains("Running tasks (8248307_0, 8248307_1, 8248307_2, 8248307_3 and 2 more) keep running."))
        #expect(JobCancelWording.statusText(.sent, clusterName: "AIRE") == "scancel sent to AIRE — the job list refreshes shortly")
    }

    @Test("A cancel is sent only for a job the queue still lists, and never twice at once")
    func gate() {
        let job = running("8248690", name: "train")
        let other = pending("8248700")
        #expect(JobCancelGate.decide(job, listed: [job, other], status: nil) == .send)
        // A failed or sent cancel can be asked again while the job is listed.
        #expect(JobCancelGate.decide(job, listed: [job], status: .failed("scancel: error")) == .send)
        #expect(JobCancelGate.decide(job, listed: [job], status: .sent) == .send)
        #expect(JobCancelGate.decide(job, listed: [job], status: .cancelling) == .alreadyCancelling)
        // The job left while the dialog was up, or there is no snapshot.
        #expect(JobCancelGate.decide(job, listed: [other], status: nil) == .gone)
        #expect(JobCancelGate.decide(job, listed: [], status: nil) == .gone)
        #expect(JobCancelGate.goneMessage(job) == "Job 8248690 is no longer in the queue; nothing was sent.")
    }
}

@Suite("Job rows for VoiceOver")
struct JobRowSpokenTests {
    @Test("One sentence: where it runs or why it waits, then its time")
    func sentences() {
        let now = Date()
        let run = items([running("1")]).first!
        #expect(run.spokenSentence(clusterName: nil, now: now).hasPrefix("Running in gpu on "))
        let queued = items([pending("2", reason: "(Resources)")]).first!
        let sentence = queued.spokenSentence(clusterName: "AIRE", now: now)
        #expect(sentence.hasPrefix("Pending on AIRE in gpu, waiting for free resources"))
        #expect(!sentence.contains("·"))
    }
}
