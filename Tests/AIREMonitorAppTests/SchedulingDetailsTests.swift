import Foundation
import HPCCore
import Testing
@testable import AIREMonitorApp

// Scheduling details (`--scheduling`): when each query is asked, what each
// place shows, and the words for it. All data invented.

private let t0 = Date(timeIntervalSince1970: 1_790_000_000)

private func statuses(_ outcome: String, _ queries: [SchedulingQuery] = SchedulingQuery.allCases) -> [String: SchedulingQueryStatus] {
    Dictionary(uniqueKeysWithValues: queries.map { ($0.rawValue, SchedulingQueryStatus(status: outcome)) })
}

/// The cluster's own clock, as Slurm prints times and the lines show them.
private var clusterCalendar: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = SlurmTimestamp.clusterTimeZone
    return calendar
}

private let british = Locale(identifier: "en_GB")

private func clusterTime(_ text: String) -> Date {
    SlurmTimestamp.parse(text)!
}

/// A cluster time as the locale writes a short time ("08:00", "8:00").
private func clock(_ text: String) -> String {
    clusterTime(text).formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: british, calendar: clusterCalendar,
                                                 timeZone: clusterCalendar.timeZone))
}

@Suite("Scheduling · when each query is asked")
struct SchedulingScheduleTests {
    private let base: [SchedulingQuery] = [.reservations, .finishedJobs, .fairShare]

    /// One refresh as the session runs it: the queries due count as asked
    /// when it starts; it ends `duration` later with `statuses` (nil: the
    /// round trip failed).
    @discardableResult
    private func refresh(
        _ schedule: inout SchedulingSchedule,
        at now: Date,
        manual: Bool = false,
        statuses outcome: String?,
        duration: TimeInterval = 5
    ) -> [SchedulingQuery] {
        let asked = schedule.queriesDue(now: now, manual: manual, hasPendingJobs: false)
        schedule.noteAsked(asked, at: now)
        schedule.record(outcome.map { statuses($0) }, asked: asked, at: now + duration)
        return asked
    }

    @Test("At first every query; priorities only while a job is queued")
    func first() {
        let schedule = SchedulingSchedule()
        #expect(schedule.queriesDue(now: t0, manual: false, hasPendingJobs: false) == base)
        #expect(schedule.queriesDue(now: t0, manual: false, hasPendingJobs: true) == SchedulingQuery.allCases)
    }

