import Foundation
import HPCCore

// Scheduling details (Settings > General, "Scheduling details"): four
// read-only queries the collector runs on the login node with
// `--scheduling` (reservations, the user's jobs that ended in the last
// 24 h, fair share, pending jobs' priorities). When each is asked, what
// each place shows, and the words for it: pure values, each unit-tested;
// the session asks and merges, the pages lay them out.

// MARK: - When each query is asked

/// When each scheduling query is asked (`ClusterSession`). A query counts
/// as asked when the refresh that carries it starts, whatever becomes of
/// that round trip (an answer, a failure, a timeout, a cancelled or
/// superseded refresh): from then it is not asked again for 5 min, 30 min
/// while it backs off, or 30 s for a manual refresh. A struggling login
/// node is asked less, never more. The exceptions:
/// - a query the script skipped for lack of time did not run: it may be
///   asked again a minute after the skip;
/// - after a sign-in (and at the start, or when the setting is switched
///   on) every query is due once; that once is used up when a refresh
///   carrying them starts, and a sign-in clears the failure counts.
/// A refresh that asked and ended without the queries' statuses counts as
/// one failure for each (they may be what made it slow); three failures in
/// a row back off to every 30 min until the query answers again.
/// Priorities are asked only while one of the user's jobs is queued.
struct SchedulingSchedule: Equatable {
    static let interval: TimeInterval = 300
    static let backoffInterval: TimeInterval = 1800
    static let failuresBeforeBackoff = 3
    /// A query the script skipped for lack of time is asked again this long
    /// after the skip.
    static let retryAfterBudgetSkip: TimeInterval = 60
    /// Manual refreshes this close together ask once.
    static let manualSpacing: TimeInterval = 30

    struct Entry: Equatable {
        /// When a refresh carrying it last started.
        var lastAsked: Date?
        var consecutiveFailures = 0
        /// The script reported it skipped for lack of time, after `lastAsked`.
        var skippedForBudgetAt: Date?
    }

    private(set) var entries: [SchedulingQuery: Entry] = [:]
    /// Every query is due once: at the start, after a sign-in, and when the
    /// setting is switched on. Used up when a refresh carrying them starts.
    private(set) var dueOnce = true

    func isBackingOff(_ query: SchedulingQuery) -> Bool {
        (entries[query]?.consecutiveFailures ?? 0) >= Self.failuresBeforeBackoff
    }

    func isDue(_ query: SchedulingQuery, now: Date, manual: Bool) -> Bool {
        if dueOnce {
            return true
        }
        let entry = entries[query] ?? Entry()
        guard let asked = entry.lastAsked else {
            return true
        }
        if let skipped = entry.skippedForBudgetAt, skipped >= asked {
            return now.timeIntervalSince(skipped) >= Self.retryAfterBudgetSkip
        }
        let since = now.timeIntervalSince(asked)
        if isBackingOff(query) {
            return since >= Self.backoffInterval
        }
        return since >= (manual ? Self.manualSpacing : Self.interval)
    }

    /// The queries this refresh asks, in the collector's order.
    func queriesDue(now: Date, manual: Bool, hasPendingJobs: Bool) -> [SchedulingQuery] {
        SchedulingQuery.allCases.filter { query in
            (query != .priorities || hasPendingJobs) && isDue(query, now: now, manual: manual)
        }
    }

    /// A refresh carrying `queries` starts: they count as asked now.
    mutating func noteAsked(_ queries: [SchedulingQuery], at now: Date) {
        guard !queries.isEmpty else {
            return
        }
        dueOnce = false
        for query in queries {
            var entry = entries[query] ?? Entry()
            entry.lastAsked = now
            entry.skippedForBudgetAt = nil
            entries[query] = entry
        }
    }

    /// The refresh that asked `asked` ended: what each one's status says.
    /// No statuses at all (the round trip failed, timed out or brought an
    /// unusable answer) is one failure for each.
    mutating func record(_ statuses: [String: SchedulingQueryStatus]?, asked: [SchedulingQuery], at now: Date) {
        for query in asked {
            var entry = entries[query] ?? Entry()
            switch statuses?[query.rawValue]?.outcome {
            case .ok?:
                entry.consecutiveFailures = 0
            case .budget?:
                entry.skippedForBudgetAt = now
            default:
                // failed, timeout, missing, no-timeout, cut, no word for it,
                // or no statuses at all: it did not answer.
                entry.consecutiveFailures += 1
            }
            entries[query] = entry
        }
    }

