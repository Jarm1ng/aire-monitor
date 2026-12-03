import Foundation
import HPCCore

// The rules behind the one job list (a cluster's Jobs page and the
// overview's "My jobs"): what each row says, its sections, its orders, the
// filter, which columns fit, and the summary line above it. Pure values and
// functions, so every rule is unit-tested; the views only lay them out.

// MARK: - Row

/// One job as a list row. Built once per render from the snapshot, with the
/// times that order the list read once, as absolute dates: the order then
/// never shifts as the clock moves, only the texts do.
struct JobListItem: Identifiable, Equatable, Sendable {
    /// The job's cluster: its id, name and badge for the overview's
    /// cluster column.
    let profile: ClusterProfile
    /// The cluster's place in the catalogue, the last tie-break of a list
    /// that mixes clusters.
    let clusterOrder: Int
    let row: JobRow
    /// The latest usage sample of a job on nodes (nil when not sampled).
    let usage: JobUsageFigures?
    /// Running: when it reaches its time limit (Slurm's end time, or the
    /// limit left at collection time).
    let endDate: Date?
    /// Pending: when it was submitted.
    let submitDate: Date?
    /// Running: elapsed and limit as of the snapshot.
    let walltime: JobWalltime?
    /// A job that left the queue, as sacct recorded it ("Finished · last
    /// 24 h"); nil for every job in the queue.
    let finished: FinishedJob?
    /// A queued job that cannot finish before the next maintenance window.
    let maintenance: MaintenanceConflict?

    var job: Job { row.job }
    var clusterID: ClusterID { profile.id }

    /// Unique across clusters: Slurm ids are only unique within one.
    var id: JobReference { JobReference(clusterID: profile.id, jobID: row.job.jobId) }

    /// What a row draws from the item, tooltips and spoken sentence
    /// included, so a row re-renders only when that changes: a running
    /// job's elapsed time moves every refresh, its "21 h 12 of 1 day" only
    /// each minute and its 40 pt meter by a pixel every few minutes. The
    /// end time (the running tooltip's "reaches the limit at 14:05") is
    /// left out: without Slurm's end time it is worked out from the
    /// snapshot's time and can tip into the next minute between two
    /// refreshes, while the row re-renders anyway each minute its walltime
    /// text moves. A queued row's wait follows the clock on the row's own
    /// minute timeline (`JobListRowView`).
    struct Shown: Equatable, Sendable {
        let cluster: ClusterID
        let clusterOrder: Int
        /// The id as drawn: an array remainder's carries its queued range.
        let job: String
        let name: String
        let state: String
        let tone: SlurmState
        let reason: String?
        let partition: String
        let nodes: String?
        let multiplicity: Int
        let gpu: String?
        let walltime: String?
        /// The meter's fill in half-percent steps.
        let meter: Int?
        let nearLimit: Bool
        /// Slurm's elapsed time for a row without a walltime (not on
        /// nodes), which shows it when it shows no wait.
        let elapsed: String?
        /// A queued row's tooltip: its limit, and Slurm's estimated start
        /// (a running job's actual start, which does not move).
        let timeLimit: String
        let startTime: String?
        let usage: JobUsageFigures?
        let submitted: Date?
        let workDir: String?
        /// A finished row's word, end and exit; a queued row's maintenance
        /// wait.
        let finishedWord: String?
        let finishedEnd: Date?
        let exitText: String?
        let maintenance: String?
    }

