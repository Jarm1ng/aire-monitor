import HPCCore
import Foundation

// What the overview page derives from the sessions, kept apart from the
// views so it can be unit-tested. Two rules run through all of it:
// - Capacity from different clusters is never added together: an L40S and
//   an H200 are different pools, and the /users home quota is one NFS
//   export every cluster reports. (The user's own job counts may be summed —
//   they are the same person's work.)
// - A cluster without a snapshot is named as missing, never counted as zero.

// MARK: - Inputs

/// The slice of one session the overview reads. `init(session:)` builds it
/// from the live session; tests build it directly.
struct OverviewClusterInput {
    let profile: ClusterProfile
    let isEnabled: Bool
    let phase: ClusterPresentation.Phase
    let snapshot: ClusterSnapshot?
    let fleet: GPUFleet
    let errorMessage: String?
    /// Slurm failing over a healthy connection ("Slurm error on Calder: …").
    let schedulerIssue: String?
    /// The last failed refresh (automatic ones included), until a success.
    let refreshFailure: RefreshFailure?
    /// The last usage sample per running job (`ClusterSession.jobUsage`).
    let usage: [String: JobUsageSummary]
    /// Current and coming reservations (scheduling details).
    let reservations: [Reservation]

    init(
        profile: ClusterProfile,
        isEnabled: Bool = true,
        phase: ClusterPresentation.Phase,
        snapshot: ClusterSnapshot?,
        fleet: GPUFleet? = nil,
        errorMessage: String? = nil,
        schedulerIssue: String? = nil,
        refreshFailure: RefreshFailure? = nil,
        usage: [String: JobUsageSummary] = [:],
        reservations: [Reservation] = []
    ) {
        self.profile = profile
        self.isEnabled = isEnabled
        self.phase = phase
        self.snapshot = snapshot
        self.fleet = fleet ?? GPUFleet(nodes: snapshot?.nodes ?? [])
        self.errorMessage = errorMessage
        self.schedulerIssue = schedulerIssue
        self.refreshFailure = refreshFailure
        self.usage = usage
        self.reservations = reservations
    }

    @MainActor
    init(session: ClusterSession) {
        self.init(
            profile: session.profile,
            isEnabled: session.isEnabled,
            phase: session.presentation.phase,
            snapshot: session.snapshot,
            // Cached on the session per snapshot; never rebuilt per render.
            fleet: session.gpuFleet,
            errorMessage: session.errorMessage,
            schedulerIssue: session.schedulerIssue,
            refreshFailure: session.lastRefreshFailure,
            usage: session.jobUsage,
            reservations: session.scheduling.reservations.rows ?? []
        )
    }

    var isLive: Bool { phase == .live }
}

// MARK: - Digest

/// Everything the page needs across clusters, computed once per render in a
/// single pass. Per-cluster headline figures are NOT computed here: each
/// card builds its own `OverviewClusterStats` once, so nothing is derived
/// twice.
struct OverviewDigest {
    let clusterCount: Int
    let liveCount: Int
    let signingInCount: Int
    /// Enabled clusters that have a snapshot (live or cached), in catalog order.
    let reporting: [OverviewClusterReport]
    /// Enabled clusters with no snapshot yet.
    let missing: [OverviewMissingCluster]
    /// Clusters the user switched off. Their cached data is not shown.
    let disabled: [ClusterProfile]
    /// Jobs from every reporting cluster, as list rows (cluster-qualified).
    let jobItems: [JobListItem]
    /// The user's jobs across reporting clusters (array remainders count
    /// every queued task).
    let counts: JobQueueCounts
    /// One line per cluster with something that needs the user's attention.
    let attention: [OverviewAttentionLine]

    @MainActor
    init(sessions: [ClusterSession]) {
        self.init(clusters: sessions.map(OverviewClusterInput.init(session:)))
    }