    @Test("Every 5 minutes from when the refresh started, never on the refreshes between")
    func interval() {
        var schedule = SchedulingSchedule()
        refresh(&schedule, at: t0, statuses: "ok", duration: 25)
        for seconds in [10.0, 60, 299] {
            #expect(schedule.queriesDue(now: t0 + seconds, manual: false, hasPendingJobs: false).isEmpty, "at \(seconds) s")
        }
        #expect(schedule.queriesDue(now: t0 + 300, manual: false, hasPendingJobs: false) == base,
                "300 s after the start, not after the answer")
    }

    @Test("Ten failed refreshes 10 s apart: each query asked exactly once")
    func tenFailures() {
        var schedule = SchedulingSchedule()
        var asked: [SchedulingQuery: Int] = [:]
        for index in 0..<10 {
            for query in refresh(&schedule, at: t0 + Double(index) * 10, statuses: nil) {
                asked[query, default: 0] += 1
            }
        }
        #expect(asked == [.reservations: 1, .finishedJobs: 1, .fairShare: 1])
    }

    @Test("An hour of failed refreshes: asked at 0, 300 and 600 s, then not before 2,400 s")
    func hourOfFailures() {
        var schedule = SchedulingSchedule()
        var times: [TimeInterval] = []
        for second in stride(from: 0.0, to: 3600, by: 10) {
            if refresh(&schedule, at: t0 + second, statuses: nil).contains(.reservations) {
                times.append(second)
            }
        }
        #expect(times == [0, 300, 600, 2400])
        #expect(zip(times.dropFirst(), times).map { $0 - $1 } == [300, 300, 1800])
    }

    @Test("Asked even when the round trip never ends: a superseded refresh still used its due time")
    func superseded() {
        var schedule = SchedulingSchedule()
        let asked = schedule.queriesDue(now: t0, manual: false, hasPendingJobs: false)
        schedule.noteAsked(asked, at: t0)
        // No record: the refresh was superseded before it ended.
        #expect(schedule.queriesDue(now: t0 + 10, manual: false, hasPendingJobs: false).isEmpty)
        #expect(schedule.queriesDue(now: t0 + 300, manual: false, hasPendingJobs: false) == base)
    }

    @Test("A manual refresh asks, but not within 30 s of the last ask, and not while backing off")
    func manual() {
        var schedule = SchedulingSchedule()
        refresh(&schedule, at: t0, statuses: "ok")
        #expect(schedule.queriesDue(now: t0 + 10, manual: true, hasPendingJobs: false).isEmpty)
        #expect(schedule.queriesDue(now: t0 + 30, manual: true, hasPendingJobs: false) == base)
        var failing = SchedulingSchedule()
        for index in 0..<3 {
            refresh(&failing, at: t0 + Double(index) * 300, statuses: "failed")
        }
        #expect(failing.queriesDue(now: t0 + 900, manual: true, hasPendingJobs: false).isEmpty)
    }

    @Test("After a sign-in every query is due once, used up when the refresh carrying them starts")
    func signIn() {
        var schedule = SchedulingSchedule()
        for index in 0..<3 {
            refresh(&schedule, at: t0 + Double(index) * 300, statuses: "failed")
        }
        #expect(schedule.isBackingOff(.reservations))
        schedule.noteSignIn()
        #expect(!schedule.isBackingOff(.reservations), "a new session starts fresh")
        // Due at once, though asked 10 s ago...
        #expect(refresh(&schedule, at: t0 + 610, statuses: nil) == base)
        // ...and once only, though that refresh failed.
        #expect(schedule.queriesDue(now: t0 + 620, manual: false, hasPendingJobs: false).isEmpty)
        #expect(schedule.queriesDue(now: t0 + 910, manual: false, hasPendingJobs: false) == base, "then every 5 minutes")
    }

    @Test("Three due times without an answer: every 30 minutes until it answers again", arguments: [
        "failed", "timeout", "missing", "no-timeout", "cut", "something new", nil
    ] as [String?])
    func backoff(outcome: String?) {
        var schedule = SchedulingSchedule()
        for index in 0..<3 {
            #expect(refresh(&schedule, at: t0 + Double(index) * 300, statuses: outcome) == base)
        }
        #expect(schedule.isBackingOff(.reservations))
        #expect(schedule.queriesDue(now: t0 + 600 + 1799, manual: false, hasPendingJobs: false).isEmpty)
        #expect(refresh(&schedule, at: t0 + 600 + 1800, statuses: "ok") == base)
        #expect(!schedule.isBackingOff(.reservations))
        #expect(schedule.queriesDue(now: t0 + 600 + 2100, manual: false, hasPendingJobs: false) == base, "every 5 minutes again")
    }

    @Test("Each query backs off on its own")
    func perQuery() {
        var schedule = SchedulingSchedule()
        for index in 0..<3 {
            let now = t0 + Double(index) * 300
            let asked = schedule.queriesDue(now: now, manual: false, hasPendingJobs: false)
            schedule.noteAsked(asked, at: now)
            var mixed = statuses("ok", base)
            mixed[SchedulingQuery.finishedJobs.rawValue] = SchedulingQueryStatus(status: "timeout")
            schedule.record(mixed, asked: asked, at: now + 5)
        }
        #expect(schedule.queriesDue(now: t0 + 900, manual: false, hasPendingJobs: false) == [.reservations, .fairShare])
    }

    @Test("Skipped for time: it did not run, so it is asked again a minute after the skip")
    func budget() {
        var schedule = SchedulingSchedule()
        refresh(&schedule, at: t0, statuses: "budget", duration: 20)
        #expect(schedule.queriesDue(now: t0 + 79, manual: false, hasPendingJobs: false).isEmpty)
        #expect(schedule.queriesDue(now: t0 + 80, manual: false, hasPendingJobs: false) == base)
        #expect(!schedule.isBackingOff(.reservations), "a skip is not a failure")
    }
}