    var shown: Shown {
        Shown(
            cluster: profile.id,
            clusterOrder: clusterOrder,
            job: row.job.displayJobID,
            name: row.job.name,
            state: row.job.state,
            tone: stateTone,
            reason: row.job.jobState.occupiesNodes ? nil : row.job.reasonOrNodeList,
            partition: row.job.partition,
            nodes: row.nodeListText,
            multiplicity: row.multiplicity,
            gpu: row.gpuText,
            walltime: walltime?.text,
            meter: walltime?.fraction.map { Int(($0 * 200).rounded()) },
            nearLimit: walltime?.isNearLimit ?? false,
            elapsed: walltime == nil ? row.job.elapsed : nil,
            timeLimit: row.job.timeLimit,
            startTime: row.job.startTime,
            usage: usage,
            submitted: submitDate,
            workDir: row.job.workDir,
            finishedWord: finished?.outcome.word,
            finishedEnd: finished?.endDate,
            exitText: finished?.exitText,
            maintenance: maintenance?.short()
        )
    }

    init(
        row: JobRow,
        profile: ClusterProfile,
        clusterOrder: Int = 0,
        usage: JobUsageSummary? = nil,
        collectedAt: Date? = nil,
        finished: FinishedJob? = nil,
        maintenance: MaintenanceConflict? = nil
    ) {
        self.row = row
        self.profile = profile
        self.clusterOrder = clusterOrder
        self.finished = finished
        self.maintenance = finished == nil ? maintenance : nil
        let job = row.job
        if let finished {
            self.usage = nil
            submitDate = nil
            walltime = nil
            // A finished row's time is when it ended.
            endDate = finished.endDate
            return
        }
        let onNodes = row.state.occupiesNodes
        self.usage = onNodes ? usage.map(JobUsageFigures.init) : nil
        submitDate = job.submitTime.flatMap(SlurmTimestamp.parse)
        if onNodes {
            let walltime = JobWalltime(elapsed: job.elapsed, limit: job.timeLimit)
            self.walltime = walltime
            // For a job on nodes Slurm's EndTime is start + limit. Without
            // it, the limit left when the snapshot was taken.
            if let end = job.endTime.flatMap(SlurmTimestamp.parse) {
                endDate = end
            } else if let collectedAt, let remaining = walltime.remainingSeconds {
                endDate = collectedAt.addingTimeInterval(TimeInterval(remaining))
            } else {
                endDate = nil
            }
        } else {
            walltime = nil
            endDate = nil
        }
    }

    /// Items for one cluster's jobs, in the shared display order.
    static func items(
        for jobs: [Job],
        profile: ClusterProfile,
        clusterOrder: Int = 0,
        usage: [String: JobUsageSummary] = [:],
        collectedAt: Date? = nil,
        maintenance: [String: MaintenanceConflict] = [:]
    ) -> [JobListItem] {
        JobRow.rows(for: jobs, profile: profile).map { row in
            JobListItem(
                row: row,
                profile: profile,
                clusterOrder: clusterOrder,
                usage: usage[row.job.jobId],
                collectedAt: collectedAt,
                maintenance: maintenance[row.job.jobId]
            )
        }
    }

    /// Rows for the user's jobs that left the queue (`FinishedJob.shown`).
    static func finishedItems(_ records: [FinishedJob], profile: ClusterProfile, clusterOrder: Int = 0) -> [JobListItem] {
        records.map { record in
            JobListItem(
                row: JobRow(job: record.asJob, profile: profile),
                profile: profile,
                clusterOrder: clusterOrder,
                finished: record
            )
        }
    }

    var section: JobListSection.Kind {
        finished == nil ? JobListSection.Kind(row) : .finished
    }

    /// "Running", "Pending", "Held", "Won't start", "Completing": Slurm's
    /// state, except a held job and one that can never start
    /// (`SlurmState(job:)`); a finished row's outcome ("Timed out").
    var stateWord: String { finished?.outcome.word ?? row.statusText }

    /// The dot's tone: a finished row's outcome (`FinishedJobOutcome`).
    var stateTone: SlurmState { finished?.outcome.tone ?? row.slurmState }

    var stateHelp: String {
        guard let finished else {
            return row.statusHelp
        }
        var text = finished.outcome.help
        if let exit = finished.exitText {
            text += " (\(exit))"
        }
        if let raw = finished.stateText {
            text += " · Slurm: \(raw)"
        }
        return text
    }