    init(clusters: [OverviewClusterInput], now: Date = Date()) {
        var live = 0
        var signingIn = 0
        var reporting: [OverviewClusterReport] = []
        var missing: [OverviewMissingCluster] = []
        var disabled: [ClusterProfile] = []
        var jobItems: [JobListItem] = []
        var attention: [OverviewAttentionLine] = []
        var counts = JobQueueCounts()

        for (order, cluster) in clusters.enumerated() {
            switch cluster.phase {
            case .live:
                live += 1
            case .signingIn, .queued:
                signingIn += 1
            default:
                break
            }
            guard cluster.isEnabled else {
                disabled.append(cluster.profile)
                continue
            }
            guard let snapshot = cluster.snapshot else {
                missing.append(OverviewMissingCluster(profile: cluster.profile, phase: cluster.phase))
                if let error = Self.nonEmpty(cluster.errorMessage) {
                    attention.append(OverviewAttentionLine(
                        profile: cluster.profile,
                        items: [OverviewAttention.errorItem(error, refreshFailure: cluster.refreshFailure, isLive: cluster.isLive)]
                    ))
                } else if let failure = cluster.refreshFailure, failure.kind == .configuration,
                          let item = OverviewAttention.refreshFailureItem(failure, isLive: cluster.isLive) {
                    // A setup problem stops every refresh before the first
                    // snapshot; "not connected" alone would hide why.
                    attention.append(OverviewAttentionLine(profile: cluster.profile, items: [item]))
                }
                continue
            }
            let clusterCounts = JobQueueCounts(jobs: snapshot.jobs)
            counts.running += clusterCounts.running
            counts.pending += clusterCounts.pending
            counts.held += clusterCounts.held
            counts.other += clusterCounts.other
            reporting.append(
                OverviewClusterReport(
                    profile: cluster.profile,
                    collectedAt: snapshot.collectedAt,
                    isLive: cluster.isLive,
                    counts: clusterCounts
                )
            )
            jobItems += JobListItem.items(
                for: snapshot.jobs,
                profile: cluster.profile,
                clusterOrder: order,
                usage: cluster.usage,
                collectedAt: SlurmTimestamp.parse(snapshot.collectedAt)
            )
            let items = OverviewAttention.items(
                snapshot: snapshot,
                fleet: cluster.fleet,
                counts: clusterCounts,
                errorMessage: cluster.errorMessage,
                schedulerIssue: cluster.schedulerIssue,
                refreshFailure: cluster.refreshFailure,
                isLive: cluster.isLive
            )
            var clusterItems = items
            if let maintenance = OverviewAttention.maintenanceItem(
                jobs: snapshot.jobs,
                reservations: cluster.reservations,
                nodes: snapshot.nodes,
                now: now
            ) {
                clusterItems.append(maintenance)
            }
            if !clusterItems.isEmpty {
                attention.append(OverviewAttentionLine(profile: cluster.profile, items: clusterItems))
            }
        }
        clusterCount = clusters.count
        liveCount = live
        signingInCount = signingIn
        self.reporting = reporting
        self.missing = missing
        self.disabled = disabled
        self.jobItems = jobItems
        self.counts = counts
        self.attention = attention
    }

    /// Ages further apart than this are spelled out per cluster: a live
    /// cluster next to an hour-old cache must not read "updated just now".
    /// One maximum backoff interval covers ordinary timer skew.
    static let ageSpreadThreshold: TimeInterval = HPCDefaults.maximumRefreshInterval

    /// "2 clusters · 2 live · updated 12 s ago", or with diverging ages
    /// "2 clusters · 1 live · AIRE just now · Calder 1 h ago". The single
    /// age is the OLDEST snapshot, so it never flatters a stale cluster.
    func summary(now: Date) -> String {
        var parts = [clusterCount == 1 ? "1 cluster" : "\(clusterCount) clusters"]
        parts.append(liveCount == 0 ? "none live" : "\(liveCount) live")
        if signingInCount > 0 {
            parts.append("\(signingInCount) signing in")
        }
        if !disabled.isEmpty {
            parts.append("\(disabled.count) off")
        }
        let dated = reporting.compactMap { report in
            SlurmTimestamp.parse(report.collectedAt).map { (report.profile, $0) }
        }
        if dated.isEmpty {
            parts.append(reporting.isEmpty ? "no data yet" : "age unknown")
        } else {
            let dates = dated.map(\.1)
            let oldest = dates.min() ?? now
            let newest = dates.max() ?? now
            if dated.count > 1, newest.timeIntervalSince(oldest) > Self.ageSpreadThreshold {
                for (profile, date) in dated {
                    parts.append("\(profile.displayName) \(SlurmTimestamp.ageText(from: date, now: now))")
                }
            } else {
                parts.append("updated \(SlurmTimestamp.ageText(from: oldest, now: now))")
            }
        }
        return parts.joined(separator: " · ")
    }

