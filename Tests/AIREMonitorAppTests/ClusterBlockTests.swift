import Foundation
import HPCCore
import HPCDesign
import Testing
@testable import AIREMonitorApp

// The desktop widget's cluster block: what it says, from a snapshot alone,
// in the overview block's own words.

@Suite("Cluster block")
struct ClusterBlockTests {
    private func node(_ name: String, gpus: Int, allocated: Int?, state: String = "mix") -> NodeSummary {
        NodeSummary(
            node: name, partitions: ["gpu"], state: state,
            cpuAllocated: 8, cpuIdle: 56, cpuTotal: 64, memoryMB: 512_000,
            gres: gpus > 0 ? "gpu:nvidia_l40s:\(gpus)" : "(null)", reason: "none",
            gpuTotal: gpus, gpuAllocated: allocated, gpuIdle: allocated.map { gpus - $0 }
        )
    }

    private var snapshot: ClusterSnapshot {
        ClusterSnapshot(
            collectedAt: "2026-12-02T12:00:00Z",
            jobs: [
                Job(jobId: "1", state: "RUNNING", reasonOrNodeList: "gpu001", nodeList: "gpu001"),
                Job(jobId: "2", state: "PENDING", reasonOrNodeList: "(Priority)"),
                Job(jobId: "3", state: "PENDING", reasonOrNodeList: "(JobHeldUser)")
            ],
            nodes: [node("gpu001", gpus: 4, allocated: 3), node("gpu002", gpus: 4, allocated: 4)],
            storage: [
                StorageSummary(label: "Home", usedPercent: 40),
                StorageSummary(label: "Scratch", usedPercent: 85)
            ]
        )
    }

    @Test("State, my jobs, idle GPUs per model and the fullest space, in the overview's words")
    func fromSnapshot() {
        let block = ClusterBlockModel.make(name: "AIRE", monogram: "A", stateText: "Live", stateTone: .normal, isStale: false, snapshot: snapshot)
        let counts = JobQueueCounts(jobs: snapshot.jobs)
        #expect(block.jobsText == OverviewFormat.jobsText(counts))
        #expect(block.jobsText == "1 running · 1 pending · 1 held")
        #expect(block.pools.map(\.label) == GPUFleet(nodes: snapshot.nodes).pools.map(\.label))
        #expect(block.pools.first?.idle == 1)
        #expect(block.space?.label == "Scratch")
        #expect(block.space?.figure == "85%")
        #expect(block.space?.tone == .warning)
        #expect(!block.reportsNoGPUs)
        #expect(block.spokenSummary.hasPrefix("AIRE, Live, 1 running · 1 pending · 1 held"))
        // Header, then my jobs, one pool and the space: the height the
        // widget sizes its window by.
        let metrics = ClusterBlockView.Metrics.self
        #expect(ClusterBlockView.height(for: block) == metrics.header + 8 + metrics.textRow + metrics.poolRow + metrics.textRow + 6 * 2)
    }

    @Test("No snapshot: the state alone; nodes without GPUs: \"none reported\"")
    func emptyCases() {
        let none = ClusterBlockModel.make(name: "Calder", monogram: "C", stateText: "Not running", stateTone: .unavailable, isStale: false, snapshot: nil)
        #expect(none.jobsText == nil && none.pools.isEmpty && none.space == nil)
        #expect(ClusterBlockView.height(for: none) == ClusterBlockView.Metrics.header)
        let cpuOnly = ClusterSnapshot(collectedAt: "2026-12-02T12:00:00Z", nodes: [node("cpu001", gpus: 0, allocated: nil)])
        let block = ClusterBlockModel.make(name: "Calder", monogram: "C", stateText: "Live", stateTone: .normal, isStale: true, snapshot: cpuOnly)
        #expect(block.reportsNoGPUs)
        #expect(block.isStale)
        #expect(block.jobsText == "0 running · 0 pending")
    }
}

@Suite("Test defaults suites")
struct TestDefaultsSuiteTests {
    @Test("Only a harness's own hpc-monitor-tests-<UUID> plist is ever removed")
    func onlyOwnFiles() {
        let name = TestDefaultsSuite.makeName()
        #expect(TestDefaultsSuite.isTestSuite(name))
        #expect(TestDefaultsSuite.file(for: name)?.lastPathComponent == "\(name).plist")
        #expect(TestDefaultsSuite.file(for: name)?.deletingLastPathComponent().path.hasSuffix("/Library/Preferences") == true)
        for other in ["local.aire.monitor", "AIREMonitorApp", "local.aire.desktop-widget", "hpc-monitor-tests-", "hpc-monitor-tests-../x", "hpc-monitor-soak-\(UUID().uuidString)", name + ".plist", " " + name] {
            #expect(TestDefaultsSuite.file(for: other) == nil, "\(other)")
        }
    }
}