    /// A sign-in: a new session starts fresh. Every query is due once, and
    /// no query backs off any more.
    mutating func noteSignIn() {
        dueOnce = true
        for query in entries.keys {
            entries[query]?.consecutiveFailures = 0
        }
    }

    /// Another account: what the queries failed at so far was the other
    /// account's. When each was asked stays: the clusters were asked then.
    mutating func clearFailures() {
        for query in entries.keys {
            entries[query]?.consecutiveFailures = 0
        }
    }
}

// MARK: - The log

enum SchedulingLog {
    /// The one notice line a refresh that carried scheduling queries logs,
    /// so a first run can be checked without the window: each query's
    /// status and how many rows it brought, never what they say.
    /// "scheduling details: reservations ok 2 rows; finished_jobs ok 5 rows;
    /// fair_share ok 1 row; priorities ok 8 rows". nil when none was asked.
    static func line(asked: [SchedulingQuery], snapshot: ClusterSnapshot?) -> String? {
        guard !asked.isEmpty else {
            return nil
        }
        let statuses = snapshot?.scheduling
        let parts = asked.map { query -> String in
            guard let status = statuses?[query.rawValue] else {
                return "\(query.rawValue) no answer"
            }
            guard status.outcome == .ok else {
                return "\(query.rawValue) \(status.status)"
            }
            let count: Int?
            switch query {
            case .reservations: count = snapshot?.reservations?.count
            case .finishedJobs: count = snapshot?.finishedJobs?.count
            case .fairShare: count = snapshot?.fairShare?.count
            case .priorities: count = snapshot?.priorities?.count
            }
            return "\(query.rawValue) ok \(pluralized(count ?? 0, "row"))"
        }
        return "scheduling details: " + parts.joined(separator: "; ")
    }
}

// MARK: - What each place shows

/// What the scheduling details show: per query, its last answer while it
/// is recent, "not available on this cluster right now" when it did not
/// answer and nothing recent is left, nothing before its first answer or
/// while the setting is off.
struct SchedulingDetails: Equatable {
    enum Value<Rows: Equatable>: Equatable {
        case waiting
        case answered(Rows, at: Date)
        case unavailable

        var rows: Rows? {
            if case .answered(let rows, _) = self {
                return rows
            }
            return nil
        }

        var answeredAt: Date? {
            if case .answered(_, let at) = self {
                return at
            }
            return nil
        }

        var isUnavailable: Bool {
            self == .unavailable
        }
    }

    /// An answer keeps showing this long after its query stopped answering
    /// (three due times); after that its place says it is not available.
    static let carryLimit: TimeInterval = 900
    /// The words in the place of a query that does not answer.
    static let unavailableText = "not available on this cluster right now"

    var reservations: Value<[Reservation]> = .waiting
    var finishedJobs: Value<[FinishedJob]> = .waiting
    var fairShare: Value<[FairShareRow]> = .waiting
    var priorities: Value<[JobPriority]> = .waiting

    /// The details after a refresh that asked `asked`: a query that
    /// answered replaces its rows; one that did not keeps an answer younger
    /// than `carryLimit` and is unavailable otherwise; one skipped for time
    /// changes nothing.
    func merging(_ snapshot: ClusterSnapshot, asked: [SchedulingQuery], now: Date) -> SchedulingDetails {
        guard let statuses = snapshot.scheduling, !asked.isEmpty else {
            return self
        }
        var next = self
        for query in asked {
            let outcome = statuses[query.rawValue]?.outcome
            switch query {
            case .reservations:
                next.reservations = Self.merge(next.reservations, rows: snapshot.reservations, outcome: outcome, now: now)
            case .finishedJobs:
                next.finishedJobs = Self.merge(next.finishedJobs, rows: snapshot.finishedJobs, outcome: outcome, now: now)
            case .fairShare:
                next.fairShare = Self.merge(next.fairShare, rows: snapshot.fairShare, outcome: outcome, now: now)
            case .priorities:
                next.priorities = Self.merge(next.priorities, rows: snapshot.priorities, outcome: outcome, now: now)
            }
        }
        return next
    }