    var jobsSubtitle: String {
        guard !reporting.isEmpty else {
            return "no snapshot yet"
        }
        let total = counts.total == 1 ? "1 job" : "\(counts.total) jobs"
        return "\(total) · \(counts.summary)"
    }

    /// The overview's list: up to `limit` rows across clusters in the Jobs
    /// list's default order (running jobs that end soonest first, then the
    /// pending ones that have waited longest; both are times, so they
    /// compare across clusters where Slurm ids do not), and for each
    /// cluster with rows left out, a way to the rest on its own page.
    func jobList(limit: Int) -> OverviewJobList {
        let ordered = JobListSection.sections(jobItems).flatMap(\.items)
        let shown = Array(ordered.prefix(limit))
        let shownIDs = Set(shown.map(\.id))
        var showAll: [OverviewJobList.ShowAll] = []
        for report in reporting {
            let clusterItems = ordered.filter { $0.clusterID == report.profile.id }
            let hidden = clusterItems.filter { !shownIDs.contains($0.id) }
            if !hidden.isEmpty {
                showAll.append(OverviewJobList.ShowAll(profile: report.profile, jobCount: report.counts.total))
            }
        }
        return OverviewJobList(rows: shown, showAll: showAll)
    }

    /// Every attention item as a row of its own, the most severe first;
    /// clusters keep their catalogue order within a severity.
    var attentionRows: [OverviewAttentionRow] {
        let rows = attention.flatMap { line in
            line.items.map { OverviewAttentionRow(profile: line.profile, item: $0) }
        }
        return rows.enumerated()
            .sorted { lhs, rhs in
                let left = lhs.element.item.tone.severityRank
                let right = rhs.element.item.tone.severityRank
                return left != right ? left < right : lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    /// Explains an empty combined queue without overstating it: clusters
    /// that are not reporting are named as unknown, not as empty.
    var emptyQueueDetail: String {
        let reportingNames = SessionActionConfirmation.join(reporting.map(\.profile.displayName))
        var detail = "Nothing is queued or running for you on \(reportingNames)."
        // A signed-in cluster whose first snapshot is still on its way is
        // "loading", not "not connected": calling it disconnected would
        // invite a needless second sign-in and Duo push.
        let loading = missing.filter { $0.phase == .loadingFirstSnapshot || $0.phase == .checking }
        let unreachable = missing.filter { $0.phase != .loadingFirstSnapshot && $0.phase != .checking }
        if !loading.isEmpty {
            let names = SessionActionConfirmation.join(loading.map(\.profile.displayName))
            detail += " \(names) \(loading.count == 1 ? "is" : "are") still loading."
        }
        if !unreachable.isEmpty {
            let names = SessionActionConfirmation.join(unreachable.map(\.profile.displayName))
            detail += " \(names) \(unreachable.count == 1 ? "is" : "are") not connected, so \(unreachable.count == 1 ? "its" : "their") queue is unknown."
        }
        return detail
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return nil
        }
        return text
    }
}

/// An enabled cluster that has no snapshot yet.
struct OverviewMissingCluster: Identifiable {
    let profile: ClusterProfile
    let phase: ClusterPresentation.Phase

    var id: ClusterID { profile.id }

}

/// One enabled cluster that has a snapshot to report from.
struct OverviewClusterReport: Identifiable {
    let profile: ClusterProfile
    let collectedAt: String
    let isLive: Bool
    let counts: JobQueueCounts

    var id: ClusterID { profile.id }
}

// MARK: - Attention

/// Something on one cluster the user should act on or know about.
struct OverviewAttentionItem: Identifiable, Equatable {
    let id: String
    /// A short name ("Scratch 92% full").
    let text: String
    let help: String
    let tone: StatusTone
    let systemImage: String
    /// Where the details live; nil opens the cluster on its current tab.
    let tab: DashboardTab?
    /// The overview's row: one sentence.
    var sentence: String
    /// The one button beside it.
    var fix: OverviewFix