    /// Whether the state word only repeats its section's header: "Running"
    /// under Running, "Pending" under Pending, and on a list without
    /// headers (the overview's My jobs) plain running and pending alike.
    /// Such a word is drawn in the secondary text colour, its dot keeping
    /// the tone; Held, Won't start, Completing, Failed, Timeout and the
    /// rest keep the toned word, which says something the header does not.
    /// `section` is nil on a list that shows no headers.
    func stateWordRepeatsHeader(in section: JobListSection.Kind?) -> Bool {
        var plainRunning = false
        var plainPending = false
        switch row.state {
        case .running:
            plainRunning = true
        case .pending:
            plainPending = row.slurmState == .pending
        default:
            break
        }
        switch section {
        case .running:
            return plainRunning
        case .pending:
            return plainPending
        case .other, .finished:
            return false
        case nil:
            return plainRunning || plainPending
        }
    }

    /// Where it runs ("gpu · gpu003"), or why it waits; a queued job
    /// that cannot finish before maintenance says so first.
    var placeText: String {
        if let maintenance {
            return maintenance.short()
        }
        if row.state.occupiesNodes || row.reason == nil {
            return [row.job.partition, row.nodeListText]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
        }
        return row.reason?.explanation ?? row.job.partition
    }

    /// The row as one sentence for VoiceOver (its name and id are the
    /// label): "Running in gpu on gpu003, 21 h 12 of 1 day"; "Pending in
    /// gpu, waiting for free resources, waiting 2 h 05"; with "on AIRE"
    /// after the state where the list mixes clusters.
    func spokenSentence(clusterName: String?, now: Date) -> String {
        var head = stateWord
        if let clusterName {
            head += " on \(clusterName)"
        }
        if !row.job.partition.isEmpty {
            head += " in \(row.job.partition)"
        }
        if row.state.occupiesNodes, let nodes = row.nodeListText, !nodes.isEmpty {
            head += " on \(nodes)"
        }
        var parts = [head]
        if let finished {
            if let end = finished.endDate {
                parts.append("ended " + SchedulingText.moment(end, sameDayAs: now))
            }
            if let exit = finished.exitText {
                parts.append(exit)
            }
            return parts.joined(separator: ", ")
        }
        if let maintenance {
            parts.append(maintenance.short().prefix(1).lowercased() + maintenance.short().dropFirst())
        } else if !row.state.occupiesNodes, let reason = row.reason {
            let explanation = reason.explanation
            parts.append(explanation.prefix(1).lowercased() + explanation.dropFirst())
        }
        if let walltime {
            parts.append(walltime.text)
        } else if let waited = waitedText(now: now) {
            parts.append(waited)
        }
        return parts.joined(separator: ", ")
    }

    /// A queued job with a submission time: its row says how long it has
    /// waited, a text that moves with the clock.
    var showsWait: Bool {
        row.state.isPending && submitDate != nil
    }

    /// "Waiting 2 h 05" since submission, for a queued job.
    func waitedText(now: Date) -> String? {
        guard row.state.isPending, let submitDate else {
            return nil
        }
        return "waiting " + JobListFormat.duration(seconds: Int(now.timeIntervalSince(submitDate)))
    }
}

/// One job on one cluster: Slurm ids are only unique within a cluster, so
/// every selection and action names both.
struct JobReference: Hashable, Sendable {
    let clusterID: ClusterID
    let jobID: String
}

/// Elapsed time against the limit for a job on nodes: the row's 4 pt meter
/// and "23 h 21 of 1 day".
struct JobWalltime: Equatable, Sendable {
    let elapsedSeconds: Int?
    /// nil for no limit ("infinite") or an unreadable one.
    let limitSeconds: Int?
    let limitText: String

    /// From this share of the limit on, the meter and text take the warning
    /// colour: the job is close to being killed.
    static let warningFraction = 0.9