    static func merge<Rows: Equatable>(
        _ current: Value<Rows>,
        rows: Rows?,
        outcome: SchedulingQueryStatus.Outcome?,
        now: Date
    ) -> Value<Rows> {
        if outcome == .ok, let rows {
            return .answered(rows, at: now)
        }
        if outcome == .budget {
            return current
        }
        if let at = current.answeredAt, now.timeIntervalSince(at) < carryLimit {
            return current
        }
        return .unavailable
    }

    /// The pending job's priority row, matched on the id the list uses.
    func priority(of job: Job) -> JobPriority? {
        priorities.rows?.first { $0.queueJobID == job.jobId }
    }
}

// MARK: - Times

enum SchedulingText {
    /// "12 Dec 08:00", or "08:00" on the same day as `sameDayAs`.
    static func moment(_ date: Date, sameDayAs other: Date? = nil, calendar: Calendar = .current, locale: Locale = .current) -> String {
        let time = date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: calendar, timeZone: calendar.timeZone))
        if let other, calendar.isDate(date, inSameDayAs: other) {
            return time
        }
        var day = Date.FormatStyle.dateTime.day().month(.abbreviated)
        day.locale = locale
        day.calendar = calendar
        day.timeZone = calendar.timeZone
        return "\(date.formatted(day)) \(time)"
    }

    /// "1 day", "4 h": a Slurm time limit in words.
    static func limit(_ raw: String) -> String {
        formatSlurmTimeLimit(raw)
    }
}

// MARK: - Reservations

/// One reservation with its times read: current or coming.
struct ReservationWindow: Equatable, Identifiable {
    let reservation: Reservation
    let start: Date?
    let end: Date?

    var id: String { reservation.name }

    init(_ reservation: Reservation) {
        self.reservation = reservation
        start = reservation.startTime.flatMap(SlurmTimestamp.parse)
        end = reservation.endTime.flatMap(SlurmTimestamp.parse)
    }

    func isCurrent(at now: Date) -> Bool {
        (start.map { $0 <= now } ?? true) && (end.map { now < $0 } ?? true)
    }

    func isComing(at now: Date) -> Bool {
        start.map { $0 > now } ?? false
    }

    /// "Maintenance", or the reservation's own name.
    var title: String {
        reservation.isMaintenance ? "Maintenance" : reservation.name
    }
}

enum ReservationSchedule {
    /// Current and coming windows, soonest first; ended ones left out.
    static func windows(_ reservations: [Reservation], now: Date) -> [ReservationWindow] {
        reservations
            .map(ReservationWindow.init)
            .filter { $0.isCurrent(at: now) || $0.isComing(at: now) }
            .sorted { ($0.start ?? .distantPast, $0.id) < ($1.start ?? .distantPast, $1.id) }
    }

    /// "Maintenance 12 Dec 08:00 to 13 Dec 18:00 · all nodes",
    /// "gpu-course now until 17:00 · 2 nodes in gpu_hopper".
    static func line(
        _ window: ReservationWindow,
        now: Date,
        clusterNodes: Set<String>,
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        "\(window.title) \(when(window, now: now, calendar: calendar, locale: locale)) · \(scope(window, clusterNodes: clusterNodes))"
    }

    static func when(_ window: ReservationWindow, now: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        if window.isCurrent(at: now) {
            guard let end = window.end else {
                return "now, with no end"
            }
            return "now until \(SchedulingText.moment(end, sameDayAs: now, calendar: calendar, locale: locale))"
        }
        guard let start = window.start else {
            return ""
        }
        let from = SchedulingText.moment(start, calendar: calendar, locale: locale)
        guard let end = window.end else {
            return "from \(from)"
        }
        return "\(from) to \(SchedulingText.moment(end, sameDayAs: start, calendar: calendar, locale: locale))"
    }

