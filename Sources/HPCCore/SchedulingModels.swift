import Foundation

// Scheduling details: what the collector's `--scheduling` queries return
// (reservations, the user's jobs that ended in the last 24 h, fair share,
// pending jobs' priorities) and how each query went. Every type decodes
// leniently: an odd field is nil, never a lost snapshot.

/// The four read-only queries `--scheduling` can run, by their section names.
public enum SchedulingQuery: String, CaseIterable, Codable, Sendable {
    /// `scontrol -o show reservation`
    case reservations
    /// `sacct -u "$USER" -X -n -P -S now-1days …`
    case finishedJobs = "finished_jobs"
    /// `sshare -U -n -P -o Account,User,RawShares,NormShares,RawUsage,EffectvUsage,FairShare`
    case fairShare = "fair_share"
    /// `sprio -u "$USER" -h -o '%i|%Y|%A|%F|%J|%P|%Q|%N'`
    case priorities
}

/// How one scheduling query went this time. Never a warning: a query that
/// did not answer only makes its place say it is not available right now.
public struct SchedulingQueryStatus: Codable, Equatable, Sendable {
    public enum Outcome: String, Sendable {
        case ok
        case failed
        case timeout
        /// The command is not installed on the login node.
        case missing
        /// No `timeout` could bound it, so it never ran.
        case noTimeout = "no-timeout"
        /// Too little of the round trip's budget was left to start it.
        case budget
        /// The round trip ended before it finished.
        case cut
    }

    public let status: String
    /// The first line of an unexpected answer, or why it did not run.
    public let note: String?
    /// Lines the command printed (the collector keeps the last 1000).
    public let lines: Int?

    public init(status: String, note: String? = nil, lines: Int? = nil) {
        self.status = status
        self.note = note
        self.lines = lines
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        status = container.lenientString(.status)
        note = container.lenientOptional(String.self, .note)
        lines = container.lenientOptional(Int.self, .lines)
    }

    /// An outcome this build does not know counts as failed.
    public var outcome: Outcome {
        Outcome(rawValue: status) ?? .failed
    }
}

/// One reservation (`scontrol -o show reservation`).
public struct Reservation: Codable, Equatable, Sendable, Identifiable {
    public let name: String
    /// ACTIVE or INACTIVE; a recurring reservation shows its next occurrence.
    public let state: String?
    /// Cluster-local times as scontrol prints them.
    public let startTime: String?
    public let endTime: String?
    public let duration: String?
    /// The hostlist as printed, and the node names it expands to.
    public let nodeList: String?
    public let nodes: [String]
    public let nodeCount: Int?
    public let partition: String?
    /// MAINT, IGNORE_JOBS, SPEC_NODES, ALL_NODES, DAILY, FLEX, …
    public let flags: [String]
    public let users: String?
    public let accounts: String?
    public let features: String?

    enum CodingKeys: String, CodingKey {
        case name
        case state
        case startTime = "start_time"
        case endTime = "end_time"
        case duration
        case nodeList = "node_list"
        case nodes
        case nodeCount = "node_count"
        case partition
        case flags
        case users
        case accounts
        case features
    }

    public init(
        name: String,
        state: String? = nil,
        startTime: String? = nil,
        endTime: String? = nil,
        duration: String? = nil,
        nodeList: String? = nil,
        nodes: [String] = [],
        nodeCount: Int? = nil,
        partition: String? = nil,
        flags: [String] = [],
        users: String? = nil,
        accounts: String? = nil,
        features: String? = nil
    ) {
        self.name = name
        self.state = state
        self.startTime = startTime
        self.endTime = endTime
        self.duration = duration
        self.nodeList = nodeList
        self.nodes = nodes
        self.nodeCount = nodeCount
        self.partition = partition
        self.flags = flags
        self.users = users
        self.accounts = accounts
        self.features = features
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        state = container.lenientOptional(String.self, .state)
        startTime = container.lenientOptional(String.self, .startTime)
        endTime = container.lenientOptional(String.self, .endTime)
        duration = container.lenientOptional(String.self, .duration)
        nodeList = container.lenientOptional(String.self, .nodeList)
        nodes = container.lenientOptional([String].self, .nodes) ?? []
        nodeCount = container.lenientOptional(Int.self, .nodeCount)
        partition = container.lenientOptional(String.self, .partition)
        flags = container.lenientOptional([String].self, .flags) ?? []
        users = container.lenientOptional(String.self, .users)
        accounts = container.lenientOptional(String.self, .accounts)
        features = container.lenientOptional(String.self, .features)
    }

    public var id: String { name }
    /// A maintenance window: Slurm starts no job that would run into it.
    public var isMaintenance: Bool { flags.contains("MAINT") }
    public var coversAllNodes: Bool { flags.contains("ALL_NODES") }
}

/// One of the user's jobs that ended in the last 24 h (`sacct -X`).
public struct FinishedJob: Codable, Equatable, Sendable, Identifiable {
    /// '123', '123_4' (an array task), or '123_[5-9]' (tasks that never ran).
    public let jobId: String
    public let name: String
    public let partition: String?
    /// COMPLETED, FAILED, CANCELLED, TIMEOUT, OUT_OF_MEMORY, NODE_FAIL,
    /// PREEMPTED, BOOT_FAIL, DEADLINE, REVOKED, or ENDED.
    public let state: String
    /// sacct's whole state when it says more ("CANCELLED by 12345").
    public let stateText: String?
    public let exitCode: Int?
    public let signal: Int?
    public let elapsed: String?
    public let timeLimit: String?
    public let startTime: String?
    public let endTime: String
    public let nodeList: String?