    init(elapsed: String, limit: String) {
        elapsedSeconds = slurmElapsedSeconds(elapsed)
        let seconds = slurmDurationSeconds(limit)
        limitSeconds = seconds.flatMap { $0 > 0 ? $0 : nil }
        limitText = formatSlurmTimeLimit(limit)
    }

    /// 0...1; nil without both figures.
    var fraction: Double? {
        guard let elapsedSeconds, let limitSeconds else {
            return nil
        }
        return min(max(Double(elapsedSeconds) / Double(limitSeconds), 0), 1)
    }

    var isNearLimit: Bool {
        (fraction ?? 0) >= Self.warningFraction
    }

    var remainingSeconds: Int? {
        guard let elapsedSeconds, let limitSeconds else {
            return nil
        }
        return max(limitSeconds - elapsedSeconds, 0)
    }

    /// "23 h 21 of 1 day"; "5 min · no limit" for a job without one.
    var text: String {
        let elapsed = elapsedSeconds.map { JobListFormat.duration(seconds: $0) } ?? missingValuePlaceholder
        if limitSeconds == nil {
            return limitText == missingValuePlaceholder ? elapsed : "\(elapsed) · \(limitText)"
        }
        return "\(elapsed) of \(limitText)"
    }
}

/// The last usage sample as the row's three small figures.
struct JobUsageFigures: Equatable, Sendable {
    /// 0...100, nil for a job with no GPU figure.
    let gpuPercent: Double?
    /// Busy CPUs over allocated, 0...100 (capped).
    let cpuPercent: Double?
    /// Memory against the job's limit, 0...100.
    let memoryPercent: Double?
    let sampledAt: Date

    init(_ summary: JobUsageSummary) {
        gpuPercent = summary.meanGPUUtilization
        cpuPercent = summary.cpuFraction.map { min($0, 1) * 100 }
        memoryPercent = summary.memoryFraction.map { $0 * 100 }
        sampledAt = summary.sampledAt
    }

    init(gpuPercent: Double?, cpuPercent: Double?, memoryPercent: Double?, sampledAt: Date = Date(timeIntervalSince1970: 0)) {
        self.gpuPercent = gpuPercent
        self.cpuPercent = cpuPercent
        self.memoryPercent = memoryPercent
        self.sampledAt = sampledAt
    }

    /// The figure the Usage column sorts by: GPU utilisation, or CPU for a
    /// job with no GPU figure.
    var sortValue: Double? {
        gpuPercent ?? cpuPercent
    }

    static func text(_ percent: Double?) -> String {
        percent.map { "\(Int($0.rounded()))%" } ?? missingValuePlaceholder
    }
}

// MARK: - Sections

/// A section of the list: Running, then Pending (held jobs at its end),
/// then Other (suspended, finishing or unknown states) when there are any.
struct JobListSection: Identifiable, Equatable {
    enum Kind: Int, CaseIterable, Sendable {
        case running
        case pending
        case other
        /// The user's jobs that left the queue in the last 24 h (sacct),
        /// collapsed until opened.
        case finished

        init(_ row: JobRow) {
            if row.state.occupiesNodes {
                self = .running
            } else if row.state.isPending {
                self = .pending
            } else {
                self = .other
            }
        }

        var title: String {
            switch self {
            case .running: return "Running"
            case .pending: return "Pending"
            case .other: return "Other"
            case .finished: return "Finished · last 24 h"
            }
        }
    }

    let kind: Kind
    let items: [JobListItem]

    var id: Kind { kind }
    var title: String { kind.title }

    /// Jobs the section stands for: array remainders count as their
    /// queued tasks.
    var jobCount: Int {
        items.reduce(0) { $0 + $1.row.multiplicity }
    }

    /// The header's count: "3", or "61 in 2 rows" when array remainders
    /// stand for many jobs.
    var countText: String {
        let jobs = jobCount
        return jobs == items.count ? "\(jobs)" : "\(groupedNumber(jobs)) in \(pluralized(items.count, "row"))"
    }