    /// Whether the window holds every node: ALL_NODES, or every node
    /// the cluster lists.
    static func coversAllNodes(_ window: ReservationWindow, clusterNodes: Set<String>) -> Bool {
        window.reservation.coversAllNodes || (!clusterNodes.isEmpty && clusterNodes.isSubset(of: Set(window.reservation.nodes)))
    }

    /// "all nodes", "2 nodes in gpu_hopper".
    static func scope(_ window: ReservationWindow, clusterNodes: Set<String>) -> String {
        let reservation = window.reservation
        if coversAllNodes(window, clusterNodes: clusterNodes) {
            return "all nodes"
        }
        let count = reservation.nodeCount ?? reservation.nodes.count
        var text = pluralized(count, "node")
        if let partition = reservation.partition {
            text += " in \(partition)"
        }
        return text
    }

    /// For each node, the current or coming windows that hold it.
    static func windowsByNode(_ windows: [ReservationWindow]) -> [String: [ReservationWindow]] {
        var result: [String: [ReservationWindow]] = [:]
        for window in windows {
            for node in window.reservation.nodes {
                result[node, default: []].append(window)
            }
        }
        return result
    }
}

// MARK: - Jobs that cannot finish before maintenance

/// A queued job that cannot finish before the next maintenance window on
/// its partition's nodes: started now, its time limit would run into it,
/// so Slurm holds it until after.
struct MaintenanceConflict: Equatable {
    let jobID: String
    let window: ReservationWindow

    /// "Can't finish before maintenance on 14 Oct 08:00: its time limit
    /// (1 day) would run into it, so it waits until after."
    func sentence(limit: String, calendar: Calendar = .current, locale: Locale = .current) -> String {
        let start = window.start.map { SchedulingText.moment($0, calendar: calendar, locale: locale) } ?? "soon"
        return "Can't finish before maintenance on \(start): its time limit (\(SchedulingText.limit(limit))) would run into it, so it waits until after"
    }

    /// The list's short form: "Waits for maintenance on 14 Oct 08:00".
    func short(calendar: Calendar = .current, locale: Locale = .current) -> String {
        let start = window.start.map { SchedulingText.moment($0, calendar: calendar, locale: locale) } ?? "soon"
        return "Waits for maintenance on \(start)"
    }

    /// Queued jobs of `jobs` and the window each runs into, by job id.
    static func conflicts(jobs: [Job], windows: [ReservationWindow], nodes: [NodeSummary], now: Date) -> [String: MaintenanceConflict] {
        let coming = windows.filter { $0.reservation.isMaintenance && $0.isComing(at: now) && $0.start != nil }
        guard !coming.isEmpty else {
            return [:]
        }
        var result: [String: MaintenanceConflict] = [:]
        for job in jobs where job.jobState.isPending {
            // A held job waits for its release and one that can never start
            // waits for nothing: maintenance is not what keeps either, and
            // their rows keep saying what does.
            if let reason = SlurmPendingReason(job.reasonOrNodeList), reason.isHeld || reason.neverStarts {
                continue
            }
            let partitions = Set(job.partition.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) })
            let partitionNodes = Set(nodes.filter { !partitions.isDisjoint(with: $0.partitions) }.map(\.node))
            guard !partitionNodes.isEmpty else {
                continue
            }
            // No readable limit (or none at all): it can never fit before.
            let limit = slurmDurationSeconds(job.timeLimit).flatMap { $0 > 0 ? TimeInterval($0) : nil }
            let window = coming.first { window in
                guard let start = window.start else {
                    return false
                }
                let covers = window.reservation.coversAllNodes || !partitionNodes.isDisjoint(with: window.reservation.nodes)
                return covers && (limit.map { now.addingTimeInterval($0) > start } ?? true)
            }
            if let window {
                result[job.jobId] = MaintenanceConflict(jobID: job.jobId, window: window)
            }
        }
        return result
    }

    /// The overview's attention line: "3 jobs cannot finish before
    /// maintenance on 14 Oct".
    static func attentionText(count: Int, window: ReservationWindow, calendar: Calendar = .current, locale: Locale = .current) -> String {
        var day = Date.FormatStyle.dateTime.day().month(.abbreviated)
        day.locale = locale
        day.calendar = calendar
        day.timeZone = calendar.timeZone
        let date = window.start.map { $0.formatted(day) } ?? "soon"
        return "\(pluralized(count, "job")) cannot finish before maintenance on \(date)"
    }
}

