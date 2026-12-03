import Foundation
import HPCCore
import Testing
@testable import AIREMonitorApp

// The details the collector already fetches, in words: a job's scheduling,
// a node's hardware and reason author, the cluster's totals, a partition's
// default time, a space's grace and filesystem, and the queue's two lines.

@Suite("Details: jobs")
struct JobDetailTests {
    private func job(state: String = "RUNNING", reason: String = "gpu001", configure: (inout JobBuilder) -> Void = { _ in }) -> Job {
        var builder = JobBuilder()
        configure(&builder)
        return Job(
            jobId: "40188", partition: "gpu", name: "train", user: "user1", state: state,
            elapsed: "1:00:00", timeLimit: "1-00:00:00", nodes: "1", reasonOrNodeList: reason,
            numCpus: 12, numTasks: 1,
            account: builder.account, qos: builder.qos, priority: builder.priority, dependency: builder.dependency,
            features: builder.features, reservation: builder.reservation, restartCount: builder.restarts,
            scheduledNodes: builder.scheduledNodes, memoryPerNodeMB: builder.memoryPerNode,
            memoryPerCPUMB: builder.memoryPerCPU, cpusPerTask: builder.cpusPerTask,
            stateFlags: builder.flags, stateDescription: builder.description
        )
    }

    struct JobBuilder {
        var account: String? = "arc-users"
        var qos: String? = "normal"
        var priority: Int? = 8200
        var dependency: String?
        var features: String?
        var reservation: String?
        var restarts: Int? = 0
        var scheduledNodes: String?
        var memoryPerNode: Int? = 184_320
        var memoryPerCPU: Int?
        var cpusPerTask: Int? = 12
        var flags: [String]?
        var description: String?
    }

    @Test("Scheduling rows: only what Slurm said, in a fixed order")
    func scheduling() {
        let running = job { $0.reservation = "gpu-course"; $0.features = "h200&nvlink" }
        let fields = JobSchedulingText.fields(for: running, isPending: false)
        #expect(fields.map(\.label) == ["Priority", "QOS", "Account", "Constraint", "Reservation"])
        #expect(fields.first?.value == "8,200")

        // Restarts only once there is one; planned nodes only while queued.
        let queued = job(state: "PENDING", reason: "(Priority)") { $0.scheduledNodes = "gpu004"; $0.restarts = 2; $0.dependency = "afterok:9917(unfulfilled)" }
        let queuedFields = JobSchedulingText.fields(for: queued, isPending: true)
        #expect(queuedFields.map(\.label) == ["Priority", "QOS", "Account", "Dependency", "Planned nodes", "Restarts"])
        #expect(!JobSchedulingText.fields(for: queued, isPending: false).contains { $0.label == "Planned nodes" })

        // A held job's priority 0 is a figure.
        #expect(JobSchedulingText.fields(for: job { $0.priority = 0 }, isPending: true).first?.value == "0")
        // Nothing known: no section.
        let bare = job { $0.account = nil; $0.qos = nil; $0.priority = nil; $0.restarts = nil }
        #expect(JobSchedulingText.fields(for: bare, isPending: false).isEmpty)
    }

    @Test("Slurm's own state flags and description, when it gives them")
    func stateDetail() {
        #expect(JobSchedulingText.stateDetail(job()) == nil)
        #expect(JobSchedulingText.stateDetail(job { $0.flags = ["REQUEUED"]; $0.description = "Requeued after a node failure" })
            == "REQUEUED · Requeued after a node failure")
    }

    @Test("Memory per node or per CPU, in binary units, and CPUs per task join Resources")
    func resources() {
        #expect(JobSchedulingText.memory(job()) == "180 GiB per node")
        #expect(JobSchedulingText.memory(job { $0.memoryPerNode = nil; $0.memoryPerCPU = 8192 }) == "8.0 GiB per CPU")
        #expect(JobSchedulingText.memory(job { $0.memoryPerNode = nil }) == nil)
        let fields = JobInspectorContent.resourceFields(for: job(), row: JobRow(job: job(), profile: .calder), runningSiblings: [])
        #expect(fields.first { $0.label == "Memory" }?.value == "180 GiB per node")
        #expect(fields.first { $0.label == "CPUs per task" }?.value == "12")
    }
}

