import Foundation
import HPCCore
import Testing
@testable import AIREMonitorApp

// Go to… (⌘K): what it finds, in which order, and where Return goes.

@Suite("Go to: finding")
struct GoToSearchTests {
    private func items() -> [GoToItem] {
        GoToIndex.items(clusters: [
            GoToIndex.Cluster(
                profile: .aire,
                jobs: [
                    Job(jobId: "61001", partition: "gpu", name: "train-llm-70b", user: "user1", state: "RUNNING"),
                    Job(jobId: "61002", partition: "cpu", name: "Résumé-parse", user: "user1", state: "PENDING", reasonOrNodeList: "(Priority)")
                ],
                nodes: [NodeSummary(node: "gpu001", partitions: ["gpu"], state: "mix")],
                partitions: [PartitionSummary(partition: "gpu*", availability: "up", nodeCount: 1, state: "mix", gres: "gpu:4", cpusPerNode: 64)],
                storage: []
            ),
            GoToIndex.Cluster(
                profile: .calder,
                jobs: [Job(jobId: "52110", partition: "gpu_hopper", name: "eval-sweep", user: "user1", state: "RUNNING")],
                nodes: [
                    NodeSummary(node: "calder-h200-01", partitions: ["gpu_hopper"], state: "alloc"),
                    NodeSummary(node: "calder-h200-02", partitions: ["gpu_hopper"], state: "idle")
                ],
                partitions: [],
                storage: []
            )
        ])
    }

    @Test("Every page, job, node and partition of every cluster; a default partition's mark dropped")
    func index() {
        let all = items()
        #expect(all.first?.destination == .overview)
        #expect(all.filter { $0.kind == .page }.count == 1 + 2 * DashboardTab.allCases.count)
        #expect(all.contains { $0.destination == .job(.calder, "52110") })
        #expect(all.contains { $0.destination == .node(.calder, "calder-h200-02") })
        #expect(all.contains { $0.destination == .partition(.aire, "gpu") })
        #expect(all.first { $0.destination == .job(.aire, "61001") }?.title == "train-llm-70b")
        #expect(Set(all.map(\.destination)).count == all.count)
    }

    @Test("A node reads as on the map and in its inspector: the map's word, never Slurm's")
    func nodeWord() {
        let nodes = Dictionary(uniqueKeysWithValues: items().filter { $0.kind == .node }.map { ($0.title, $0.detail) })
        #expect(nodes["gpu001"] == "AIRE · gpu · Partly used")
        #expect(nodes["calder-h200-01"] == "Calder · gpu_hopper · Full")
        #expect(nodes["calder-h200-02"] == "Calder · gpu_hopper · Idle")
        let drained = NodeSummary(node: "calder-h200-05", partitions: ["gpu_hopper"], state: "drain")
        #expect(GoToIndex.nodeWord(drained, on: .calder) == "Unavailable")
        // A GPU node is judged by its GPUs, as on the map: CPUs all taken
        // with a GPU idle is full.
        let stranded = NodeSummary(
            node: "calder-h200-03", partitions: ["gpu_hopper"], state: "mix",
            cpuAllocated: 128, cpuIdle: 0, cpuTotal: 128, gres: "gpu:nvidia_h200:8", gpuTotal: 8, gpuAllocated: 7
        )
        #expect(GoToIndex.nodeWord(stranded, on: .calder) == "Full")
    }

    @Test("A job by its id, first")
    func jobByID() {
        let groups = GoToSearch.results("52110", in: items())
        #expect(groups.first?.kind == .job)
        #expect(groups.first?.items.first?.destination == .job(.calder, "52110"))
    }

    @Test("\"calder capacity\": every word must match, so the page")
    func page() {
        let groups = GoToSearch.results("calder capacity", in: items())
        #expect(groups.map(\.kind) == [.page])
        #expect(groups.first?.items.map(\.destination) == [.page(.calder, .capacity)])
    }

    @Test("Prefixes, words inside a name, case and accents")
    func matching() {
        #expect(GoToSearch.results("train", in: items()).first?.items.first?.destination == .job(.aire, "61001"))
        #expect(GoToSearch.results("LLM", in: items()).first?.items.first?.destination == .job(.aire, "61001"))
        #expect(GoToSearch.results("resume", in: items()).first?.items.first?.destination == .job(.aire, "61002"))
        let nodes = GoToSearch.results("h200", in: items())
        #expect(nodes.first?.kind == .node)
        #expect(nodes.first?.items.count == 2)
        #expect(GoToSearch.results("nothing-like-this", in: items()).isEmpty)
        #expect(GoToSearch.results("   ", in: items()).isEmpty)
    }