    enum CodingKeys: String, CodingKey {
        case jobId = "job_id"
        case name
        case partition
        case state
        case stateText = "state_text"
        case exitCode = "exit_code"
        case signal
        case elapsed
        case timeLimit = "time_limit"
        case startTime = "start_time"
        case endTime = "end_time"
        case nodeList = "node_list"
    }

    public init(
        jobId: String,
        name: String = "",
        partition: String? = nil,
        state: String,
        stateText: String? = nil,
        exitCode: Int? = nil,
        signal: Int? = nil,
        elapsed: String? = nil,
        timeLimit: String? = nil,
        startTime: String? = nil,
        endTime: String,
        nodeList: String? = nil
    ) {
        self.jobId = jobId
        self.name = name
        self.partition = partition
        self.state = state
        self.stateText = stateText
        self.exitCode = exitCode
        self.signal = signal
        self.elapsed = elapsed
        self.timeLimit = timeLimit
        self.startTime = startTime
        self.endTime = endTime
        self.nodeList = nodeList
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        jobId = try container.decode(String.self, forKey: .jobId)
        name = container.lenientString(.name)
        partition = container.lenientOptional(String.self, .partition)
        state = container.lenientOptional(String.self, .state) ?? "ENDED"
        stateText = container.lenientOptional(String.self, .stateText)
        exitCode = container.lenientOptional(Int.self, .exitCode)
        signal = container.lenientOptional(Int.self, .signal)
        elapsed = container.lenientOptional(String.self, .elapsed)
        timeLimit = container.lenientOptional(String.self, .timeLimit)
        startTime = container.lenientOptional(String.self, .startTime)
        endTime = container.lenientString(.endTime)
        nodeList = container.lenientOptional(String.self, .nodeList)
    }

    public var id: String { jobId }
}

/// One of the user's fair-share rows (`sshare -U`): one per account, or
/// per account and partition.
public struct FairShareRow: Codable, Equatable, Sendable {
    public let account: String
    public let user: String?
    public let rawShares: Int?
    public let normShares: Double?
    public let rawUsage: Int?
    public let effectiveUsage: Double?
    /// Slurm's fair-share factor, 0 to 1: higher means more priority.
    public let fairShare: Double?

    enum CodingKeys: String, CodingKey {
        case account
        case user
        case rawShares = "raw_shares"
        case normShares = "norm_shares"
        case rawUsage = "raw_usage"
        case effectiveUsage = "effective_usage"
        case fairShare = "fair_share"
    }

    public init(
        account: String,
        user: String? = nil,
        rawShares: Int? = nil,
        normShares: Double? = nil,
        rawUsage: Int? = nil,
        effectiveUsage: Double? = nil,
        fairShare: Double? = nil
    ) {
        self.account = account
        self.user = user
        self.rawShares = rawShares
        self.normShares = normShares
        self.rawUsage = rawUsage
        self.effectiveUsage = effectiveUsage
        self.fairShare = fairShare
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        account = try container.decode(String.self, forKey: .account)
        user = container.lenientOptional(String.self, .user)
        rawShares = container.lenientOptional(Int.self, .rawShares)
        normShares = container.lenientOptional(Double.self, .normShares)
        rawUsage = container.lenientOptional(Int.self, .rawUsage)
        effectiveUsage = container.lenientOptional(Double.self, .effectiveUsage)
        fairShare = container.lenientOptional(Double.self, .fairShare)
    }
}

/// A pending job's priority and its weighted parts (`sprio`).
public struct JobPriority: Codable, Equatable, Sendable {
    public let jobId: String
    public let priority: Double?
    public let age: Double?
    public let fairShare: Double?
    public let jobSize: Double?
    public let partition: Double?
    public let qos: Double?
    public let nice: Double?

    enum CodingKeys: String, CodingKey {
        case jobId = "job_id"
        case priority
        case age
        case fairShare = "fair_share"
        case jobSize = "job_size"
        case partition
        case qos
        case nice
    }

    public init(
        jobId: String,
        priority: Double? = nil,
        age: Double? = nil,
        fairShare: Double? = nil,
        jobSize: Double? = nil,
        partition: Double? = nil,
        qos: Double? = nil,
        nice: Double? = nil
    ) {
        self.jobId = jobId
        self.priority = priority
        self.age = age
        self.fairShare = fairShare
        self.jobSize = jobSize
        self.partition = partition
        self.qos = qos
        self.nice = nice
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        jobId = try container.decode(String.self, forKey: .jobId)
        priority = container.lenientOptional(Double.self, .priority)
        age = container.lenientOptional(Double.self, .age)
        fairShare = container.lenientOptional(Double.self, .fairShare)
        jobSize = container.lenientOptional(Double.self, .jobSize)
        partition = container.lenientOptional(Double.self, .partition)
        qos = container.lenientOptional(Double.self, .qos)
        nice = container.lenientOptional(Double.self, .nice)
    }

    /// sprio prints a job's own id; a pending array's remainder may come as
    /// '123_[4-9]'. The id the job list uses: '123'.
    public var queueJobID: String {
        if let bracket = jobId.range(of: "_[") {
            return String(jobId[..<bracket.lowerBound])
        }
        return jobId
    }
}