@Suite("Scheduling · what each place shows")
struct SchedulingDetailsMergeTests {
    private func snapshot(_ outcome: String, reservations: [Reservation]? = nil) -> ClusterSnapshot {
        ClusterSnapshot(collectedAt: "x", scheduling: statuses(outcome), reservations: reservations)
    }

    private let maintenance = Reservation(name: "maint", startTime: "2026-10-14T08:00:00", endTime: "2026-10-14T18:00:00", flags: ["MAINT"])

    @Test("An answer replaces the last one")
    func answer() {
        let details = SchedulingDetails().merging(snapshot("ok", reservations: [maintenance]), asked: [.reservations], now: t0)
        #expect(details.reservations == .answered([maintenance], at: t0))
        #expect(details.finishedJobs == .waiting, "a query not asked is left as it was")
    }

    @Test("No answer: the last one for 15 minutes, then 'not available on this cluster right now'")
    func carry() {
        let answered = SchedulingDetails().merging(snapshot("ok", reservations: [maintenance]), asked: [.reservations], now: t0)
        let soon = answered.merging(snapshot("timeout"), asked: [.reservations], now: t0 + 600)
        #expect(soon.reservations.rows == [maintenance])
        let later = soon.merging(snapshot("failed"), asked: [.reservations], now: t0 + 900)
        #expect(later.reservations.isUnavailable)
        #expect(SchedulingDetails().merging(snapshot("missing"), asked: [.reservations], now: t0).reservations.isUnavailable,
                "never answered: unavailable at once")
    }

    @Test("A skip for time changes nothing")
    func budget() {
        #expect(SchedulingDetails().merging(snapshot("budget"), asked: [.reservations], now: t0).reservations == .waiting)
    }

    @Test("A queued job's priority row, sprio's array id included")
    func priorityMatch() {
        let rows = [JobPriority(jobId: "35796_[3-58]", priority: 7100), JobPriority(jobId: "9918", priority: 0)]
        let details = SchedulingDetails(priorities: .answered(rows, at: t0))
        #expect(details.priority(of: Job(jobId: "35796", state: "PENDING"))?.priority == 7100)
        #expect(details.priority(of: Job(jobId: "9918", state: "PENDING"))?.priority == 0)
        #expect(details.priority(of: Job(jobId: "1", state: "PENDING")) == nil)
    }
}

@Suite("Scheduling · reservations and maintenance")
struct SchedulingReservationTests {
    private let now = clusterTime("2026-10-12T12:00:00")
    private let maintenance = Reservation(
        name: "maint-oct", startTime: "2026-10-14T08:00:00", endTime: "2026-10-14T18:00:00",
        nodes: ["gpu1", "gpu2", "cpu1"], nodeCount: 3, flags: ["MAINT", "ALL_NODES"]
    )
    private let course = Reservation(
        name: "gpu-course", startTime: "2026-10-12T09:00:00", endTime: "2026-10-12T17:00:00",
        nodes: ["gpu1"], nodeCount: 1, partition: "gpu", flags: ["SPEC_NODES"]
    )
    private let ended = Reservation(name: "old", startTime: "2026-10-11T09:00:00", endTime: "2026-10-11T17:00:00", nodes: ["gpu2"])
    private let nodes = [
        NodeSummary(node: "gpu1", partitions: ["gpu"]),
        NodeSummary(node: "gpu2", partitions: ["gpu"]),
        NodeSummary(node: "cpu1", partitions: ["cpu"])
    ]

    @Test("Current and coming windows, soonest first; ended ones left out")
    func windows() {
        let windows = ReservationSchedule.windows([maintenance, ended, course], now: now)
        #expect(windows.map(\.id) == ["gpu-course", "maint-oct"])
        #expect(windows[0].isCurrent(at: now))
        #expect(windows[1].isComing(at: now))
    }

