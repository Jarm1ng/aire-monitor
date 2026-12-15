import Foundation
import HPCCore
import Testing
@testable import AIREMonitorApp

// The Capacity page's rules: "What can start now" per partition, what each
// node offers on the map, the map's filters, the node list's sort, and the
// unavailable nodes with their reasons.

private let aire = ClusterProfile.aire
private let calder = ClusterProfile.calder

private func h200(_ name: String, state: String = "mix", allocated: Int?, cpuIdle: Int = 64, reason: String = "none") -> NodeSummary {
    NodeSummary(
        node: name, partitions: ["gpu_hopper"], state: state,
        cpuAllocated: 128 - cpuIdle, cpuIdle: cpuIdle, cpuTotal: 128, memoryMB: 1_547_000,
        gres: "gpu:nvidia_h200:8(S:0-1)", reason: reason, gpuTotal: 8, gpuAllocated: allocated,
        gpuIdle: allocated.map { 8 - $0 }
    )
}

private func cpu(_ name: String, partition: String = "cpu_turin", state: String = "mix", idle: Int?, total: Int? = 192, reason: String = "none") -> NodeSummary {
    NodeSummary(
        node: name, partitions: [partition], state: state,
        cpuAllocated: idle.flatMap { idle in total.map { $0 - idle } }, cpuIdle: idle, cpuTotal: total,
        memoryMB: 768_000, reason: reason
    )
}

@Suite("Capacity: what can start now")
struct PartitionStartRowTests {
    @Test("One row per partition in the profile's order, with idle GPUs per model, idle cores and usable nodes")
    func rows() throws {
        let nodes = [
            h200("calder-h200-01", allocated: 8, cpuIdle: 64),          // full
            h200("calder-h200-02", allocated: 4, cpuIdle: 32),          // 4 idle
            h200("calder-h200-03", state: "drain", allocated: 0, reason: "GPU fault"),
            cpu("calder-cpu-01", idle: 100),
            cpu("calder-cpu-02", idle: 0)
        ]
        let partitions = [
            PartitionSummary(partition: "cpu_turin", nodeCount: 2, state: "mix", timeLimit: "2-00:00:00", isDefault: true),
            PartitionSummary(partition: "gpu_hopper", nodeCount: 2, state: "mix", gres: "gpu:nvidia_h200:8", timeLimit: "2-00:00:00"),
            PartitionSummary(partition: "gpu_hopper", nodeCount: 1, state: "drain", gres: "gpu:nvidia_h200:8", timeLimit: "2-00:00:00")
        ]
        let rows = PartitionStartRow.rows(profile: calder, partitions: partitions, nodes: nodes)
        #expect(rows.map(\.name) == ["gpu_hopper", "cpu_turin"])
        let gpu = try #require(rows.first)
        #expect(gpu.usableNodes == 2 && gpu.totalNodes == 3)
        #expect(gpu.nodesText == "2 of 3")
        #expect(gpu.gpuPools.map(\.label) == ["H200"])
        #expect(gpu.gpuPools.first?.idle == 4)
        #expect(gpu.gpuPools.first?.total == 24)
        #expect(gpu.idleCores == 96)
        #expect(gpu.maxWalltime == "2 days")
        #expect(gpu.health == .degraded(usable: 2, total: 3))
        let cpuRow = rows[1]
        #expect(cpuRow.isDefault && !cpuRow.isDefaultTrap)
        #expect(cpuRow.gpuPools.isEmpty)
        #expect(cpuRow.idleCores == 100)
    }

    @Test("Calder's rows keep their order and descriptions under today's names and under those of 2026-11-11")
    func calderOrderUnderBothNameSets() {
        // sinfo lists partitions alphabetically; the profile's order is H200,
        // standard CPU, then the AIRE-generation nodes. Before the hints knew
        // both name sets, today's names fell back to "GPU before CPU, then
        // by name" and to descriptions built from the data.
        func partitions(_ names: [String]) -> [PartitionSummary] {
            [
                PartitionSummary(partition: names[3], nodeCount: 8, state: "drain", timeLimit: "2-00:00:00"),
                PartitionSummary(partition: names[2], nodeCount: 1, state: "drain*", gres: "gpu:nvidia_l40:3", timeLimit: "2-00:00:00"),
                PartitionSummary(partition: names[1], nodeCount: 95, state: "mix", timeLimit: "2-00:00:00", isDefault: true),
                PartitionSummary(partition: names[0], nodeCount: 7, state: "mix", gres: "gpu:nvidia_h200:8", timeLimit: "2-00:00:00")
            ]
        }
        let today = ["calder-gpu-hopper", "calder-cpu-turin", "aire-gpu-lovelace", "aire-cpu-genoa"]
        let november = ["gpu_hopper", "cpu_turin", "gpu_lovelace", "cpu_genoa"]
        let summaries = [
            "H200 GPU partition", "standard CPU partition",
            "AIRE-generation L40 nodes on the Calder scheduler", "AIRE-generation CPU nodes on the Calder scheduler"
        ]
        for names in [today, november] {
            let rows = PartitionStartRow.rows(profile: calder, partitions: partitions(names), nodes: [])
            #expect(rows.map(\.name) == names)
            #expect(rows.map(\.role) == [.gpu, .cpu, .gpu, .cpu])
            let summaryByName = names.map { name in
                PartitionGroup(name: name, rows: partitions(names).filter { $0.partition == name }, profile: calder).summary
            }
            #expect(summaryByName == summaries)
        }
        // A partition the profile knows under neither name still gets a
        // description from its data, after the known ones.
        let unknown = PartitionSummary(partition: "h200-test", nodeCount: 1, state: "idle", gres: "gpu:nvidia_h200:8")
        let rows = PartitionStartRow.rows(profile: calder, partitions: partitions(today) + [unknown], nodes: [])
        #expect(rows.map(\.name) == today + ["h200-test"])
        #expect(PartitionGroup(name: "h200-test", rows: [unknown], profile: calder).hint == nil)
    }

