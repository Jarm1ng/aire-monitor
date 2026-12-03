import Foundation
import HPCCore

// What the details the collector already fetches say, in words: a job's
// scheduling, a node's hardware and who set its reason, the cluster's
// totals, a storage space's grace period and filesystem. Pure functions of
// the snapshot, each unit-tested; the inspector, Capacity and Storage only
// lay them out. Every row without a value is left out.

// MARK: - Job: scheduling

enum JobSchedulingText {
    /// The inspector's Scheduling rows that have a value: priority, QOS,
    /// account, dependency, constraint, reservation, a queued job's planned
    /// nodes, restarts, and Slurm's own state flags and description.
    static func fields(for job: Job, isPending: Bool) -> [InspectorField] {
        var fields: [InspectorField?] = []
        fields.append(.present(
            "Priority",
            job.priority.map(groupedNumber),
            help: "Slurm's priority for the job: the queue starts higher numbers first. A held job has 0 until it is released.",
            monospaced: false
        ))
        fields.append(.present("QOS", job.qos, help: "The quality of service the job runs under"))
        fields.append(.present("Account", job.account, help: "The Slurm account the job is charged to"))
        fields.append(.present(
            "Dependency",
            job.dependency,
            help: "What the job waits on, as Slurm writes it: afterok:123 starts once job 123 succeeds; (unfulfilled) means not yet"
        ))
        fields.append(.present("Constraint", job.features, help: "Node features the job asked for (--constraint)"))
        fields.append(.present("Reservation", job.reservation, help: "The reservation the job runs in"))
        if isPending {
            fields.append(.present(
                "Planned nodes",
                job.scheduledNodes,
                help: "Where the scheduler plans to start the job; the plan changes as the queue moves"
            ))
        }
        if let restarts = job.restartCount, restarts > 0 {
            fields.append(.present(
                "Restarts",
                "\(restarts)",
                help: "How many times Slurm restarted the job (a requeue after a node failure, or scontrol requeue)",
                monospaced: false
            ))
        }
        fields.append(.present("Slurm state", stateDetail(job), monospaced: false))
        return fields.compactMap { $0 }
    }

    /// "REQUEUED · Requeued after a node failure": the state's flags and
    /// Slurm's description, when it gives either.
    static func stateDetail(_ job: Job) -> String? {
        let flags = (job.stateFlags ?? []).joined(separator: ", ")
        let parts = [flags, job.stateDescription ?? ""].filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// "180 GiB per node", "8 GiB per CPU".
    static func memory(_ job: Job) -> String? {
        if let perNode = job.memoryPerNodeMB {
            return "\(byteSizeText(Int64(perNode) * 1_048_576)) per node"
        }
        if let perCPU = job.memoryPerCPUMB {
            return "\(byteSizeText(Int64(perCPU) * 1_048_576)) per CPU"
        }
        return nil
    }
}

// MARK: - Node

enum NodeDetailText {
    /// "2 × 32 cores × 2 threads · 1.5 TiB · 8 × H200": sockets, cores and
    /// threads, memory, and the GPUs per model, each part when known.
    static func hardware(_ node: NodeSummary) -> String? {
        var parts: [String] = []
        if let sockets = node.sockets, let cores = node.coresPerSocket {
            var text = "\(sockets) × \(cores) cores"
            if let threads = node.threadsPerCore, threads > 1 {
                text += " × \(threads) threads"
            }
            parts.append(text)
        }
        if let memory = node.realMemoryMB ?? node.memoryMB, memory > 0 {
            parts.append(formatMemoryGB(Double(memory) / 1024))
        }
        let gpus = (node.gpuTotalByModel ?? [:])
            .filter { $0.value > 0 }
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .map { "\($0.value) × \(gpuModelDisplayName($0.key))" }
        parts.append(contentsOf: gpus)
        // Each part stays on one line: the row wraps between parts only.
        return parts.isEmpty ? nil : parts.map { $0.replacingOccurrences(of: " ", with: "\u{00A0}") }.joined(separator: " · ")
    }