    /// The sections in display order, each sorted, empty ones left out.
    static func sections(_ items: [JobListItem], sort: JobListSort = .default, filter: String = "") -> [JobListSection] {
        let query = JobListFilter(filter)
        let shown = items.filter(query.matches)
        return Kind.allCases.compactMap { kind in
            let members = shown.filter { $0.section == kind }
            guard !members.isEmpty else {
                return nil
            }
            return JobListSection(kind: kind, items: sort.sorted(members, in: kind))
        }
    }
}

// MARK: - Columns

/// The list's columns, in the order they stand. Usage only appears while
/// job sampling is on; Cluster only in the overview's list across clusters.
enum JobListColumn: String, CaseIterable, Identifiable, Sendable {
    case state
    case cluster
    case job
    case place
    case time
    case usage

    var id: String { rawValue }

    var title: String {
        switch self {
        case .state: return "State"
        case .cluster: return "Cluster"
        case .job: return "Job"
        case .place: return "Where"
        case .time: return "Time"
        case .usage: return "GPU · CPU · Mem"
        }
    }

    /// The narrowest each column gets; the fixed ones are always this
    /// wide (`JobListLayout` shares out the rest).
    var width: CGFloat {
        switch self {
        case .state: return 92
        case .cluster: return 76
        case .job: return 160
        case .place: return 120
        case .time: return 156
        case .usage: return 132
        }
    }

    /// Job and where it runs share the room the fixed columns leave.
    var isFlexible: Bool {
        self == .job || self == .place
    }

    /// The order columns leave the list when it gets narrow: usage first,
    /// then where the job runs. State, cluster, job and time always stay.
    static let dropOrder: [JobListColumn] = [.usage, .place]

    /// Where the job runs takes this share of the flexible room, up to
    /// `placeMaximumWidth`; the job column takes the rest.
    static let placeShare: CGFloat = 0.4
    static let placeMaximumWidth: CGFloat = 300

    /// Space between columns, and inside a row on either side.
    static let spacing: CGFloat = 12
    static let rowInset: CGFloat = 8

    /// The columns that fit `width`: every column wanted, then dropping
    /// `dropOrder` one by one until the minimum widths fit.
    static func visible(forWidth width: CGFloat, showsUsage: Bool, showsCluster: Bool) -> [JobListColumn] {
        var columns = allCases.filter { column in
            switch column {
            case .usage: return showsUsage
            case .cluster: return showsCluster
            default: return true
            }
        }
        for candidate in dropOrder where requiredWidth(columns) > width {
            columns.removeAll { $0 == candidate }
        }
        return columns
    }

    /// The narrowest a row of these columns can be.
    static func requiredWidth(_ columns: [JobListColumn]) -> CGFloat {
        let widths = columns.reduce(0) { $0 + $1.width }
        let gaps = CGFloat(max(columns.count - 1, 0)) * spacing
        return widths + gaps + 2 * rowInset
    }
}

/// The columns that fit a width, and how wide each one is: the fixed
/// columns at their width, then where the job runs at 40 % of the room
/// left (within its minimum and `placeMaximumWidth`) and the job column
/// with the rest. The header and every row use the same widths, so they
/// line up whatever the scroller.
struct JobListLayout: Equatable, Sendable {
    let columns: [JobListColumn]
    let widths: [JobListColumn: CGFloat]