    @Test("A default partition with no usable node is a trap; without node details sinfo's counts stand")
    func defaultTrapAndFallback() {
        let partitions = [
            PartitionSummary(partition: "cpu_genoa", nodeCount: 4, state: "drain", timeLimit: "infinite", isDefault: true)
        ]
        let rows = PartitionStartRow.rows(profile: calder, partitions: partitions, nodes: [])
        #expect(rows.first?.isDefaultTrap == true)
        #expect(rows.first?.usableNodes == 0)
        #expect(rows.first?.totalNodes == 4)
        #expect(rows.first?.idleCores == nil)
        #expect(rows.first?.maxWalltime == "no limit")
        // A partition Slurm reports down has no usable node, whatever its nodes say.
        let down = PartitionStartRow.rows(
            profile: calder,
            partitions: [PartitionSummary(partition: "cpu_turin", availability: "down", nodeCount: 1, state: "idle")],
            nodes: [cpu("calder-cpu-01", state: "idle", idle: 192)]
        )
        #expect(down.first?.usableNodes == 0)
        #expect(down.first?.totalNodes == 1)
    }
}

@Suite("Capacity: start columns")
struct CapacityStartColumnTests {
    @Test("Narrow, the walltime goes first, then the idle cores; the partition column takes the rest")
    func columns() {
        let all = CapacityStartColumn.allCases
        let full = CapacityStartColumn.requiredWidth(all)
        #expect(CapacityStartColumn.visible(forWidth: full) == all)
        #expect(CapacityStartColumn.visible(forWidth: full - 1) == [.partition, .state, .gpus, .cores, .nodes])
        let noWalltime = CapacityStartColumn.requiredWidth([.partition, .state, .gpus, .cores, .nodes])
        #expect(CapacityStartColumn.visible(forWidth: noWalltime - 1) == [.partition, .state, .gpus, .nodes])
        #expect(CapacityStartColumn.visible(forWidth: 10) == [.partition, .state, .gpus, .nodes])
        // The page at the minimum window keeps the idle cores.
        #expect(CapacityStartColumn.visible(forWidth: 620).contains(.cores))
        #expect(CapacityStartColumn.partitionWidth(all, totalWidth: full + 100) == CapacityStartColumn.partition.width + 100)
        #expect(CapacityStartColumn.partitionWidth(all, totalWidth: 10) == CapacityStartColumn.partition.width)
    }
}

@Suite("Capacity: node cells")
struct NodeCellTests {
    @Test("GPU nodes are judged by their GPUs: a node with every CPU taken is full")
    func gpuNodes() {
        #expect(NodeCellState(node: h200("a", allocated: 0), role: .gpu) == .idle)
        #expect(NodeCellState(node: h200("b", allocated: 3), role: .gpu) == .partlyUsed)
        #expect(NodeCellState(node: h200("c", allocated: 8), role: .gpu) == .full)
        #expect(NodeCellState(node: h200("d", allocated: 2, cpuIdle: 0), role: .gpu) == .full)
        #expect(NodeCellState(node: h200("e", state: "drain*", allocated: 0), role: .gpu) == .unavailable)
        #expect(NodeCellState(node: h200("f", allocated: nil), role: .gpu) == .unknown)
    }

