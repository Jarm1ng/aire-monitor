import Foundation
import HPCCore
import Testing
@testable import AIREMonitorApp

// What VoiceOver hears: one sentence per row, a value for every meter, a
// summary for every chart, and a node map read per class.

@MainActor
@Suite("Spoken wording")
struct SpokenWordingTests {
    private func gpuNode(_ name: String, state: String = "mix", cpuIdle: Int = 16, allocated: Int?) -> NodeSummary {
        NodeSummary(
            node: name, partitions: ["gpu"], state: state,
            cpuAllocated: 128 - cpuIdle, cpuIdle: cpuIdle, cpuTotal: 128, memoryMB: 772_096,
            gres: "gpu:nvidia_h200:8", gpuTotal: 8, gpuAllocated: allocated, gpuIdle: allocated.map { 8 - $0 }
        )
    }

    @Test("A pool's meter: allocated of the total, then what is not idle, then idle")
    func poolMeter() throws {
        let busy = gpuNode("g1", allocated: 8)
        let drained = gpuNode("g2", state: "drain", allocated: 0)
        let pool = try #require(GPUFleet(nodes: [busy, drained]).pools.first)
        #expect(pool.meterSpokenValue == "8 of 16 allocated, 8 unavailable, 0 idle")
        let unknown = try #require(GPUFleet(nodes: [gpuNode("g3", allocated: nil)]).pools.first)
        #expect(unknown.meterSpokenValue == "0 of 8 allocated, 8 unknown, idle unknown")
    }

    @Test("A chart says its window, then latest, lowest and highest")
    func chartSummary() {
        let end = Date(timeIntervalSince1970: 1_790_000_000)
        let start = end.addingTimeInterval(-3600)
        let samples = [40.0, 92, 87].enumerated().map { index, value in
            TrendSample(date: start.addingTimeInterval(Double(index + 1) * 600), value: value, segment: 0)
        }
        let series = TrendSeries(samples: samples, latest: 87, start: start, end: end)
        #expect(series.spokenSummary(isPercentage: true) == "the last hour: latest 87%, lowest 40%, highest 92%")
        let flat = TrendSeries(samples: Array(samples.prefix(1)), latest: 40, start: start, end: end)
        #expect(flat.spokenSummary(isPercentage: false) == "the last hour: 40 throughout")
        let empty = TrendSeries(samples: [], latest: nil, start: end.addingTimeInterval(-6 * 3600), end: end)
        #expect(empty.spokenSummary(isPercentage: true) == "no points in the last 6 hours")
    }

    @Test("A start row is one sentence after its name")
    func startRow() throws {
        let pool = try #require(GPUFleet(nodes: [gpuNode("g1", allocated: 8), gpuNode("g2", allocated: 4)]).pools.first)
        let row = PartitionStartRow(
            name: "gpu", role: .gpu, isDefault: true, isDefaultTrap: false, health: .up,
            maxWalltime: "2 days", gpuPools: [pool], idleCores: 368, usableNodes: 2, totalNodes: 2
        )
        #expect(row.spokenSentence == "default partition, up, jobs run up to 2 days, 4 of 16 H200 GPUs idle, 368 idle cores, 2 of 2 nodes usable")
    }

    @Test("A node cell reads its name once, then the map's word")
    func nodeCell() {
        let cell = NodeCell(node: gpuNode("calder-h200-01", allocated: 8), profile: .calder, busyNodes: ["calder-h200-01"])
        #expect(!cell.spokenValue.contains("calder-h200-01"))
        #expect(cell.spokenValue.hasPrefix("\(cell.state.title): 8 of 8 H200 in use, 16 of 128 CPUs idle"))
        #expect(cell.spokenValue.hasSuffix("; one of your jobs runs here"))
    }

    @Test("The legend is read once, as counts")
    func legend() {
        let counts: [NodeCellState: Int] = [.idle: 2, .partlyUsed: 13, .full: 85, .unavailable: 11]
        let shown: [NodeCellState] = [.idle, .partlyUsed, .full, .unavailable]
        let value = NodeMapLegend.spokenValue(counts: counts, shown: shown, mine: 1)
        #expect(value == "\(NodeCellState.idle.title) 2, \(NodeCellState.partlyUsed.title) 13, \(NodeCellState.full.title) 85, \(NodeCellState.unavailable.title) 11, your jobs on 1 node")
    }
}

@Suite("Node map keyboard")
struct NodeMapNavigationTests {
    // A: a1 a2 a3      three to a row
    //    a4 a5
    // B: b1 b2 b3
    private let groups = [["a1", "a2", "a3", "a4", "a5"], ["b1", "b2", "b3"]]

    private func move(_ from: String?, _ direction: NodeMapNavigation.Direction) -> String? {
        NodeMapNavigation.move(from: from, direction, groups: groups, columns: 3)
    }

    @Test("Left and right read in order, across classes, and stop at the ends")
    func sideways() {
        #expect(move("a3", .right) == "a4")
        #expect(move("a5", .right) == "b1")
        #expect(move("b3", .right) == "b3")
        #expect(move("b1", .left) == "a5")
        #expect(move("a1", .left) == "a1")
    }

    @Test("Up and down keep the column, across classes too")
    func vertical() {
        #expect(move("a1", .down) == "a4")
        #expect(move("a3", .down) == "a5", "a shorter last row: its last cell")
        #expect(move("a4", .down) == "b1")
        #expect(move("a5", .down) == "b2")
        #expect(move("b2", .down) == "b2")
        #expect(move("b3", .up) == "a5")
        #expect(move("b1", .up) == "a4")
        #expect(move("a4", .up) == "a1")
        #expect(move("a1", .up) == "a1")
    }