    @Test("One line each: what, when, where")
    func lines() {
        let all = Set(nodes.map(\.node))
        let windows = ReservationSchedule.windows([maintenance, course], now: now)
        #expect(ReservationSchedule.line(windows[1], now: now, clusterNodes: all, calendar: clusterCalendar, locale: british)
                == "Maintenance 14 Oct \(clock("2026-10-14T08:00:00")) to \(clock("2026-10-14T18:00:00")) · all nodes")
        #expect(ReservationSchedule.line(windows[0], now: now, clusterNodes: all, calendar: clusterCalendar, locale: british)
                == "gpu-course now until \(clock("2026-10-12T17:00:00")) · 1 node in gpu")
        let twoDays = ReservationWindow(Reservation(name: "maint", startTime: "2026-12-12T08:00:00", endTime: "2026-12-13T18:00:00",
                                                    nodes: ["gpu1", "gpu2", "cpu1"], flags: ["MAINT"]))
        #expect(ReservationSchedule.line(twoDays, now: now, clusterNodes: all, calendar: clusterCalendar, locale: british)
                == "Maintenance 12 Dec \(clock("2026-12-12T08:00:00")) to 13 Dec \(clock("2026-12-13T18:00:00")) · all nodes",
                "every node listed is all nodes too")
    }

    @Test("The windows that hold each node")
    func byNode() {
        let held = ReservationSchedule.windowsByNode(ReservationSchedule.windows([maintenance, course, ended], now: now))
        #expect(held["gpu1"]?.map(\.id) == ["gpu-course", "maint-oct"])
        #expect(held["gpu2"]?.map(\.id) == ["maint-oct"], "an ended window holds nothing")
    }

    @Test("A queued job whose limit runs into a coming maintenance window on its nodes", arguments: [
        ("1-00:00:00", false), ("2-00:00:00", true), ("infinite", true), ("", true)
    ])
    func conflict(limit: String, blocked: Bool) {
        let windows = ReservationSchedule.windows([maintenance], now: now)
        let job = Job(jobId: "42", partition: "gpu", state: "PENDING", timeLimit: limit)
        let conflicts = MaintenanceConflict.conflicts(jobs: [job], windows: windows, nodes: nodes, now: now)
        #expect((conflicts["42"] != nil) == blocked)
    }

    @Test("Only queued jobs, only maintenance, only on their partition's nodes")
    func conflictScope() {
        let windows = ReservationSchedule.windows([course, maintenance], now: now)
        let running = Job(jobId: "1", partition: "gpu", state: "RUNNING", timeLimit: "5-00:00:00")
        #expect(MaintenanceConflict.conflicts(jobs: [running], windows: windows, nodes: nodes, now: now).isEmpty)
        let elsewhere = ReservationWindow(Reservation(name: "m", startTime: "2026-10-13T08:00:00", endTime: "2026-10-13T18:00:00",
                                                      nodes: ["cpu1"], flags: ["MAINT"]))
        let gpuJob = Job(jobId: "2", partition: "gpu", state: "PENDING", timeLimit: "5-00:00:00")
        #expect(MaintenanceConflict.conflicts(jobs: [gpuJob], windows: [elsewhere], nodes: nodes, now: now).isEmpty)
        #expect(MaintenanceConflict.conflicts(jobs: [Job(jobId: "3", partition: "cpu,gpu", state: "PENDING", timeLimit: "5-00:00:00")],
                                              windows: [elsewhere], nodes: nodes, now: now)["3"] != nil,
                "a job that may run in several partitions")
        // Held, or never able to start: maintenance is not what keeps them.
        let waiting = Job(jobId: "5", partition: "gpu", state: "PENDING", timeLimit: "5-00:00:00", reasonOrNodeList: "(Priority)")
        let held = Job(jobId: "6", partition: "gpu", state: "PENDING", timeLimit: "5-00:00:00", reasonOrNodeList: "(JobHeldUser)")
        let never = Job(jobId: "7", partition: "gpu", state: "PENDING", timeLimit: "5-00:00:00", reasonOrNodeList: "(DependencyNeverSatisfied)")
        let kept = MaintenanceConflict.conflicts(jobs: [waiting, held, never], windows: ReservationSchedule.windows([maintenance], now: now), nodes: nodes, now: now)
        #expect(kept.keys.sorted() == ["5"])
    }

    @Test("The words: the list's, the inspector's, the overview's")
    func words() throws {
        let windows = ReservationSchedule.windows([maintenance], now: now)
        let conflict = try #require(MaintenanceConflict.conflicts(
            jobs: [Job(jobId: "42", partition: "gpu", state: "PENDING", timeLimit: "2-00:00:00")],
            windows: windows, nodes: nodes, now: now
        )["42"])
        let start = "14 Oct \(clock("2026-10-14T08:00:00"))"
        #expect(conflict.short(calendar: clusterCalendar, locale: british) == "Waits for maintenance on \(start)")
        #expect(conflict.sentence(limit: "2-00:00:00", calendar: clusterCalendar, locale: british)
                == "Can't finish before maintenance on \(start): its time limit (2 days) would run into it, so it waits until after")
        #expect(MaintenanceConflict.attentionText(count: 3, window: windows[0], calendar: clusterCalendar, locale: british)
                == "3 jobs cannot finish before maintenance on 14 Oct")
    }

    @Test("The overview's attention row, and none without reservations")
    func attention() throws {
        let jobs = [Job(jobId: "42", partition: "gpu", state: "PENDING", timeLimit: "2-00:00:00")]
        let item = try #require(OverviewAttention.maintenanceItem(jobs: jobs, reservations: [maintenance], nodes: nodes, now: now))
        #expect(item.tone == .warning)
        #expect(item.fix == .open(.jobs))
        #expect(item.sentence.hasPrefix("1 job cannot finish before maintenance on "))
        #expect(OverviewAttention.maintenanceItem(jobs: jobs, reservations: [], nodes: nodes, now: now) == nil)
    }
}