    init(id: String, text: String, help: String, tone: StatusTone, systemImage: String, tab: DashboardTab?, sentence: String? = nil, fix: OverviewFix? = nil) {
        self.id = id
        self.text = text
        self.help = help
        self.tone = tone
        self.systemImage = systemImage
        self.tab = tab
        self.sentence = sentence ?? text
        self.fix = fix ?? tab.map(OverviewFix.open) ?? .openCluster
    }
}

/// Where an attention row's button goes.
enum OverviewFix: Equatable {
    /// Sign in again (the sheet or straight away, as Connect decides).
    case connect
    /// The cluster's page on this tab.
    case open(DashboardTab)
    /// Settings > General with its Advanced rows: a setup problem.
    case checkSettings
    /// The cluster's page as it was (its banner says the rest).
    case openCluster

    func title(clusterName: String) -> String {
        switch self {
        case .connect: return "Connect"
        case .open(let tab): return "Open \(tab.title)"
        case .checkSettings: return "Check Settings…"
        case .openCluster: return "Open \(clusterName)"
        }
    }
}

/// One attention item with its cluster, for the overview's rows.
struct OverviewAttentionRow: Identifiable, Equatable {
    let profile: ClusterProfile
    let item: OverviewAttentionItem

    var id: String { "\(profile.id.rawValue):\(item.id)" }
}

extension StatusTone {
    /// Most severe first: critical, warning, then out of service.
    var severityRank: Int {
        switch self {
        case .critical: return 0
        case .warning: return 1
        case .unavailable: return 2
        case .normal: return 3
        }
    }
}

struct OverviewAttentionLine: Identifiable {
    let profile: ClusterProfile
    let items: [OverviewAttentionItem]

    var id: ClusterID { profile.id }
}

enum OverviewAttention {
    /// Queued jobs that cannot finish before the next maintenance window
    /// (scheduling details): "3 jobs cannot finish before maintenance on
    /// 14 Oct". Never for a query that did not answer: no reservations
    /// known, no row.
    static func maintenanceItem(jobs: [Job], reservations: [Reservation], nodes: [NodeSummary], now: Date) -> OverviewAttentionItem? {
        let conflicts = MaintenanceConflict.conflicts(
            jobs: jobs,
            windows: ReservationSchedule.windows(reservations, now: now),
            nodes: nodes,
            now: now
        )
        guard let first = conflicts.values.min(by: {
            ($0.window.start ?? .distantFuture, $0.jobID) < ($1.window.start ?? .distantFuture, $1.jobID)
        }) else {
            return nil
        }
        let count = jobs.filter { conflicts[$0.jobId] != nil }.reduce(0) { $0 + $1.taskMultiplicity }
        let text = MaintenanceConflict.attentionText(count: count, window: first.window)
        return OverviewAttentionItem(
            id: "maintenance",
            text: text,
            help: "Their time limits run into the maintenance window, so Slurm starts them only after it; a shorter --time could start before.",
            tone: .warning,
            systemImage: "wrench.and.screwdriver",
            tab: .jobs,
            sentence: text,
            fix: .open(.jobs)
        )
    }

    /// What needs attention on one cluster, most severe first. Deliberately
    /// short: nearly full storage, jobs that will not start on their own,
    /// GPU models with no usable node, and a failing refresh. A handful of
    /// down nodes is routine on a large cluster and stays on the card.
    static func items(
        snapshot: ClusterSnapshot,
        fleet: GPUFleet,
        counts: JobQueueCounts,
        errorMessage: String?,
        schedulerIssue: String? = nil,
        refreshFailure: RefreshFailure? = nil,
        isLive: Bool = true
    ) -> [OverviewAttentionItem] {
        var items: [OverviewAttentionItem] = []
        if let error = errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines), !error.isEmpty {
            items.append(errorItem(error, refreshFailure: refreshFailure, isLive: isLive))
        } else if let failure = refreshFailure, let item = refreshFailureItem(failure, isLive: isLive) {
            items.append(item)
        } else if let issue = schedulerIssue?.trimmingCharacters(in: .whitespacesAndNewlines), !issue.isEmpty {
            items.append(OverviewAttentionItem(
                id: "scheduler-issue",
                text: "Slurm not answering",
                help: "\(issue). The SSH session is fine, so signing in again would not help; anything that could not be refreshed shows the previous data.",
                tone: .warning,
                systemImage: "server.rack",
                tab: nil,
                sentence: "Slurm is not answering; the last figures stay on screen."
            ))
        }