    /// "Drained by root · 11 Oct 2026 at 22:14": who set the node's reason,
    /// and when, from the "[user@time]" scontrol appends to it.
    static func reasonAuthor(_ node: NodeSummary) -> String? {
        guard let user = node.reasonUser?.trimmingCharacters(in: .whitespaces), !user.isEmpty else {
            return nil
        }
        var text = "\(verb(node.stateInfo.base)) by \(user)"
        if let time = node.reasonTime.flatMap(SlurmTimestamp.parse) {
            text += " · " + time.formatted(date: .abbreviated, time: .shortened)
        }
        return text
    }

    private static func verb(_ base: NodeStateInfo.Base) -> String {
        switch base {
        case .drained: return "Drained"
        case .draining: return "Draining"
        case .down: return "Marked down"
        case .failing, .failed: return "Marked failing"
        case .maintenance, .reserved: return "Reserved"
        default: return "Reason set"
        }
    }

    /// "1 Oct 2026 at 09:12 · 11 d ago": a scontrol time and its age.
    static func moment(_ text: String?, now: Date) -> String? {
        guard let date = text.flatMap(SlurmTimestamp.parse) else {
            return nil
        }
        return date.formatted(date: .abbreviated, time: .shortened) + " · " + SlurmTimestamp.ageText(from: date, now: now)
    }

    /// The node's active features, only when they differ from the ones it
    /// offers (`features`, sinfo %f): otherwise they repeat that row.
    static func activeFeatures(_ node: NodeSummary) -> String? {
        guard let active = node.activeFeatures?.trimmingCharacters(in: .whitespaces), !active.isEmpty else {
            return nil
        }
        return active == node.features ? nil : active
    }

    /// "3.3 TiB", the node's local temporary disk.
    static func temporaryDisk(_ node: NodeSummary) -> String? {
        guard let disk = node.tmpDiskMB, disk > 0 else {
            return nil
        }
        return formatMemoryGB(Double(disk) / 1024)
    }
}

// MARK: - Cluster totals

/// The cluster as a whole, from the node figures already in the snapshot:
/// the shares of its CPUs, memory and GPUs allocated, and the power its
/// nodes draw where they report it. Each part only over the nodes that
/// report it.
struct ClusterTotals: Equatable {
    let cpuShare: Double?
    let memoryShare: Double?
    let gpuShare: Double?
    let watts: Int?

    init(nodes: [NodeSummary]) {
        let cpus = nodes.filter { $0.cpuTotal != nil && $0.cpuAllocated != nil }
        let cpuTotal = cpus.reduce(0) { $0 + ($1.cpuTotal ?? 0) }
        cpuShare = cpuTotal > 0 ? Double(cpus.reduce(0) { $0 + ($1.cpuAllocated ?? 0) }) / Double(cpuTotal) : nil

        // Only where Slurm allocates memory at all (`NodeMetricCoverage`):
        // Calder reports AllocMem=0 even on busy nodes, which is not 0 %.
        let memory = NodeMetricCoverage(nodes: nodes).memoryTracked
            ? nodes.filter { $0.memoryMB != nil && $0.memoryAllocatedMB != nil }
            : []
        let memoryTotal = memory.reduce(0) { $0 + ($1.memoryMB ?? 0) }
        memoryShare = memoryTotal > 0 ? Double(memory.reduce(0) { $0 + ($1.memoryAllocatedMB ?? 0) }) / Double(memoryTotal) : nil

        // As the GPU pools count them ("32 of 59 GPUs allocated" under it):
        // known allocated GPUs of every GPU.
        let fleet = GPUFleet(nodes: nodes)
        gpuShare = fleet.total > 0 ? Double(fleet.allocated) / Double(fleet.total) : nil

        let reporting = nodes.compactMap(\.currentWatts).filter { $0 > 0 }
        watts = reporting.isEmpty ? nil : reporting.reduce(0, +)
    }