    @Test("Scores: the whole key, its start, a word's start, anywhere")
    func scores() {
        #expect(GoToSearch.score("gpu", in: "gpu") == 100)
        #expect(GoToSearch.score("gpu", in: "gpu001") == 60)
        #expect(GoToSearch.score("llm", in: "train-llm-70b") == 40)
        #expect(GoToSearch.score("lm", in: "train-llm-70b") == 20)
        #expect(GoToSearch.score("x", in: "gpu") == 0)
    }

    @Test("Groups follow their best result; each holds at most its share")
    func grouping() {
        let many = (1...20).map { index in
            GoToItem(kind: .node, destination: .node(.aire, "node\(index)"), title: "node\(index)", detail: "", cluster: .aire, keys: ["node\(index)", "aire"])
        } + [GoToItem(kind: .partition, destination: .partition(.aire, "node"), title: "node", detail: "", cluster: .aire, keys: ["node", "aire"])]
        let groups = GoToSearch.results("node", in: many)
        #expect(groups.map(\.kind) == [.partition, .node])
        #expect(groups.last?.items.count == GoToSearch.perGroup)
    }

    @Test("↑ and ↓ move through the results and stop at the ends")
    func navigation() {
        let order: [GoToDestination] = [.overview, .page(.aire, .jobs), .job(.aire, "1")]
        #expect(GoToNavigation.moved(nil, by: 1, in: order) == .overview)
        #expect(GoToNavigation.moved(nil, by: -1, in: order) == .job(.aire, "1"))
        #expect(GoToNavigation.moved(.overview, by: 1, in: order) == .page(.aire, .jobs))
        #expect(GoToNavigation.moved(.job(.aire, "1"), by: 1, in: order) == .job(.aire, "1"))
        #expect(GoToNavigation.moved(.overview, by: -1, in: order) == .overview)
        #expect(GoToNavigation.moved(.overview, by: 1, in: []) == nil)
    }
}

@MainActor
@Suite("Go to: going there")
struct GoToDestinationTests {
    private func model() -> AppModel {
        PreviewModels.fixtureModel { session, snapshot in
            session.installPreviewState(snapshot: snapshot, isLoggedIn: true, statusMessage: "Last refresh 11:49:50")
        }
    }

    @Test("A job: its cluster's Jobs page, selected, in the inspector")
    func job() throws {
        let model = model()
        let session = try #require(model.session(for: .calder))
        let job = try #require(session.snapshot?.jobs.first)
        model.go(to: .job(.calder, job.jobId))
        #expect(model.selection == .cluster(.calder))
        #expect(session.dashboard.selectedTab == .jobs)
        #expect(session.dashboard.selectedJobID == job.jobId)
        #expect(model.inspector.isPresented)
    }

    @Test("A node: Capacity, the node in the inspector; a partition: the map shows it")
    func nodeAndPartition() throws {
        let model = model()
        let session = try #require(model.session(for: .aire))
        let node = try #require(session.snapshot?.nodes.first)
        model.go(to: .node(.aire, node.node))
        #expect(model.selection == .cluster(.aire))
        #expect(session.dashboard.selectedTab == .capacity)
        #expect(session.dashboard.selectedNodeName == node.node)
        #expect(model.inspector.isPresented)

        model.inspector.isPresented = false
        model.go(to: .partition(.aire, "gpu"))
        #expect(session.dashboard.nodeMapFilter.partition == "gpu")
        #expect(session.dashboard.selectedTab == .capacity)
    }

    @Test("A storage space and a page open their tab; the overview its page")
    func pages() throws {
        let model = model()
        let session = try #require(model.session(for: .aire))
        model.go(to: .storage(.aire, "Scratch"))
        #expect(model.selection == .cluster(.aire))
        #expect(session.dashboard.selectedTab == .storage)
        model.go(to: .page(.aire, .terminal))
        #expect(session.dashboard.selectedTab == .terminal)
        model.go(to: .overview)
        #expect(model.selection == .overview)
    }

    @Test("The index reads only what the sessions hold: a switched-off cluster's cache is not searched")
    func onlyLiveData() throws {
        let model = model()
        let calder = try #require(model.session(for: .calder))
        let job = try #require(calder.snapshot?.jobs.first)
        #expect(GoToIndex.items(model: model).contains { $0.destination == .job(.calder, job.jobId) })
        calder.isEnabled = false
        #expect(!GoToIndex.items(model: model).contains { $0.destination == .job(.calder, job.jobId) })
    }
}