    init(width: CGFloat, showsUsage: Bool, showsCluster: Bool) {
        let columns = JobListColumn.visible(forWidth: width, showsUsage: showsUsage, showsCluster: showsCluster)
        self.columns = columns
        var widths: [JobListColumn: CGFloat] = [:]
        let fixed = columns.filter { !$0.isFlexible }
        for column in fixed {
            widths[column] = column.width
        }
        let gaps = CGFloat(max(columns.count - 1, 0)) * JobListColumn.spacing
        let room = width - 2 * JobListColumn.rowInset - gaps - fixed.reduce(0) { $0 + $1.width }
        if columns.contains(.place) {
            let place = min(max((room * JobListColumn.placeShare).rounded(.down), JobListColumn.place.width), JobListColumn.placeMaximumWidth)
            widths[.place] = place
            widths[.job] = max(room - place, JobListColumn.job.width)
        } else {
            widths[.job] = max(room, JobListColumn.job.width)
        }
        self.widths = widths
    }

    func width(of column: JobListColumn) -> CGFloat {
        widths[column] ?? column.width
    }
}

// MARK: - Sorting

/// How the list is ordered. The default reads the queue as it moves: the
/// running jobs that end soonest first, then the pending jobs that have
/// waited longest. A header click sorts by that column; a second click on
/// it reverses. Sections are sorted on their own, so a sort never mixes
/// running and pending jobs.
struct JobListSort: Equatable, Sendable {
    var column: JobListColumn
    var ascending: Bool

    static let `default` = JobListSort(column: .time, ascending: true)

    /// A header click: the same column flips direction, another column
    /// starts ascending.
    func toggled(_ clicked: JobListColumn) -> JobListSort {
        if clicked == column {
            return JobListSort(column: column, ascending: !ascending)
        }
        return JobListSort(column: clicked, ascending: true)
    }

    /// `items` (one section) in this order. A row missing the column's key
    /// (no end time, no usage sample) goes last in either direction; ties
    /// fall back to the default order, then the cluster and the job id, so
    /// the order is total and stable.
    func sorted(_ items: [JobListItem], in kind: JobListSection.Kind) -> [JobListItem] {
        items.sorted { lhs, rhs in
            if let decided = Self.decide(lhs, rhs, by: column, ascending: ascending, in: kind) {
                return decided
            }
            if column != .time, let decided = Self.decide(lhs, rhs, by: .time, ascending: true, in: kind) {
                return decided
            }
            return Self.tieBreak(lhs, rhs)
        }
    }

    /// Whether `lhs` goes before `rhs` by `column` alone; nil on a tie.
    private static func decide(_ lhs: JobListItem, _ rhs: JobListItem, by column: JobListColumn, ascending: Bool, in kind: JobListSection.Kind) -> Bool? {
        // In time order, held jobs end the Pending section either way: they
        // will not start however long they have waited.
        if column == .time, kind == .pending, lhs.row.isHeld != rhs.row.isHeld {
            return !lhs.row.isHeld
        }
        let leftMissing = isMissing(lhs, column, in: kind)
        let rightMissing = isMissing(rhs, column, in: kind)
        if leftMissing != rightMissing {
            return rightMissing
        }
        guard !leftMissing else {
            return nil
        }
        switch compare(lhs, rhs, by: column, in: kind) {
        case .orderedAscending: return ascending
        case .orderedDescending: return !ascending
        case .orderedSame: return nil
        }
    }

    private static func isMissing(_ item: JobListItem, _ column: JobListColumn, in kind: JobListSection.Kind) -> Bool {
        switch column {
        case .time:
            switch kind {
            case .running: return item.endDate == nil
            case .pending: return item.submitDate == nil
            case .other: return false
            case .finished: return item.endDate == nil
            }
        case .usage:
            return item.usage?.sortValue == nil
        case .state, .cluster, .job, .place:
            return false
        }
    }