@Suite("Details: nodes and the cluster")
struct NodeDetailTests {
    private func node(
        _ name: String = "gpu001", state: String = "mix", cpus: (allocated: Int, total: Int)? = (64, 128),
        memory: (allocated: Int, total: Int)? = (983_040, 1_546_664), gpus: (allocated: Int?, total: Int)? = (5, 8),
        watts: Int? = nil
    ) -> NodeSummary {
        NodeSummary(
            node: name, partitions: ["gpu"], state: state,
            cpuAllocated: cpus?.allocated, cpuIdle: cpus.map { $0.total - $0.allocated }, cpuOther: cpus == nil ? nil : 0,
            cpuTotal: cpus?.total, memoryMB: memory?.total,
            gres: gpus == nil ? "(null)" : "gpu:nvidia_h200:\(gpus!.total)",
            gpuTotal: gpus?.total, gpuAllocated: gpus?.allocated, gpuIdle: gpus.flatMap { gpu in gpu.allocated.map { gpu.total - $0 } },
            memoryAllocatedMB: memory?.allocated, currentWatts: watts
        )
    }

    @Test("Hardware: sockets × cores × threads, memory, GPUs per model")
    func hardware() {
        let detailed = NodeSummary(
            node: "gpu001", memoryMB: 1_546_664, sockets: 2, coresPerSocket: 32, threadsPerCore: 2,
            realMemoryMB: 1_546_664, gpuTotalByModel: ["nvidia_h200": 8]
        )
        #expect(NodeDetailText.hardware(detailed)?.replacingOccurrences(of: "\u{00A0}", with: " ") == "2 × 32 cores × 2 threads · 1.5 TiB · 8 × H200")
        // One thread per core says nothing; memory falls back to sinfo's.
        let plain = NodeSummary(node: "cpu001", memoryMB: 772_480, sockets: 2, coresPerSocket: 64, threadsPerCore: 1)
        #expect(NodeDetailText.hardware(plain)?.replacingOccurrences(of: "\u{00A0}", with: " ") == "2 × 64 cores · 754 GiB")
        #expect(NodeDetailText.hardware(NodeSummary(node: "x")) == nil)
    }

    @Test("Who set the reason and when; up since and last busy with their ages")
    func reasonAndMoments() throws {
        let drained = NodeSummary(node: "gpu005", state: "drain", reason: "NHC failed", reasonUser: "root", reasonTime: "2026-10-11T22:14:03")
        let author = try #require(NodeDetailText.reasonAuthor(drained))
        #expect(author.hasPrefix("Drained by root · "))
        #expect(NodeDetailText.reasonAuthor(NodeSummary(node: "gpu006", state: "down", reasonUser: "slurm")) == "Marked down by slurm")
        #expect(NodeDetailText.reasonAuthor(NodeSummary(node: "gpu007", state: "drain")) == nil)

        let now = try #require(SlurmTimestamp.parse("2026-10-12T09:12:00"))
        let moment = try #require(NodeDetailText.moment("2026-10-01T09:12:00", now: now))
        #expect(moment.hasSuffix(" · 11 d ago"))
        #expect(NodeDetailText.moment(nil, now: now) == nil)
    }

    @Test("Active features only when they differ; local disk in binary units")
    func featuresAndDisk() {
        #expect(NodeDetailText.activeFeatures(NodeSummary(node: "a", features: "h200,nvlink", activeFeatures: "h200,nvlink")) == nil)
        #expect(NodeDetailText.activeFeatures(NodeSummary(node: "a", features: "knl,flat,cache", activeFeatures: "knl,flat")) == "knl,flat")
        #expect(NodeDetailText.temporaryDisk(NodeSummary(node: "a", tmpDiskMB: 3_500_000)) == "3.3 TiB")
        #expect(NodeDetailText.temporaryDisk(NodeSummary(node: "a", tmpDiskMB: 0)) == nil)
    }