@Suite("Scheduling · finished jobs, priority, fair share")
struct SchedulingWordsTests {
    @Test("How a job ended: its word and tone", arguments: [
        ("COMPLETED", "Completed", SlurmState.ended), ("FAILED", "Failed", .failed), ("TIMEOUT", "Timed out", .endedWarning),
        ("OUT_OF_MEMORY", "Out of memory", .failed), ("NODE_FAIL", "Node failure", .endedWarning),
        ("CANCELLED", "Cancelled", .ended), ("PREEMPTED", "Preempted", .endedWarning), ("BOOT_FAIL", "Boot failure", .failed),
        ("DEADLINE", "Deadline", .endedWarning), ("ENDED", "Ended", .ended)
    ])
    func outcome(state: String, word: String, tone: SlurmState) {
        let outcome = FinishedJobOutcome(state)
        #expect(outcome.word == word)
        #expect(outcome.tone == tone)
    }

    private func record(_ id: String, state: String = "COMPLETED", end: String = "2026-10-12T10:00:00", exit: Int? = 0, signal: Int? = 0) -> FinishedJob {
        FinishedJob(jobId: id, name: "job\(id)", partition: "gpu", state: state, exitCode: exit, signal: signal,
                    elapsed: "01:00:00", timeLimit: "04:00:00", startTime: "2026-10-12T09:00:00", endTime: end, nodeList: "gpu1")
    }

    @Test("The list shows records of jobs no longer queued, newest first")
    func shown() {
        let records = [record("1", end: "2026-10-12T08:00:00"), record("2", end: "2026-10-12T10:00:00"), record("3")]
        let shown = FinishedJob.shown(records, queue: [Job(jobId: "3", state: "PENDING")])
        #expect(shown.map(\.jobId) == ["2", "1"])
    }