// MARK: - Finished jobs

/// How a job that left the queue ended, in words and tone: failed and out
/// of memory in the critical tone; timed out, node failure, preempted and
/// deadline in the warning tone; completed, cancelled and the rest neutral.
enum FinishedJobOutcome: Equatable {
    case completed
    case failed
    case timedOut
    case outOfMemory
    case nodeFailure
    case cancelled
    case preempted
    case bootFailure
    case deadline
    case revoked
    case ended

    init(_ state: String) {
        switch state.uppercased() {
        case "COMPLETED": self = .completed
        case "FAILED": self = .failed
        case "TIMEOUT": self = .timedOut
        case "OUT_OF_MEMORY": self = .outOfMemory
        case "NODE_FAIL": self = .nodeFailure
        case "CANCELLED": self = .cancelled
        case "PREEMPTED": self = .preempted
        case "BOOT_FAIL": self = .bootFailure
        case "DEADLINE": self = .deadline
        case "REVOKED": self = .revoked
        default: self = .ended
        }
    }

    var word: String {
        switch self {
        case .completed: return "Completed"
        case .failed: return "Failed"
        case .timedOut: return "Timed out"
        case .outOfMemory: return "Out of memory"
        case .nodeFailure: return "Node failure"
        case .cancelled: return "Cancelled"
        case .preempted: return "Preempted"
        case .bootFailure: return "Boot failure"
        case .deadline: return "Deadline"
        case .revoked: return "Revoked"
        case .ended: return "Ended"
        }
    }

    /// The dot's and word's tone on the list (`SlurmState`).
    var tone: SlurmState {
        switch self {
        case .failed, .outOfMemory, .bootFailure:
            return .failed
        case .timedOut, .nodeFailure, .preempted, .deadline:
            return .endedWarning
        case .completed, .cancelled, .revoked, .ended:
            return .ended
        }
    }

    /// What it means, for the tooltip.
    var help: String {
        switch self {
        case .completed: return "Ran to the end of its script"
        case .failed: return "Its script exited with an error"
        case .timedOut: return "Slurm stopped it at its time limit"
        case .outOfMemory: return "Stopped for using more memory than it asked for"
        case .nodeFailure: return "A node it ran on failed"
        case .cancelled: return "Cancelled (scancel, or by an administrator)"
        case .preempted: return "Stopped to make room for another job"
        case .bootFailure: return "A node could not be started for it"
        case .deadline: return "It could not finish before its deadline"
        case .revoked: return "Revoked by another cluster of a federation"
        case .ended: return "Ended; Slurm's word for how is not one this app knows"
        }
    }
}

extension FinishedJob {
    var outcome: FinishedJobOutcome {
        FinishedJobOutcome(state)
    }

    /// The record as a job, for the list's rows and the inspector.
    var asJob: Job {
        Job(
            jobId: jobId,
            partition: partition ?? "",
            name: name,
            state: state,
            elapsed: elapsed ?? "",
            timeLimit: timeLimit ?? "",
            reasonOrNodeList: nodeList ?? "",
            startTime: startTime,
            endTime: endTime,
            nodeList: nodeList
        )
    }

    /// "exit 1", "signal 9", or nil for a clean exit.
    var exitText: String? {
        if let signal, signal != 0 {
            return "signal \(signal)"
        }
        if let exitCode, exitCode != 0 {
            return "exit \(exitCode)"
        }
        return nil
    }

    var endDate: Date? {
        SlurmTimestamp.parse(endTime)
    }

    /// "Timed out at 14:05 (2 h ago) after 1 day 0 h of its 1 day limit,
    /// signal 15": how and when it ended, and what it used.
    func summary(now: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        var text = outcome.word
        if let end = endDate {
            text += " at \(SchedulingText.moment(end, sameDayAs: now, calendar: calendar, locale: locale)) (\(SlurmTimestamp.ageText(from: end, now: now)))"
        }
        if startTime == nil, (elapsed.flatMap(slurmElapsedSeconds) ?? 0) == 0 {
            text += ", before it started"
        } else {
            let walltime = JobWalltime(elapsed: elapsed ?? "", limit: timeLimit ?? "")
            text += " after \(walltime.text)"
        }
        if let exit = exitText {
            text += ", \(exit)"
        }
        return text
    }