    @Test("No cursor, or one no longer shown, starts at the first cell")
    func start() {
        #expect(move(nil, .down) == "a1")
        #expect(move("gone", .right) == "a1")
        #expect(NodeMapNavigation.move(from: nil, .down, groups: [], columns: 3) == nil)
        #expect(NodeMapNavigation.columns(width: 100, cellSize: 20, spacing: 4) == 4)
        #expect(NodeMapNavigation.columns(width: 0, cellSize: 20, spacing: 4) == 1)
    }
}

@Suite("Differentiate Without Colour")
struct OccupancyMarkTests {
    @Test("Idle, partly used and full cells carry a shape as well as a colour")
    func marks() {
        #expect(OccupancyMark.kind(for: .idle) == .empty)
        #expect(OccupancyMark.kind(for: .partlyUsed) == .half)
        #expect(OccupancyMark.kind(for: .full) == .full)
        // Unavailable has its slash, unknown its dashed outline.
        #expect(OccupancyMark.kind(for: .unavailable) == nil)
        #expect(OccupancyMark.kind(for: .unknown) == nil)
    }
}

@MainActor
@Suite("What a cell and a chart need")
struct CellAndChartKeyTests {
    @Test("A node's load does not change its cell; its CPUs do")
    func cellKey() {
        let node = NodeSummary(node: "n1", partitions: ["cpu"], state: "mix", cpuAllocated: 10, cpuIdle: 54, cpuTotal: 64, cpuLoad: 3.2)
        let loaded = NodeSummary(node: "n1", partitions: ["cpu"], state: "mix", cpuAllocated: 10, cpuIdle: 54, cpuTotal: 64, cpuLoad: 9.7)
        let busier = NodeSummary(node: "n1", partitions: ["cpu"], state: "mix", cpuAllocated: 20, cpuIdle: 44, cpuTotal: 64, cpuLoad: 3.2)
        let cell = NodeCell(node: node, profile: .calder, busyNodes: [])
        #expect(cell.drawsSame(as: NodeCell(node: loaded, profile: .calder, busyNodes: [])))
        #expect(!cell.drawsSame(as: NodeCell(node: busier, profile: .calder, busyNodes: [])))
        #expect(!cell.drawsSame(as: NodeCell(node: node, profile: .calder, busyNodes: ["n1"])))
    }

    private func item(_ job: Job) throws -> JobListItem {
        try #require(JobListItem.items(for: [job], profile: .calder).first)
    }

    @Test("A running row's key moves with its walltime text, not every second")
    func runningRowKey() throws {
        let running = { (elapsed: String) in
            Job(jobId: "1", state: "RUNNING", elapsed: elapsed, timeLimit: "1-00:00:00", reasonOrNodeList: "gpu001", nodeList: "gpu001")
        }
        let row = try item(running("2:05:10"))
        #expect(row.shown == (try item(running("2:05:40"))).shown)
        #expect(row.shown != (try item(running("2:06:10"))).shown)
        #expect(!row.showsWait)
    }

    @Test("A queued row's key holds what its tooltip says: its limit and Slurm's estimated start")
    func queuedRowKey() throws {
        let queued = { (limit: String, start: String?) in
            Job(
                jobId: "2", state: "PENDING", timeLimit: limit, reasonOrNodeList: "(Priority)",
                submitTime: "2026-12-03T10:00:00", startTime: start
            )
        }
        let row = try item(queued("2-00:00:00", "2026-12-03T15:00:00"))
        #expect(row.showsWait)
        #expect(row.shown == (try item(queued("2-00:00:00", "2026-12-03T15:00:00"))).shown)
        #expect(row.shown != (try item(queued("2-00:00:00", "2026-12-03T16:30:00"))).shown)
        #expect(row.shown != (try item(queued("1-00:00:00", "2026-12-03T15:00:00"))).shown)
        // Without a submission time there is no wait to tick.
        #expect(!(try item(Job(jobId: "3", state: "PENDING", reasonOrNodeList: "(Priority)"))).showsWait)
    }

    @Test("An array remainder's key holds its queued range as drawn")
    func arrayRemainderKey() throws {
        let remainder = { (tasks: String) in
            Job(jobId: "77", state: "PENDING", reasonOrNodeList: "(Priority)", arrayJobID: 77, arrayPendingTasks: tasks, pendingTaskCount: 6)
        }
        let row = try item(remainder("5-10"))
        #expect(row.shown.job == "77_[5-10]")
        #expect(row.shown != (try item(remainder("5-9,11"))).shown)
    }

    @Test("hasPoints answers as the series would")
    func hasPoints() {
        let end = Date(timeIntervalSince1970: 1_790_000_000)
        let stamp = { (date: Date) in ISO8601DateFormatter().string(from: date) }
        let points = (0..<6).map { index in
            TrendPoint(
                collectedAt: stamp(end.addingTimeInterval(Double(index - 5) * 10)), totalJobs: 1, runningJobs: 1, pendingJobs: 0,
                gpuTotal: 8, gpuAllocated: 4, gpuIdle: 4, unavailableGpuNodes: 0,
                homeUsedPercent: nil, scratchUsedPercent: nil, homeAvailableGB: nil, scratchAvailableGB: nil,
                flashUsedPercent: nil, flashAvailableGB: nil, gpuUnknown: index < 3 ? 2 : 0
            )
        }
        let slice = TrendTimeline(history: points).slice(.hour, now: end)
        #expect(slice.hasPoints(gpuIdleCount) == !slice.series(gpuIdleCount).isEmpty)
        #expect(slice.hasPoints(gpuIdleCount))
        #expect(!slice.hasPoints { $0.homeUsedPercent })
        #expect(slice.series { $0.homeUsedPercent }.isEmpty)
    }
}