    @Test("Cluster totals: CPU and memory over the nodes that report them, GPUs as the pools count them, power where reported")
    func totals() {
        let totals = ClusterTotals(nodes: [
            node("gpu001", watts: 2310),
            node("gpu002", cpus: (0, 128), memory: (0, 1_546_664), gpus: (0, 8), watts: 690),
            // GPU allocation unknown: counted in the total, as the pools do.
            node("gpu003", gpus: (nil, 8)),
            node("cpu001", memory: nil, gpus: nil)
        ])
        #expect(totals.text == "Allocated: CPUs 38 % · memory 42 % · GPUs 21 % · drawing 3.0 kW")
        #expect(ClusterTotals(nodes: [node(watts: 640)]).text?.hasSuffix("drawing 640 W") == true)
        // A cluster that reports AllocMem=0 and no power everywhere (Calder):
        // no memory share and no power, never "0 %".
        let untracked = ClusterTotals(nodes: [node("a", memory: (0, 1_546_664)), node("b", memory: (0, 1_546_664))])
        #expect(untracked.memoryShare == nil)
        #expect(untracked.text == "Allocated: CPUs 50 % · GPUs 63 %")
        #expect(ClusterTotals(nodes: []).text == nil)
    }

    @Test("A partition's default time, unless it is the maximum")
    func defaultWalltime() {
        #expect(PartitionStartRow.defaultWalltime("1:00:00", maximum: "2-00:00:00") == "1 h")
        #expect(PartitionStartRow.defaultWalltime("2-00:00:00", maximum: "2-00:00:00") == nil)
        #expect(PartitionStartRow.defaultWalltime("n/a", maximum: "2-00:00:00") == nil)
        #expect(PartitionStartRow.defaultWalltime(nil, maximum: nil) == nil)
        let rows = PartitionStartRow.rows(
            profile: .calder,
            partitions: [PartitionSummary(partition: "gpu_hopper", nodeCount: 1, state: "mix", timeLimit: "2-00:00:00", defaultTime: "4:00:00")],
            nodes: []
        )
        #expect(rows.first?.defaultWalltime == "4 h")
        #expect(rows.first?.spokenSentence.contains("4 h without --time") == true)
    }
}

@Suite("Details: storage and the queue chart")
struct StorageAndQueueDetailTests {
    private func space(source: String = "quota", quota: Double? = 900, limit: Double? = 1000, grace: String? = nil, filesystem: Double? = 71) -> StorageSummary {
        StorageSummary(
            label: "Scratch", path: "/scratch/user1", filesystem: "fs", source: source,
            usedGB: 950, quotaGB: quota, limitGB: limit, availableGB: 50, usedPercent: 95,
            grace: grace, filesystemSizeGB: 5000, filesystemAvailableGB: 1450, filesystemUsedPercent: filesystem
        )
    }

    @Test("The grace left over the soft quota, in the app's words, or that it ran out")
    func grace() {
        #expect(StorageDetailText.grace(space()) == nil)
        #expect(StorageDetailText.grace(space(grace: "6days")) == "Over its soft quota: 6 days of grace left")
        #expect(StorageDetailText.grace(space(grace: "1day")) == "Over its soft quota: 1 day of grace left")
        #expect(StorageDetailText.grace(space(grace: "23:59")) == "Over its soft quota: 23:59 of grace left")
        #expect(StorageDetailText.grace(space(grace: "expired"))?.hasPrefix("Over its soft quota and out of grace") == true)
        #expect(StorageDetailText.graceDuration("6d23h59m59s").hasPrefix("6 days"))
    }