    /// Finished records the list shows: not those of jobs still in the
    /// queue (a requeued job's earlier run), newest first.
    static func shown(_ records: [FinishedJob], queue: [Job]) -> [FinishedJob] {
        let queued = Set(queue.map(\.jobId))
        return records
            .filter { !queued.contains($0.jobId) }
            .sorted { ($0.endDate ?? .distantPast, $0.jobId) > ($1.endDate ?? .distantPast, $1.jobId) }
    }
}

// MARK: - Priority

/// A pending job's priority and the parts it is made of, from sprio: the
/// inspector draws them as one thin stacked bar with a sentence.
struct PriorityBreakdown: Equatable {
    struct Part: Equatable, Identifiable {
        let id: String
        let label: String
        let value: Double
    }

    let total: Double
    /// Age, fair share, job size, partition, QOS, each when above 0, in
    /// that order.
    let parts: [Part]

    init?(_ row: JobPriority) {
        guard let total = row.priority, total > 0 else {
            return nil
        }
        self.total = total
        var parts = [
            Part(id: "age", label: "Age", value: row.age ?? 0),
            Part(id: "fairShare", label: "Fair share", value: row.fairShare ?? 0),
            Part(id: "jobSize", label: "Job size", value: row.jobSize ?? 0),
            Part(id: "partition", label: "Partition", value: row.partition ?? 0),
            Part(id: "qos", label: "QOS", value: row.qos ?? 0)
        ].filter { $0.value > 0 }
        // What the five do not explain (site factors, TRES weights): the
        // bar's last part, so the parts add up to the priority.
        let rest = total - parts.reduce(0) { $0 + $1.value }
        if rest >= 1 {
            parts.append(Part(id: "other", label: "Other", value: rest))
        }
        self.parts = parts
    }

    static func help(answeredAt: Date?) -> String {
        var text = "Slurm's priority for the job and what it is made of (sprio): the queue starts higher numbers first, where resources allow"
        if let answeredAt {
            text += ". As of \(answeredAt.formatted(date: .omitted, time: .shortened)); asked every 5 minutes"
        }
        return text
    }

    /// "Mostly fair share (4,800 of 7,100), then age (1,200). It rises as
    /// the job waits." Plain words: which part counts most.
    var sentence: String {
        let ranked = parts.sorted { $0.value > $1.value }
        guard let first = ranked.first else {
            return "Slurm gives it a priority of \(groupedNumber(Int(total.rounded()))); none of its parts is above zero."
        }
        var text = "Mostly \(first.label.lowercased()) (\(groupedNumber(Int(first.value.rounded()))) of \(groupedNumber(Int(total.rounded()))))"
        if ranked.count > 1 {
            let second = ranked[1]
            text += ", then \(second.label.lowercased()) (\(groupedNumber(Int(second.value.rounded()))))"
        }
        text += "."
        if parts.contains(where: { $0.id == "age" }) {
            text += " It rises as the job waits."
        }
        return text
    }
}

// MARK: - Fair share

enum FairShareText {
    /// The status popover's figure: the fair-share factor of the account
    /// the user's jobs run under ("0.81"), with the account's name when
    /// the user has several ("0.81 · arc-users").
    static func figure(_ rows: [FairShareRow], jobs: [Job]) -> String? {
        let known = rows.filter { $0.fairShare != nil }
        guard !known.isEmpty else {
            return nil
        }
        let accounts = Dictionary(grouping: jobs.compactMap(\.account), by: { $0 }).mapValues(\.count)
        let usual = accounts.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key
        let row = known.first { $0.account == usual } ?? known[0]
        let value = String(format: "%.2f", row.fairShare ?? 0)
        return Set(known.map(\.account)).count > 1 ? "\(value) · \(row.account)" : value
    }

    static let help = "Slurm's fair-share factor for your account, from 0 to 1: higher when your account has used less than its share lately, which raises your queued jobs' priority."
}