        // The Storage tab's own pressure rule (`usageTone`): over quota, or
        // space or file count past 90 % — whichever is closer to its limit.
        for item in snapshot.sortedStorage where item.usageTone == .critical {
            if item.overQuota == true {
                items.append(OverviewAttentionItem(
                    id: "storage-over-\(item.label)",
                    text: "\(item.label) over quota",
                    help: "\(item.label) is over its quota: new writes there will fail until you free space.",
                    tone: .critical,
                    systemImage: "externaldrive.badge.xmark",
                    tab: .storage,
                    sentence: "\(item.label) is over its quota: new writes there fail until you free space."
                ))
            } else if let percent = item.pressurePercent {
                let rounded = Int(percent.rounded())
                let filesBound = item.fileCountDominates
                items.append(OverviewAttentionItem(
                    id: "storage-full-\(item.label)",
                    text: filesBound ? "\(item.label) \(rounded)% of file quota" : "\(item.label) \(rounded)% full",
                    help: filesBound
                        ? "\(item.label) has used \(rounded)% of its file-count quota. Jobs that create files there may fail once it is reached."
                        : "\(item.label) is \(rounded)% full (\(OverviewFormat.usageText(item))). Jobs writing there may fail once it is full.",
                    tone: .critical,
                    systemImage: "externaldrive.badge.exclamationmark",
                    tab: .storage,
                    sentence: filesBound
                        ? "\(item.label) has used \(rounded)% of its file quota; jobs creating files there may fail."
                        : "\(item.label) is \(rounded)% full; jobs writing there may fail once it is full."
                ))
            }
        }

        // The Jobs list's "Won't start" (`SlurmPendingReason.neverStarts`).
        let neverStartJobs = snapshot.jobs.filter { $0.pendingReason?.neverStarts == true }
        let neverStart = neverStartJobs.reduce(0) { $0 + $1.taskMultiplicity }
        if neverStart > 0 {
            let onlyDependencies = neverStartJobs.allSatisfy { $0.pendingReason?.code.lowercased() == "dependencyneversatisfied" }
            let one = neverStart == 1
            items.append(OverviewAttentionItem(
                id: "jobs-never",
                text: one ? "1 job can never start" : "\(neverStart) jobs can never start",
                help: onlyDependencies
                    ? "Their dependency can no longer be satisfied (the job it waits for failed or was cancelled). Cancel and resubmit them."
                    : "Slurm says they can never start as submitted: a dependency failed, or they ask for more than the partition, QOS or account allows one job. Cancel and resubmit them.",
                tone: .critical,
                systemImage: "link.badge.plus",
                tab: .jobs,
                sentence: onlyDependencies
                    ? (one
                        ? "1 job can never start: the job it depends on failed. Cancel and resubmit it."
                        : "\(neverStart) jobs can never start: the jobs they depend on failed. Cancel and resubmit them.")
                    : (one
                        ? "1 job can never start as submitted. Cancel and resubmit it."
                        : "\(neverStart) jobs can never start as submitted. Cancel and resubmit them.")
            ))
        }

        if counts.held > 0 {
            items.append(OverviewAttentionItem(
                id: "jobs-held",
                text: counts.held == 1 ? "1 job held" : "\(counts.held) jobs held",
                help: "Held by you or an administrator: \(counts.held == 1 ? "it" : "they") will not start until released.",
                tone: .warning,
                systemImage: "pause.circle",
                tab: .jobs,
                sentence: counts.held == 1
                    ? "1 job is held and will not start until released."
                    : "\(counts.held) jobs are held and will not start until released."
            ))
        }