    /// Ascending by `column`, both keys present.
    private static func compare(_ lhs: JobListItem, _ rhs: JobListItem, by column: JobListColumn, in kind: JobListSection.Kind) -> ComparisonResult {
        switch column {
        case .state:
            return compare(jobDisplayRank(lhs.job), jobDisplayRank(rhs.job))
                .then(lhs.stateWord.localizedStandardCompare(rhs.stateWord))
        case .cluster:
            return compare(lhs.clusterOrder, rhs.clusterOrder)
        case .job:
            return lhs.job.name.localizedStandardCompare(rhs.job.name)
        case .place:
            return lhs.placeText.localizedStandardCompare(rhs.placeText)
        case .time:
            switch kind {
            case .running:
                // Soonest end first.
                return compare(lhs.endDate ?? .distantFuture, rhs.endDate ?? .distantFuture)
            case .pending:
                // The longest waiting (earliest submitted) first; held jobs
                // were put last in `decide`.
                return compare(lhs.submitDate ?? .distantFuture, rhs.submitDate ?? .distantFuture)
            case .other:
                return .orderedSame
            case .finished:
                // The most recent end first.
                return compare(rhs.endDate ?? .distantPast, lhs.endDate ?? .distantPast)
            }
        case .usage:
            return compare(lhs.usage?.sortValue ?? 0, rhs.usage?.sortValue ?? 0)
        }
    }

    private static func compare<T: Comparable>(_ lhs: T, _ rhs: T) -> ComparisonResult {
        lhs < rhs ? .orderedAscending : (lhs > rhs ? .orderedDescending : .orderedSame)
    }

    /// Cluster order, then job id in natural order (9 before 10).
    private static func tieBreak(_ lhs: JobListItem, _ rhs: JobListItem) -> Bool {
        if lhs.clusterOrder != rhs.clusterOrder {
            return lhs.clusterOrder < rhs.clusterOrder
        }
        if lhs.clusterID != rhs.clusterID {
            return lhs.clusterID.rawValue < rhs.clusterID.rawValue
        }
        return lhs.job.jobId.localizedStandardCompare(rhs.job.jobId) == .orderedAscending
    }
}

private extension ComparisonResult {
    /// This result, or `next` when this one is a tie.
    func then(_ next: @autoclosure () -> ComparisonResult) -> ComparisonResult {
        self == .orderedSame ? next() : self
    }
}

// MARK: - Filter

/// The tab row's filter: every word must appear in the job's name, id,
/// partition or state (case and accents ignored), so "gpu run" finds the
/// running jobs on gpu partitions.
struct JobListFilter: Equatable, Sendable {
    let words: [String]

    init(_ text: String) {
        words = text
            .split(whereSeparator: { $0.isWhitespace })
            .map { Self.fold(String($0)) }
            .filter { !$0.isEmpty }
    }

    var isEmpty: Bool { words.isEmpty }

    func matches(_ item: JobListItem) -> Bool {
        guard !words.isEmpty else {
            return true
        }
        let job = item.job
        let haystack = [job.name, job.jobId, job.displayJobID, job.partition, item.stateWord, job.state]
            .map(Self.fold)
        return words.allSatisfy { word in
            haystack.contains { $0.contains(word) }
        }
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}

// MARK: - Page header

/// What the Jobs page shows above its list. With no job in the queue the
/// summary line goes (its zeros and dash say what the empty state says),
/// and the queue chart stays only while its window has points; with jobs,
/// both show, the chart as its caption alone when the window is empty.
struct JobsPageHeader: Equatable, Sendable {
    let showsSummary: Bool
    let showsQueueHistory: Bool

    init(hasJobs: Bool, historyHasPoints: Bool) {
        showsSummary = hasJobs
        showsQueueHistory = hasJobs || historyHasPoints
    }
}

// MARK: - Summary line

/// The line above the list: Running, Pending (and Held when any), the GPUs
/// the running jobs hold, and when the first of them reaches its limit.
/// Held jobs are counted apart from pending ones, as on every surface
/// (HPCCore `JobQueueCounts`).
struct JobsSummaryLine: Equatable, Sendable {
    let counts: JobQueueCounts
    /// GPUs held by running jobs, per model, most first ("" for untyped
    /// requests). Models are never added together.
    let gpusHeld: [GPUHolding]
    /// The running job that reaches its limit first.
    let soonestEnd: Date?
    let soonestEndJobName: String?