    @Test("Other nodes by their CPUs, or Slurm's word for the node without figures")
    func cpuNodes() {
        #expect(NodeCellState(node: cpu("a", state: "idle", idle: 192), role: .cpu) == .idle)
        #expect(NodeCellState(node: cpu("b", idle: 40), role: .cpu) == .partlyUsed)
        #expect(NodeCellState(node: cpu("c", state: "alloc", idle: 0), role: .cpu) == .full)
        #expect(NodeCellState(node: cpu("d", state: "down*", idle: 192), role: .cpu) == .unavailable)
        #expect(NodeCellState(node: cpu("e", state: "mix", idle: nil, total: nil), role: .cpu) == .partlyUsed)
        #expect(NodeCellState(node: cpu("f", state: "alloc", idle: nil, total: nil), role: .cpu) == .full)
    }

    @Test("A cell knows its class and whether my job runs there; groups follow the class order, names in natural order")
    func cellsAndGroups() {
        let job = Job(jobId: "1", state: "RUNNING", reasonOrNodeList: "calder-h200-02", nodeList: "calder-h200-02")
        let busy = busyNodeSet(for: [job])
        let nodes = [cpu("node10", idle: 1), cpu("node9", idle: 1), h200("calder-h200-02", allocated: 4)]
        let cells = nodes.map { NodeCell(node: $0, profile: calder, busyNodes: busy) }
        #expect(cells.first { $0.id == "calder-h200-02" }?.hasMyJob == true)
        #expect(cells.first { $0.id == "node9" }?.hasMyJob == false)
        let groups = NodeCell.groups(cells)
        #expect(groups.map(\.role) == [.gpu, .cpu])
        #expect(groups[1].cells.map(\.id) == ["node9", "node10"])
        let summary = cells.first { $0.id == "calder-h200-02" }?.summary ?? ""
        #expect(summary.hasPrefix("calder-h200-02 · 4 of 8 H200 in use · 64 of 128 CPUs idle"))
        #expect(summary.hasSuffix("your job runs here"))
    }
}

@Suite("Capacity: node map filter and node list")
struct NodeMapFilterTests {
    private let cells = [
        h200("calder-h200-01", allocated: 8),
        h200("calder-h200-02", allocated: nil),
        cpu("calder-cpu-01", idle: 100),
        cpu("calder-cpu-02", partition: "cpu_genoa", idle: 5)
    ].map { NodeCell(node: $0, profile: calder, busyNodes: []) }

    @Test("Class, partition and every word of the name must match")
    func filter() {
        #expect(cells.filter(NodeMapFilter().matches).count == 4)
        #expect(!NodeMapFilter().isActive)
        #expect(cells.filter(NodeMapFilter(role: .gpu).matches).map(\.id) == ["calder-h200-01", "calder-h200-02"])
        #expect(cells.filter(NodeMapFilter(partition: "cpu_genoa").matches).map(\.id) == ["calder-cpu-02"])
        #expect(cells.filter(NodeMapFilter(name: "CPU 01").matches).map(\.id) == ["calder-cpu-01"])
        #expect(NodeMapFilter(name: " ").isActive == false)
        #expect(NodeMapFilter(partition: "gpu_hopper").isActive)
    }

    @Test("The list sorts by a column, a second click reverses, missing figures stay last")
    func sort() {
        let byName = NodeListSort.default.sorted(cells).map(\.id)
        #expect(byName == ["calder-cpu-01", "calder-cpu-02", "calder-h200-01", "calder-h200-02"])
        let reversed = NodeListSort.default.toggled(.name).sorted(cells).map(\.id)
        #expect(reversed == byName.reversed())
        // GPUs in use: CPU nodes have none and the unknown node has no
        // figure, so they go last either way.
        let byGPU = NodeListSort(column: .gpus, ascending: false).sorted(cells).map(\.id)
        #expect(byGPU == ["calder-h200-01", "calder-cpu-01", "calder-cpu-02", "calder-h200-02"])
        let byCPU = NodeListSort(column: .cpus, ascending: true).sorted(cells).map(\.id)
        #expect(byCPU.prefix(2) == ["calder-cpu-02", "calder-h200-01"])
        #expect(NodeListSort.default.toggled(.memory) == NodeListSort(column: .memory, ascending: true))
    }
}

@Suite("Capacity: unavailable nodes")
struct UnavailableNodeTests {
    @Test("Only nodes that accept no work, with Slurm's reason, still-busy ones first")
    func list() {
        let nodes = [
            cpu("node3", state: "down*", idle: 192, reason: "Not responding"),
            cpu("node1", state: "idle", idle: 192),
            cpu("node2", state: "drng", idle: 0, reason: "kernel update"),
            cpu("node4", state: "drain", idle: 192, reason: "none")
        ]
        let list = UnavailableNode.list(nodes)
        #expect(list.map(\.name) == ["node2", "node4", "node3"])
        #expect(list.first?.reason == "kernel update")
        #expect(list.first { $0.name == "node4" }?.reason == nil)
        #expect(list.first { $0.name == "node3" }?.state.contains("Down") == true)
    }
}