        for pool in fleet.pools where pool.isWhollyUnavailable {
            let nodes = pool.nodeCount == 1 ? "its only node" : "all \(pool.nodeCount) of its nodes"
            let partitions = pool.partitions.isEmpty ? "" : " Nothing in \(pool.partitions.joined(separator: ", ")) can start."
            items.append(OverviewAttentionItem(
                id: "gpu-pool-\(pool.id)",
                text: "\(pool.label) GPUs unavailable",
                help: "The \(pool.label) pool has no usable node: \(nodes) accept\(pool.nodeCount == 1 ? "s" : "") no work (down, drained or in maintenance).\(partitions)",
                // Grey like the same pool on the header chip, in Partitions
                // and in the capacity signal: out of service, not a fault.
                tone: .unavailable,
                systemImage: "memorychip",
                tab: .capacity,
                sentence: "No \(pool.label) node accepts work, so no \(pool.label) job can start."
            ))
        }
        return items
    }

    /// An automatic refresh failure worth the overview's attention panel,
    /// by what can fix it. A connection failure only counts while the
    /// session still reads as live and it has failed twice in a row: a
    /// single blip heals on the next refresh, and a cluster that dropped to
    /// "cached" already says so on its card.
    static func refreshFailureItem(_ failure: RefreshFailure, isLive: Bool) -> OverviewAttentionItem? {
        switch failure.kind {
        case .configuration:
            return OverviewAttentionItem(
                id: "refresh-setup",
                text: "Setup problem",
                help: isLive
                    ? "\(failure.message). Check Project root in Settings > General; signing in again will not help."
                    : "\(failure.message). Check Project root in Settings > General; signing in will not fix it.",
                tone: .critical,
                systemImage: "wrench.and.screwdriver.fill",
                tab: nil,
                sentence: "A setup problem on this Mac stops every refresh: \(ClusterStatusContent.firstLine(failure.message))",
                fix: .checkSettings
            )
        case .clusterSide:
            return OverviewAttentionItem(
                id: "scheduler-issue",
                text: "Slurm not answering",
                help: "\(failure.message). The SSH session is fine, so signing in again would not help; anything that could not be refreshed shows the previous data.",
                tone: .warning,
                systemImage: "server.rack",
                tab: nil,
                sentence: "Slurm is not answering; the last figures stay on screen."
            )
        case .transport:
            guard isLive, failure.consecutiveCount >= 2 else {
                return nil
            }
            return OverviewAttentionItem(
                id: "refresh-failing",
                text: "Refreshes failing",
                help: "\(failure.message) — \(failure.consecutiveCount) failures in a row. The last snapshot stays on screen while the app retries.",
                tone: .warning,
                systemImage: "wifi.exclamationmark",
                tab: nil,
                sentence: "Refreshes are failing (\(failure.consecutiveCount) in a row); the last figures stay on screen while the app retries."
            )
        }
    }

    /// The item for a session's `errorMessage`, labelled by what failed. A
    /// manual refresh reports its failure there AND records it as the
    /// refresh failure (`describes` tells them apart), so it keeps that
    /// failure's own wording — a Slurm outage stays the warning "Slurm not
    /// answering" after ⌘R. Anything else there (a failed sign-in, job
    /// cancel or sign-out) did not come from a refresh, so it is named by
    /// its own first line, never "Refresh failed".
    static func errorItem(_ error: String, refreshFailure: RefreshFailure?, isLive: Bool) -> OverviewAttentionItem {
        if let refreshFailure, refreshFailure.describes(error) {
            // A single connection failure is no attention item on its own
            // account, but the user asked for this refresh: say it failed.
            return refreshFailureItem(refreshFailure, isLive: isLive) ?? refreshFailed(error, isLive: isLive)
        }
        let firstLine = ClusterStatusContent.firstLine(error)
        return OverviewAttentionItem(
            id: "error",
            text: shortened(firstLine),
            help: firstLine,
            tone: .critical,
            systemImage: "exclamationmark.triangle.fill",
            tab: nil,
            sentence: firstLine,
            // Off a live session a failed sign-in or refresh is fixed by
            // signing in; on one, the cluster's page says what failed.
            fix: isLive ? .openCluster : .connect
        )
    }

    static func refreshFailed(_ error: String, isLive: Bool = true) -> OverviewAttentionItem {
        OverviewAttentionItem(
            id: "refresh-failed",
            text: "Refresh failed",
            help: ClusterStatusContent.firstLine(error),
            tone: .critical,
            systemImage: "exclamationmark.triangle.fill",
            tab: nil,
            sentence: "The last refresh failed: \(ClusterStatusContent.firstLine(error))",
            fix: isLive ? .openCluster : .connect
        )
    }