    @Test("The filesystem's own fullness beside a quota, never for a df row")
    func filesystem() {
        #expect(StorageDetailText.filesystem(space()) == "Filesystem 71 % full · \(groupedNumber(1450)) GiB free")
        let huge = StorageSummary(label: "Scratch", source: "lfs quota", filesystemAvailableGB: 4_372_650, filesystemUsedPercent: 21)
        #expect(StorageDetailText.filesystem(huge) == "Filesystem 21 % full · 4.2 PiB free")
        #expect(StorageDetailText.filesystem(space(source: "df")) == nil)
        #expect(StorageDetailText.filesystem(space(filesystem: nil)) == nil)
    }

    @Test("A soft quota that differs from the hard limit")
    func softQuota() {
        #expect(StorageDetailText.softQuota(space()) == "Soft quota 900 GiB · hard limit 1,000 GiB")
        #expect(StorageDetailText.softQuota(space(quota: 1000)) == nil)
        #expect(StorageDetailText.softQuota(space(quota: nil)) == nil)
    }

    private func point(_ seconds: Int, running: Int, pending: Int, homeFree: Double?) -> TrendPoint {
        TrendPoint(
            collectedAt: ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: 1_790_000_000 + Double(seconds))),
            totalJobs: running + pending, runningJobs: running, pendingJobs: pending,
            gpuTotal: 0, gpuAllocated: 0, gpuIdle: 0, unavailableGpuNodes: 0,
            homeUsedPercent: 40, scratchUsedPercent: nil, homeAvailableGB: homeFree, scratchAvailableGB: nil,
            flashUsedPercent: nil, flashAvailableGB: nil
        )
    }

    @Test("Storage charts the share used or the space free from the same points")
    func storageMeasure() throws {
        let points = (0..<6).map { point($0 * 10, running: 1, pending: 2, homeFree: 120 - Double($0)) }
        let slice = TrendTimeline(history: points).slice(.hour, now: Date(timeIntervalSince1970: 1_790_000_060))
        let used = try #require(StorageCard.series(.home, in: slice, measure: .used))
        let free = try #require(StorageCard.series(.home, in: slice, measure: .free))
        #expect(used.samples.last?.value == 40)
        #expect(free.samples.last?.value == 115)
        #expect(StorageCard.series(.other, in: slice, measure: .free) == nil)
    }

    @Test("The queue: running and queued, each line in runs that never join across a gap")
    func queueLines() {
        // A gap of an hour between the third and fourth point.
        let points = [0, 10, 20, 3620, 3630].map { point($0, running: $0 < 100 ? 2 : 3, pending: 5, homeFree: nil) }
        let slice = TrendTimeline(history: points).slice(.sixHours, now: Date(timeIntervalSince1970: 1_790_003_640))
        let running = slice.series { Double($0.runningJobs) }
        let lines = QueueTrendChart.lines(running: running, queued: slice.series { Double($0.pendingJobs) })
        #expect(lines.map(\.id) == ["Running", "Queued"])
        #expect(lines[0].runs.map(\.count) == [3, 2])
        #expect(lines[0].runs.last?.last?.value == 3)
        #expect(lines[1].runs.flatMap { $0 }.allSatisfy { $0.value == 5 })
    }

    @Test("New points keep the held count apart; pending still includes it")
    func heldJobs() {
        let snapshot = ClusterSnapshot(collectedAt: "2026-12-03T12:00:00Z", jobs: [
            Job(jobId: "1", state: "PENDING", reasonOrNodeList: "(JobHeldUser)"),
            Job(jobId: "2", state: "PENDING", reasonOrNodeList: "(Priority)"),
            Job(jobId: "3", state: "RUNNING", reasonOrNodeList: "gpu001")
        ])
        let point = TrendPoint(snapshot: snapshot)
        #expect(point.heldJobs == 1)
        #expect(point.pendingJobs == 2)
        #expect(point.runningJobs == 1)
    }
}