    @Test("Exit and summary")
    func summary() {
        #expect(record("1").exitText == nil)
        #expect(record("1", exit: 1).exitText == "exit 1")
        #expect(record("1", exit: 0, signal: 9).exitText == "signal 9")
        let timedOut = record("1", state: "TIMEOUT", end: "2026-10-12T10:00:00", exit: 0, signal: 15)
        let now = clusterTime("2026-10-12T12:00:00")
        #expect(timedOut.summary(now: now, calendar: clusterCalendar, locale: british)
            .hasPrefix("Timed out at \(clock("2026-10-12T10:00:00")) (2 h ago) after 1 h"))
        #expect(timedOut.summary(now: now, calendar: clusterCalendar, locale: british).hasSuffix(", signal 15"))
        let neverRan = FinishedJob(jobId: "5", state: "CANCELLED", elapsed: "00:00:00", endTime: "2026-10-12T09:15:44")
        #expect(neverRan.summary(now: now, calendar: clusterCalendar, locale: british).contains("before it started"))
    }

    @Test("Finished rows: their own section after the queue, with the outcome's word and tone")
    func listSection() throws {
        let queued = JobListItem.items(for: [Job(jobId: "9", state: "RUNNING")], profile: .calder)
        let finished = JobListItem.finishedItems([record("1", state: "TIMEOUT")], profile: .calder)
        let item = try #require(finished.first)
        #expect(item.section == .finished)
        #expect(item.stateWord == "Timed out")
        #expect(item.stateTone == .endedWarning)
        #expect(item.walltime == nil && item.usage == nil)
        let sections = JobListSection.sections(queued + finished)
        #expect(sections.map(\.kind) == [.running, .finished])
        #expect(sections.last?.title == "Finished · last 24 h")
        #expect(JobListSection.sections(queued + finished, filter: "timed").map(\.kind) == [.finished], "the filter reads the word")
    }

    @Test("A queued job that cannot finish before maintenance says so in its place column")
    func maintenancePlace() throws {
        let window = ReservationWindow(Reservation(name: "m", startTime: "2026-10-14T08:00:00", flags: ["MAINT"]))
        let job = Job(jobId: "42", partition: "gpu", state: "PENDING", reasonOrNodeList: "(Priority)")
        let items = JobListItem.items(for: [job], profile: .calder, maintenance: ["42": MaintenanceConflict(jobID: "42", window: window)])
        let item = try #require(items.first)
        #expect(item.placeText.hasPrefix("Waits for maintenance on "))
        #expect(item.shown.maintenance != nil, "the row re-renders when it changes")
    }

    @Test("Priority parts: age, fair share, job size, partition, QOS, then what they leave")
    func priority() throws {
        let breakdown = try #require(PriorityBreakdown(JobPriority(jobId: "1", priority: 7100, age: 1200, fairShare: 4800,
                                                                   jobSize: 100, partition: 1000, qos: 0, nice: 0)))
        #expect(breakdown.parts.map(\.id) == ["age", "fairShare", "jobSize", "partition"])
        #expect(breakdown.sentence == "Mostly fair share (\(groupedNumber(4800)) of \(groupedNumber(7100))), then age (\(groupedNumber(1200))). It rises as the job waits.")
        let withSite = try #require(PriorityBreakdown(JobPriority(jobId: "1", priority: 1000, fairShare: 600)))
        #expect(withSite.parts.map(\.id) == ["fairShare", "other"])
        #expect(withSite.parts.last?.value == 400)
        #expect(PriorityBreakdown(JobPriority(jobId: "1", priority: 0)) == nil, "a held job's 0 has no parts")
    }

    @Test("Fair share: the account the jobs run under; its name only among several")
    func fairShare() {
        let one = [FairShareRow(account: "arc-users", fairShare: 0.8125)]
        #expect(FairShareText.figure(one, jobs: []) == "0.81")
        let two = one + [FairShareRow(account: "gpu-proj", fairShare: 0.42)]
        #expect(FairShareText.figure(two, jobs: [Job(jobId: "1", account: "gpu-proj")]) == "0.42 · gpu-proj")
        #expect(FairShareText.figure(two, jobs: []) == "0.81 · arc-users")
        #expect(FairShareText.figure([FairShareRow(account: "x")], jobs: []) == nil)
    }
}

@Suite("Scheduling · popover and collector arguments")
struct SchedulingSurfaceTests {
    private func input(fairShare: String? = nil, unavailable: Bool = false, on: Bool = true) -> ClusterStatusDetails.Input {
        ClusterStatusDetails.Input(
            clusterName: "Calder", sessionSince: nil, now: t0, route: "rash jump", isSharing: true, isShared: true,
            fairShare: fairShare, fairShareUnavailable: unavailable, schedulesDetails: on,
            collectedAt: t0, durationMs: 1000, currentInterval: 10, baseInterval: 10, storageInterval: 300,
            usageInterval: 60, samplesUsage: true, isPaused: false, isEnabled: true, failure: nil
        )
    }

    @Test("The popover's Session group gives the fair share; its cadence names the scheduling details")
    func popover() {
        let details = ClusterStatusDetails(input(fairShare: "0.81"))
        #expect(details.session.last?.label == "Fair share")
        #expect(details.session.last?.value == "0.81")
        #expect(ClusterStatusDetails(input(unavailable: true)).session.last?.value == "Not available on this cluster right now")
        #expect(ClusterStatusDetails(input()).session.map(\.label) == ["Route", "Shared"])
        #expect(ClusterStatusDetails.cadence(input()).hasSuffix(" · scheduling details every 5 min"))
        #expect(!ClusterStatusDetails.cadence(input(on: false)).contains("scheduling"))
    }