    /// Chip-sized: at most `limit` characters, cut at a word boundary with
    /// an ellipsis; the full line is in the tooltip.
    static func shortened(_ text: String, limit: Int = 48) -> String {
        guard text.count > limit else {
            return text
        }
        let head = text.prefix(limit - 1)
        let cut = head.lastIndex(of: " ").map { head[..<$0] } ?? head
        return cut.trimmingCharacters(in: .whitespaces.union(.punctuationCharacters)) + "…"
    }
}

// MARK: - Per-cluster figures

/// Headline numbers for one cluster's snapshot. Each figure stays within
/// its cluster; nothing here is ever summed across clusters, and GPU
/// figures stay per model (`fleet.pools`).
struct OverviewClusterStats: Equatable {
    let counts: JobQueueCounts
    /// The session's per-snapshot GPU accounting: idle (startable), in use,
    /// stranded (idle on a node whose CPUs are full), unavailable and
    /// unknown, per model.
    let fleet: GPUFleet

    /// Cores on available non-GPU nodes only: GPU nodes' CPUs are meant to
    /// feed their GPUs, so counting them would overstate CPU capacity.
    let cpuIdle: Int
    let cpuTotal: Int
    let cpuNodesReporting: Int

    let nodeCount: Int
    /// Nodes that accept no new work (the NodeStateInfo allow-list: down,
    /// drained, maintenance reservation, not responding, unknown…).
    let unavailableNodes: Int
    /// The space closest to a limit (space or file count, the Storage
    /// tab's rule); nil without storage figures.
    let fullestStorage: StorageSummary?

    init(profile: ClusterProfile, snapshot: ClusterSnapshot, fleet: GPUFleet) {
        counts = JobQueueCounts(jobs: snapshot.jobs)
        self.fleet = fleet

        var cpuIdleSum = 0
        var cpuTotalSum = 0
        var cpuNodes = 0
        var unavailable = 0
        for node in snapshot.nodes {
            let available = node.stateInfo.isAvailable
            if !available {
                unavailable += 1
            }
            guard available, node.gpuCount == 0, let total = node.cpuTotal else {
                continue
            }
            cpuTotalSum += total
            cpuIdleSum += node.cpuIdle
                ?? max(total - (node.cpuAllocated ?? 0) - (node.cpuOther ?? 0), 0)
            cpuNodes += 1
        }
        cpuIdle = cpuIdleSum
        cpuTotal = cpuTotalSum
        cpuNodesReporting = cpuNodes
        nodeCount = snapshot.nodes.count
        unavailableNodes = unavailable
        fullestStorage = OverviewClusterStats.fullest(snapshot.sortedStorage)
    }

    /// Over quota first, then the highest pressure; the first space in the
    /// Storage tab's order on a tie. Spaces without figures never win over
    /// one with them.
    static func fullest(_ storage: [StorageSummary]) -> StorageSummary? {
        OverviewFormat.fullest(storage)
    }
}

// MARK: - Jobs

/// The overview's job list: the rows shown, and per cluster with rows left
/// out, its "Show all".
struct OverviewJobList: Equatable {
    struct ShowAll: Identifiable, Equatable {
        let profile: ClusterProfile
        /// Every job of the cluster (array tasks counted individually).
        let jobCount: Int

        var id: ClusterID { profile.id }

        var title: String {
            "Show all \(groupedNumber(jobCount)) on \(profile.displayName)"
        }
    }

    let rows: [JobListItem]
    let showAll: [ShowAll]
}

// MARK: - Cluster blocks

/// The age beside a cluster's state on its overview block: how long the
/// session has been up while it is live ("up 3 h 12 min"), how old the
/// figures are otherwise ("figures from 4 h ago"); nil when neither is
/// known.
enum OverviewClusterAge {
    static func text(isLive: Bool, sessionSince: Date?, collectedAt: String?, now: Date) -> String? {
        if isLive, let sessionSince {
            return "up \(SessionAge.text(now.timeIntervalSince(sessionSince)))"
        }
        guard let collectedAt, let date = SlurmTimestamp.parse(collectedAt) else {
            return nil
        }
        return "figures from \(SlurmTimestamp.ageText(from: date, now: now))"
    }
}