    /// "Allocated: CPUs 62 % · memory 48 % · GPUs 75 % · drawing 12.3 kW".
    var text: String? {
        var parts: [String] = []
        if let cpuShare {
            parts.append("CPUs \(Self.percent(cpuShare))")
        }
        if let memoryShare {
            parts.append("memory \(Self.percent(memoryShare))")
        }
        if let gpuShare {
            parts.append("GPUs \(Self.percent(gpuShare))")
        }
        var text = parts.isEmpty ? "" : "Allocated: " + parts.joined(separator: " · ")
        if let watts {
            text += (text.isEmpty ? "" : " · ") + "drawing \(Self.power(watts))"
        }
        return text.isEmpty ? nil : text
    }

    static func percent(_ share: Double) -> String {
        "\(Int((min(max(share, 0), 1) * 100).rounded())) %"
    }

    /// "640 W", "12.3 kW".
    static func power(_ watts: Int) -> String {
        watts < 1000 ? "\(groupedNumber(watts)) W" : String(format: "%.1f kW", Double(watts) / 1000)
    }
}

// MARK: - Storage

enum StorageDetailText {
    /// "Over its soft quota: 6 days of grace left", or that the grace ran
    /// out. nil while no grace period runs.
    static func grace(_ item: StorageSummary) -> String? {
        guard let grace = item.grace?.trimmingCharacters(in: .whitespaces), !grace.isEmpty else {
            return nil
        }
        if grace == "expired" {
            return "Over its soft quota and out of grace: writes are refused until it is back under"
        }
        return "Over its soft quota: \(graceDuration(grace)) of grace left"
    }

    /// quota's "6days" and lfs's "6d23h59m59s" in the app's words ("6 days",
    /// "6 d 23 h"); anything else (quota's "23:59") as printed.
    static func graceDuration(_ raw: String) -> String {
        let text = raw.trimmingCharacters(in: .whitespaces)
        if let match = text.wholeMatch(of: #/(\d+)\s*days?/#) {
            let days = Int(match.output.1) ?? 0
            return days == 1 ? "1 day" : "\(days) days"
        }
        if let match = text.wholeMatch(of: #/(?:(\d+)d)?(?:(\d+)h)?(?:(\d+)m)?(?:(\d+)s)?/#), !text.isEmpty {
            let days = Int(match.output.1 ?? "") ?? 0
            let hours = Int(match.output.2 ?? "") ?? 0
            let minutes = Int(match.output.3 ?? "") ?? 0
            let seconds = Int(match.output.4 ?? "") ?? 0
            return slurmDurationText(seconds: ((days * 24 + hours) * 60 + minutes) * 60 + seconds)
        }
        return text
    }

    /// "Filesystem 71 % full": the filesystem's own fullness beside a
    /// quota's figures. nil for a df row, whose figures are the
    /// filesystem's already.
    static func filesystem(_ item: StorageSummary) -> String? {
        guard item.source != "df", item.source != "unavailable", let percent = item.filesystemUsedPercent else {
            return nil
        }
        var text = "Filesystem \(Int(percent.rounded())) % full"
        if let available = item.filesystemAvailableGB, available >= 0 {
            // The storage formatter, like every figure on the card: it
            // goes on to PiB past 1,024 TiB.
            text += " · \(formatGB(available)) free"
        }
        return text
    }

    /// "Soft quota 900 GiB": shown when it differs from the hard limit
    /// the meter counts against (past it, the grace period starts).
    static func softQuota(_ item: StorageSummary) -> String? {
        guard let soft = item.quotaGB, soft > 0, let limit = item.limitGB, abs(limit - soft) > 0.5 else {
            return nil
        }
        return "Soft quota \(formatMemoryGB(soft)) · hard limit \(formatMemoryGB(limit))"
    }
}