    @Test("The log line: each query's status and row count, no names")
    func logLine() {
        let snapshot = ClusterSnapshot(
            collectedAt: "x",
            scheduling: statuses("ok", [.reservations, .finishedJobs, .fairShare]).merging(["priorities": SchedulingQueryStatus(status: "timeout")]) { $1 },
            reservations: [Reservation(name: "maint-oct"), Reservation(name: "gpu-course")],
            finishedJobs: [FinishedJob(jobId: "1", name: "secret-name", state: "COMPLETED", endTime: "2026-10-12T10:00:00")],
            fairShare: []
        )
        let line = SchedulingLog.line(asked: SchedulingQuery.allCases, snapshot: snapshot)
        #expect(line == "scheduling details: reservations ok 2 rows; finished_jobs ok 1 row; fair_share ok 0 rows; priorities timeout")
        #expect(line?.contains("secret-name") == false && line?.contains("maint-oct") == false, "counts only, no names")
        #expect(SchedulingLog.line(asked: [.reservations], snapshot: nil) == "scheduling details: reservations no answer")
        #expect(SchedulingLog.line(asked: [], snapshot: snapshot) == nil)
    }

    @Test("The collector is asked for exactly the queries due; collector.json never carries them")
    func arguments() {
        let settings = makeSettings(catalogProfile(.calder))
        let asked = MonitorService.collectorArguments(settings: settings, scheduling: [.reservations, .priorities])
        let index = asked.firstIndex(of: "--scheduling")
        #expect(index.map { asked[$0 + 1] } == "reservations,priorities")
        #expect(!MonitorService.collectorArguments(settings: settings).contains("--scheduling"))
    }
}

/// The session asks on its own due time, quietly.
@MainActor
@Suite("ClusterSession · scheduling cadence")
struct SessionSchedulingCadenceTests {
    private let maintenance = Reservation(name: "maint", startTime: "2026-10-14T08:00:00", endTime: "2026-10-14T18:00:00", flags: ["MAINT"])

    private func snapshot(_ outcome: String, jobs: [Job] = []) -> ClusterSnapshot {
        let base = makeSnapshot(jobs: jobs)
        return ClusterSnapshot(
            collectedAt: base.collectedAt, storageSkipped: base.storageSkipped, cluster: base.cluster, remote: base.remote,
            jobs: base.jobs, partitions: base.partitions, nodes: base.nodes, storage: base.storage,
            scheduling: statuses(outcome),
            reservations: outcome == "ok" ? [maintenance] : nil,
            finishedJobs: outcome == "ok" ? [] : nil,
            fairShare: outcome == "ok" ? [FairShareRow(account: "arc-users", fairShare: 0.5)] : nil,
            priorities: outcome == "ok" ? [] : nil
        )
    }

    private let base: [SchedulingQuery] = [.reservations, .finishedJobs, .fairShare]

    @Test("Asked at the first refresh, then every 5 minutes; never on the 10 s refreshes between")
    func cadence() async throws {
        let harness = try SessionHarness(backend: FakeBackend(snapshot: snapshot("ok")))
        harness.host.schedulingDetails = true
        try await harness.startAndSettle()
        #expect(harness.backend.schedulingRequests == [base])
        #expect(harness.session.scheduling.reservations.rows == [maintenance])
        #expect(harness.session.snapshot?.scheduling == nil, "the snapshot on screen never carries them")
        for _ in 0..<3 {
            harness.clock.advance(10)
            try await harness.tick()
            #expect(harness.backend.schedulingRequests.last == [])
        }
        harness.clock.advance(270)
        try await harness.tick()
        #expect(harness.backend.schedulingRequests.last == base)
    }

    @Test("Priorities while one of the user's jobs is queued")
    func priorities() async throws {
        let harness = try SessionHarness(backend: FakeBackend(snapshot: snapshot("ok", jobs: [Job(jobId: "1", state: "PENDING")])))
        harness.host.schedulingDetails = true
        try await harness.startAndSettle()
        harness.clock.advance(300)
        try await harness.tick()
        #expect(harness.backend.schedulingRequests.last == SchedulingQuery.allCases)
    }