    struct GPUHolding: Equatable, Sendable {
        let model: String
        let count: Int
    }

    init(items: [JobListItem]) {
        counts = JobQueueCounts(jobs: items.map(\.job))
        var byModel: [String: Int] = [:]
        var soonest: JobListItem?
        for item in items where item.row.state.occupiesNodes {
            if item.row.gpuCount > 0 {
                byModel[item.row.gpu?.modelDisplayName ?? "", default: 0] += item.row.gpuCount
            }
            if let end = item.endDate, end < (soonest?.endDate ?? .distantFuture) {
                soonest = item
            }
        }
        gpusHeld = byModel
            .map { GPUHolding(model: $0.key, count: $0.value) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.model < $1.model }
        soonestEnd = soonest?.endDate
        soonestEndJobName = soonest?.job.name
    }

    /// "4", or "2 + 1" with several models (labelled in `gpuLabel`).
    var gpuFigure: String {
        gpusHeld.isEmpty ? "0" : gpusHeld.map { "\($0.count)" }.joined(separator: " + ")
    }

    /// "H200 GPUs held", "H200 + L40 GPUs held", "GPUs held".
    var gpuLabel: String {
        let models = gpusHeld.map(\.model).filter { !$0.isEmpty }
        guard models.count == gpusHeld.count, !models.isEmpty else {
            return "GPUs held"
        }
        return models.joined(separator: " + ") + " GPUs held"
    }

    /// "in 37 min", "in 2 h 05", "now" once the time has passed; the
    /// placeholder without a running job with a limit.
    func soonestEndFigure(now: Date) -> String {
        guard let soonestEnd else {
            return missingValuePlaceholder
        }
        let seconds = Int(soonestEnd.timeIntervalSince(now))
        return seconds < 60 ? "now" : "in " + JobListFormat.duration(seconds: seconds)
    }
}

// MARK: - Keyboard

/// The arrow keys on the list: up and down move the selection one row in
/// display order, across sections; from no selection, down takes the
/// first row and up the last. The ends do not wrap.
enum JobListNavigation {
    static func moved(_ selection: JobReference?, by step: Int, in order: [JobReference]) -> JobReference? {
        guard !order.isEmpty else {
            return nil
        }
        guard let selection, let index = order.firstIndex(of: selection) else {
            return step >= 0 ? order.first : order.last
        }
        return order[min(max(index + step, 0), order.count - 1)]
    }

    /// The rows in display order, as the arrow keys walk them.
    static func order(of sections: [JobListSection]) -> [JobReference] {
        sections.flatMap { $0.items.map(\.id) }
    }
}

// MARK: - Wording

enum JobListFormat {
    /// The row menu's first line, naming the job it acts on (a right-click
    /// does not select the row): "name · id", a long name shortened in its
    /// middle, as the row shortens it, so the menu keeps a menu's width.
    static func menuTitle(for job: Job, maxNameLength: Int = 40) -> String {
        guard !job.name.isEmpty else {
            return "Job \(job.displayJobID)"
        }
        return "\(middleShortened(job.name, to: maxNameLength)) · \(job.displayJobID)"
    }

    /// At most `limit` characters, the middle replaced by an ellipsis:
    /// both ends of a pipeline's name survive ("sweep-baseli…-score").
    static func middleShortened(_ text: String, to limit: Int) -> String {
        guard text.count > limit, limit > 2 else {
            return text
        }
        let kept = limit - 1
        return String(text.prefix(kept - kept / 2)) + "…" + String(text.suffix(kept / 2))
    }

    /// A compact duration for rows and figures: "45 s", "37 min",
    /// "23 h 21" (hours and minutes), "1 day 4 h", "3 days" — the app's
    /// one duration wording in its compact form.
    static func duration(seconds total: Int) -> String {
        slurmDurationText(seconds: total, compact: true)
    }
}