    @Test("A query that does not answer: quiet, unavailable, then every 30 minutes")
    func quietBackoff() async throws {
        let harness = try SessionHarness(backend: FakeBackend(snapshot: snapshot("failed")))
        harness.host.schedulingDetails = true
        try await harness.startAndSettle()
        for _ in 0..<2 {
            harness.clock.advance(300)
            try await harness.tick()
            #expect(harness.backend.schedulingRequests.last == base)
        }
        #expect(harness.session.scheduling.reservations.isUnavailable)
        #expect(harness.session.lastRefreshFailure == nil, "no banner")
        #expect(harness.session.snapshot?.warnings == [], "no warning")
        harness.clock.advance(300)
        try await harness.tick()
        #expect(harness.backend.schedulingRequests.last == [], "three due times without an answer")
        harness.clock.advance(1500)
        try await harness.tick()
        #expect(harness.backend.schedulingRequests.last == base, "30 minutes after the last try")
    }

    @Test("Slurm failing over the session: each query asked once in ten refreshes 10 s apart, then 5 minutes later")
    func failingSlurm() async throws {
        let failing = makeSnapshot(errors: ["Section 'jobs' failed with exit 1"])
        let harness = try SessionHarness(backend: FakeBackend(snapshot: failing))
        harness.host.schedulingDetails = true
        try await harness.startAndSettle()
        for _ in 0..<9 {
            harness.clock.advance(10)
            try await harness.tick()
        }
        #expect(harness.backend.schedulingRequests.filter { !$0.isEmpty } == [base], "asked once in ten refreshes")
        harness.clock.advance(210)
        try await harness.tick()
        #expect(harness.backend.schedulingRequests.last == base, "300 s after the first ask")
    }

    @Test("A round trip that fails outright: its queries were asked, and count one failure each")
    func failingRoundTrip() async throws {
        let harness = try SessionHarness(backend: FakeBackend(snapshot: snapshot("ok")))
        harness.host.schedulingDetails = true
        try await harness.startAndSettle()
        harness.backend.setFallback(.failure(MonitorError.processFailed("Command failed with exit 255: snapshot collection")))
        harness.clock.advance(300)
        try await harness.tick()
        #expect(harness.backend.schedulingRequests.last == base)
        harness.clock.advance(10)
        try await harness.tick()
        #expect(harness.backend.schedulingRequests.last == [], "not asked again after a failed round trip")
    }

    @Test("Switching the setting on asks once, at the next refresh, by the sign-in rule")
    func switchedOnOnce() async throws {
        let harness = try SessionHarness(backend: FakeBackend(snapshot: snapshot("failed")))
        try await harness.startAndSettle()
        harness.host.schedulingDetails = true
        let before = harness.backend.completedCollections
        harness.session.schedulingDetailsChanged(isOn: true)
        try await waitUntil("refresh") { harness.backend.completedCollections > before && !harness.session.refreshInFlight }
        #expect(harness.backend.schedulingRequests.last == base)
        harness.clock.advance(10)
        try await harness.tick()
        #expect(harness.backend.schedulingRequests.last == [], "once")
    }

    @Test("Off: never asked; switching it on asks at once, off forgets")
    func setting() async throws {
        let harness = try SessionHarness(backend: FakeBackend(snapshot: snapshot("ok")))
        try await harness.startAndSettle()
        harness.clock.advance(300)
        try await harness.tick()
        let askedNothing = harness.backend.schedulingRequests.allSatisfy { $0.isEmpty }
        #expect(askedNothing)
        harness.host.schedulingDetails = true
        let before = harness.backend.completedCollections
        harness.session.schedulingDetailsChanged(isOn: true)
        try await waitUntil("refresh") { harness.backend.completedCollections > before && !harness.session.refreshInFlight }
        #expect(harness.backend.schedulingRequests.last == base)
        harness.host.schedulingDetails = false
        harness.session.schedulingDetailsChanged(isOn: false)
        #expect(harness.session.scheduling == SchedulingDetails())
    }
}
