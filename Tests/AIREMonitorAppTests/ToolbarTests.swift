import AppKit
import Foundation
import HPCCore
import SwiftUI
import Testing
@testable import AIREMonitorApp

// The window toolbar's rules: the status control's words and age, the
// popover's rows, the refresh's parts, the shared session actions, the GPU
// chips and the history they chart.

@Suite("Toolbar: status")
struct ToolbarStatusTests {
    private let since = Date(timeIntervalSince1970: 1_791_892_200)

    @Test("Ages in the app's units, without \"ago\"")
    func ages() {
        #expect(DataAge.figure(-3) == "0 s")
        #expect(DataAge.figure(12) == "12 s")
        #expect(DataAge.figure(59.9) == "59 s")
        #expect(DataAge.figure(60) == "1 min")
        #expect(DataAge.figure(3599) == "59 min")
        #expect(DataAge.figure(3600) == "1 h")
        #expect(DataAge.figure(3 * 86_400 + 5) == "3 d")
        #expect(DataAge.spoken(1) == "1 second")
        #expect(DataAge.spoken(125) == "2 minutes")
        #expect(DataAge.spoken(7200) == "2 hours")
    }

    @Test("The age ticks each second for a minute, then each minute, then each hour")
    func schedule() {
        let schedule = DataAgeSchedule(since: since)
        var entries = schedule.entries(from: since.addingTimeInterval(0.5), mode: .normal).makeIterator()
        let first = (0..<3).compactMap { _ in entries.next() }.map { $0.timeIntervalSince(since) }
        #expect(first == [0.5, 1, 2])

        var late = schedule.entries(from: since.addingTimeInterval(58.5), mode: .normal).makeIterator()
        let around = (0..<4).compactMap { _ in late.next() }.map { $0.timeIntervalSince(since) }
        #expect(around == [58.5, 59, 60, 120])

        var old = schedule.entries(from: since.addingTimeInterval(3598), mode: .normal).makeIterator()
        let hours = (0..<3).compactMap { _ in old.next() }.map { $0.timeIntervalSince(since) }
        #expect(hours == [3598, 3600, 7200])

        // In the background, minutes at most.
        var background = schedule.entries(from: since.addingTimeInterval(5), mode: .lowFrequency).makeIterator()
        let slow = (0..<3).compactMap { _ in background.next() }.map { $0.timeIntervalSince(since) }
        #expect(slow == [5, 60, 120])
    }

    @Test("\"Live · 12 s\"; a state without figures says only its word")
    func statusText() {
        let live = ToolbarStatus(clusterName: "Calder", title: "Live", tint: .green, showsProgress: false, since: since)
        #expect(live.text(now: since.addingTimeInterval(12)) == "Live · 12 s")
        #expect(live.spoken(now: since.addingTimeInterval(12)) == "Live, figures from 12 seconds ago")
        let cached = ToolbarStatus(clusterName: "Calder", title: "Cached", tint: .orange, showsProgress: false, since: since)
        #expect(cached.text(now: since.addingTimeInterval(3 * 3600 + 40)) == "Cached · 3 h")
        let signingIn = ToolbarStatus(clusterName: "Calder", title: "Signing in", tint: .orange, showsProgress: true, since: nil)
        #expect(signingIn.text(now: since) == "Signing in")
        #expect(signingIn.spoken(now: since) == "Signing in")
    }

    @Test("The refresh in parts: remote sections grouped, the network around them, small parts as Other")
    func timingSegments() {
        let timings = [
            "probe": 40, "round_trip": 2100, "prelude": 30, "remote": 20,
            "partitions": 150, "nodes": 300, "jobs_json": 600, "node_details": 500,
            "storage": 350, "a_future_section": 10
        ]
        let segments = RefreshTiming.segments(timings: timings, durationMs: 2300)
        #expect(segments.map(\.id) == ["partitions", "nodes", "jobs", "node_details", "storage", "network", "other"])
        #expect(segments.map(\.milliseconds) == [150, 300, 600, 500, 350, 140, 260])
        #expect(segments.reduce(0) { $0 + $1.milliseconds } == 2300)
        #expect(abs(segments.reduce(0) { $0 + $1.fraction } - 1) < 0.000_1)
        #expect(segments.first { $0.id == "jobs" }?.title == "Jobs")

        // Nothing measured: no bar.
        #expect(RefreshTiming.segments(timings: [:], durationMs: nil).isEmpty)
        // A duration only: one part.
        #expect(RefreshTiming.segments(timings: [:], durationMs: 900).map(\.id) == ["other"])
        // The jobs fallback's second round trip runs sections of its own:
        // they count in their groups, its transport in Network.
        let fallback = RefreshTiming.segments(timings: ["round_trip": 1000, "jobs_fallback_round_trip": 800, "jobs": 900], durationMs: 1800)
        #expect(fallback.map(\.id) == ["jobs", "network"])
        #expect(fallback.map(\.milliseconds) == [900, 900])
    }

    @Test("Milliseconds under a second, then seconds to one decimal under ten, whole above")
    func seconds() {
        #expect(RefreshTiming.secondsText(40) == "40 ms")
        #expect(RefreshTiming.secondsText(400) == "400 ms")
        #expect(RefreshTiming.secondsText(2300) == "2.3 s")
        #expect(RefreshTiming.secondsText(12_400) == "12 s")
    }

    private func input(
        failure: RefreshFailure? = nil,
        currentInterval: TimeInterval = 10,
        isPaused: Bool = false,
        samplesUsage: Bool = true,
        isSharing: Bool = true,
        isShared: Bool = true,
        isStorageOpen: Bool = false,
        sessionAge: TimeInterval? = 3 * 3600 + 14 * 60
    ) -> ClusterStatusDetails.Input {
        let now = since.addingTimeInterval(5 * 3600)
        return ClusterStatusDetails.Input(
            clusterName: "Calder",
            sessionSince: sessionAge.map { now.addingTimeInterval(-$0) },
            now: now,
            route: "rash jump",
            isSharing: isSharing,
            isShared: isShared,
            collectedAt: since,
            durationMs: 2300,
            currentInterval: currentInterval,
            baseInterval: 10,
            storageInterval: 300,
            usageInterval: 60,
            samplesUsage: samplesUsage,
            isStorageOpen: isStorageOpen,
            isPaused: isPaused,
            isEnabled: true,
            failure: failure
        )
    }

    @Test("The popover's Session rows are this cluster's only; then the Refresh rows")
    func popoverRows() {
        let details = ClusterStatusDetails(input())
        // Automatic sign-in and quiet hours stay in the session bar.
        #expect(details.session.map(\.label) == ["Up", "Route", "Shared"])
        #expect(details.session.map(\.value) == ["3 h 14 min", "rash jump", "With Terminal and Claude sessions"])
        #expect(details.session[0].isWarning == false)
        #expect(details.refresh.map(\.label) == ["Last", "Cadence"])
        #expect(details.refresh[0].value.hasSuffix(" · took 2.3 s"))
        #expect(details.refresh[1].value == "Figures every 10 s · storage every 5 min, and with each refresh while Storage is open · usage every minute while a job runs")

        #expect(ClusterStatusDetails(input(isSharing: false)).session[2].value == "Off")
        #expect(ClusterStatusDetails(input(isShared: false)).session[2].value == "Once signed in")
    }

    @Test("Up: the master's age, orange from when renewing is suggested, left out when unknown")
    func upRow() {
        // Unknown start, or not live (the Input's own init passes nil then):
        // no row, since the popover's first line already says live or not.
        #expect(ClusterStatusDetails(input(sessionAge: nil)).session.map(\.label) == ["Route", "Shared"])
        let aging = ClusterStatusDetails(input(sessionAge: 19 * 3600 + 57 * 60)).session[0]
        #expect(aging.label == "Up")
        #expect(aging.value == "19 h 57 min")
        #expect(aging.isWarning)
        #expect(ClusterStatusDetails(input(sessionAge: SessionAge.renewSuggestedAfter - 60)).session[0].isWarning == false)
    }

    @Test("Cadence: the backed-off interval, Storage open, a pause, sampling off")
    func cadence() {
        #expect(ClusterStatusDetails.cadence(input(currentInterval: 40)) == "Figures every 40 s while refreshes fail (normally 10 s) · storage every 5 min, and with each refresh while Storage is open · usage every minute while a job runs")
        #expect(ClusterStatusDetails.cadence(input(isStorageOpen: true)) == "Figures every 10 s · storage with each refresh while Storage is open (otherwise every 5 min) · usage every minute while a job runs")
        #expect(ClusterStatusDetails.cadence(input(isPaused: true)) == "Paused: no background refreshes")
        #expect(ClusterStatusDetails.cadence(input(samplesUsage: false)).hasSuffix("usage sampling off"))
        #expect(ClusterStatusDetails.interval(10) == "10 s")
        #expect(ClusterStatusDetails.interval(60) == "minute")
        #expect(ClusterStatusDetails.interval(90) == "90 s")
        #expect(ClusterStatusDetails.interval(300) == "5 min")
    }

    @Test("A failed refresh is its own warning row")
    func failureRow() {
        let failure = RefreshFailure(kind: .transport, message: "Connection timed out", detail: "", consecutiveCount: 3, date: since)
        let row = ClusterStatusDetails(input(failure: failure)).refresh.last
        #expect(row?.label == "Failed")
        #expect(row?.isWarning == true)
        #expect(row?.value.hasPrefix("Connection timed out (") == true)
        #expect(row?.value.hasSuffix(", 3 in a row)") == true)
    }

    @Test("Refresh's tooltip: the last duration, or the failure; why it is off")
    func refreshHelp() {
        #expect(RefreshButtonHelp.text(clusterName: "Calder", allowsRefresh: true, phase: .live, intervalText: "10 s", lastDurationMs: 2300, failure: nil)
            == "Refresh Calder now (⌘R) · the last took 2.3 s · refreshes every 10 s")
        let failure = RefreshFailure(kind: .clusterSide, message: "Slurm is not answering", detail: "", consecutiveCount: 1, date: since)
        #expect(RefreshButtonHelp.text(clusterName: "Calder", allowsRefresh: true, phase: .live, intervalText: "20 s", lastDurationMs: 2300, failure: failure)
            == "Refresh Calder now (⌘R) · the last refresh failed: Slurm is not answering · refreshes every 20 s")
        #expect(RefreshButtonHelp.text(clusterName: "Calder", allowsRefresh: false, phase: .signingIn, intervalText: "10 s", lastDurationMs: nil, failure: nil)
            == "Available once the sign-in finishes")
    }

    @Test("The overview's one line for every cluster")
    func overviewSummary() {
        typealias Cluster = OverviewStatusSummary.Cluster
        let live = Cluster(isEnabled: true, isLive: true, isDegraded: false)
        let down = Cluster(isEnabled: true, isLive: false, isDegraded: false)
        let off = Cluster(isEnabled: false, isLive: false, isDegraded: false)
        #expect(OverviewStatusSummary([live, live]).text == "2 live")
        #expect(OverviewStatusSummary([live, live]).tint == .green)
        #expect(OverviewStatusSummary([live, Cluster(isEnabled: true, isLive: true, isDegraded: true)]).tint == .orange)
        #expect(OverviewStatusSummary([live, down]).text == "1 of 2 live")
        #expect(OverviewStatusSummary([live, off]).text == "1 live")
        #expect(OverviewStatusSummary([down, down]).text == "None live")
        #expect(OverviewStatusSummary([off, off]).text == "Monitoring off")
    }
}

@MainActor
@Suite("Toolbar: session actions")
struct ToolbarSessionActionTests {
    typealias Availability = ClusterSessionCommand.Availability

    @Test("The popover offers what the \"⋯\" menu offered, enabled alike")
    func availability() {
        let all = ClusterSessionCommand.availability(primary: nil, includesPrimary: false, isEnabled: true, isSigningIn: false, isAnyLoginActive: false)
        #expect(all == [
            Availability(kind: .pauseOrResume, isEnabled: true),
            Availability(kind: .reconnect, isEnabled: true),
            Availability(kind: .disconnect, isEnabled: true),
            Availability(kind: .turnOff, isEnabled: true)
        ])
        let signingIn = ClusterSessionCommand.availability(primary: nil, includesPrimary: false, isEnabled: true, isSigningIn: true, isAnyLoginActive: true)
        #expect(signingIn.allSatisfy { !$0.isEnabled })
        // The sidebar's context menu leads with Connect or Turn On.
        let menu = ClusterSessionCommand.availability(primary: .connect, includesPrimary: true, isEnabled: true, isSigningIn: false, isAnyLoginActive: false)
        #expect(menu.first == Availability(kind: .connect, isEnabled: true))
        let turnOn = ClusterSessionCommand.availability(primary: .turnOn, includesPrimary: true, isEnabled: false, isSigningIn: false, isAnyLoginActive: true)
        #expect(turnOn.first == Availability(kind: .turnOn, isEnabled: false))
        // The popover never offers a sign-in of its own.
        let popover = ClusterSessionCommand.availability(primary: .connect, includesPrimary: false, isEnabled: true, isSigningIn: false, isAnyLoginActive: false)
        #expect(!popover.contains { $0.kind == .connect })
    }

    @Test("Reconnect… only asks: the window's dialog gets the reconnect confirmation, nothing signs in")
    func reconnectAsks() throws {
        let model = PreviewModels.fixtureModel { session, snapshot in
            session.installPreviewState(snapshot: snapshot, isLoggedIn: true, statusMessage: "Last refresh 11:49:50")
        }
        let session = try #require(model.session(for: .calder))
        let flow = SignInFlow(model: model)
        let commands = ClusterSessionCommand.commands(model: model, session: session, signInFlow: flow, includesPrimary: false)
        #expect(commands.map(\.buttonTitle) == ["Pause monitoring", "Reconnect…", "Disconnect…", "Turn off monitoring"])
        #expect(commands.map(\.menuTitle) == ["Pause Monitoring", "Reconnect Calder…", "Disconnect Calder…", "Turn Off Calder Monitoring"])
        let reconnect = try #require(commands.first { $0.kind == .reconnect })
        reconnect.perform()
        #expect(flow.confirmation?.kind == .reconnect)
        #expect(flow.confirmation?.clusterIDs == [.calder])
        #expect(!session.isLoggingIn && !session.isLoginQueued)
    }
}

@Suite("Toolbar: GPU chips")
struct ToolbarGPUChipTests {
    private func gpuNode(_ name: String, gres: String, total: Int, allocated: Int, partition: String) -> NodeSummary {
        NodeSummary(
            node: name, partitions: [partition], state: allocated == total ? "alloc" : "mix",
            cpuAllocated: 32, cpuIdle: 32, cpuOther: 0, cpuTotal: 64,
            gres: gres, gpuTotal: total, gpuAllocated: allocated, gpuIdle: total - allocated
        )
    }

    private func gpuJob(_ id: String, model: String?, count: Int) -> Job {
        let perNode = model.map { "gres/gpu:\($0):\(count)" } ?? "gres/gpu:\(count)"
        return Job(
            jobId: id, partition: "gpu", name: "job\(id)", user: "user1", state: "RUNNING",
            elapsed: "1:00:00", timeLimit: "1-00:00:00", nodes: "1", reasonOrNodeList: "gpu001",
            nodeList: "gpu001", numCpus: 8, numTasks: 1,
            reqTres: "cpu=8,mem=64G,node=1,gres/gpu=\(count)",
            allocTres: "cpu=8,mem=64G,node=1,gres/gpu=\(count)",
            tresPerNode: perNode
        )
    }

    @Test("One chip per model up to two; past that one chip for the cluster")
    func layout() {
        let one = GPUFleet(nodes: [gpuNode("h1", gres: "gpu:nvidia_h200:8", total: 8, allocated: 4, partition: "gpu")])
        let two = GPUFleet(nodes: [
            gpuNode("h1", gres: "gpu:nvidia_h200:8", total: 8, allocated: 4, partition: "gpu"),
            gpuNode("l1", gres: "gpu:nvidia_l40:4", total: 4, allocated: 4, partition: "lovelace")
        ])
        let three = GPUFleet(nodes: [
            gpuNode("h1", gres: "gpu:nvidia_h200:8", total: 8, allocated: 4, partition: "gpu"),
            gpuNode("l1", gres: "gpu:nvidia_l40:4", total: 4, allocated: 4, partition: "lovelace"),
            gpuNode("s1", gres: "gpu:nvidia_l40s:4", total: 4, allocated: 0, partition: "lovelace")
        ])
        #expect(ToolbarGPUChipLayout.make([]) == nil)
        #expect(ToolbarGPUChipLayout.make(one.pools) == .perPool(one.pools))
        #expect(ToolbarGPUChipLayout.make(two.pools) == .perPool(two.pools))
        #expect(ToolbarGPUChipLayout.make(three.pools) == .combined(three.pools))
    }

    @Test("My GPUs per pool, as the Jobs summary line counts them; an untyped request only on a one-model cluster")
    func mine() {
        let pools = GPUFleet(nodes: [
            gpuNode("h1", gres: "gpu:nvidia_h200:8", total: 8, allocated: 6, partition: "gpu"),
            gpuNode("l1", gres: "gpu:nvidia_l40:4", total: 4, allocated: 1, partition: "lovelace")
        ]).pools
        let jobs = [gpuJob("1", model: "nvidia_h200", count: 2), gpuJob("2", model: "nvidia_h200", count: 1), gpuJob("3", model: nil, count: 1)]
        let held = MyGPUs.byPool(jobs: jobs, profile: .calder, pools: pools)
        #expect(held == ["H200": 3])
        let onePool = Array(pools.prefix(1))
        #expect(MyGPUs.byPool(jobs: jobs, profile: .calder, pools: onePool) == ["H200": 4])

        #expect(MyGPUs.sentence(mine: 3, allocated: 6) == "3 of the 6 allocated are yours")
        #expect(MyGPUs.sentence(mine: 1, allocated: 6) == "1 of the 6 allocated is yours")
        #expect(MyGPUs.sentence(mine: 0, allocated: 6) == "None of the 6 allocated is yours")
        #expect(MyGPUs.sentence(mine: 6, allocated: 6) == "All 6 allocated are yours")
        #expect(MyGPUs.sentence(mine: 0, allocated: 0) == nil)
    }

    private func point(idle: Int, unknown: Int? = 0, byModel: [String: Int]?) -> TrendPoint {
        var point = TrendPoint(
            collectedAt: "2026-12-03T12:00:00Z", totalJobs: 1, runningJobs: 1, pendingJobs: 0,
            gpuTotal: 12, gpuAllocated: 12 - idle, gpuIdle: idle, unavailableGpuNodes: 0,
            homeUsedPercent: nil, scratchUsedPercent: nil, homeAvailableGB: nil, scratchAvailableGB: nil,
            flashUsedPercent: nil, flashAvailableGB: nil, gpuUnknown: unknown
        )
        point.gpuIdleByModel = byModel
        return point
    }

    @Test("A pool's history: its own figure where recorded, the total only on a one-model cluster, gaps otherwise")
    func history() {
        let recorded = point(idle: 5, byModel: ["H200": 4, "L40": 1])
        #expect(ToolbarGPUHistory.idle(of: "H200", at: recorded, isOnlyPool: false) == 4)
        #expect(ToolbarGPUHistory.idle(of: "L40S", at: recorded, isOnlyPool: false) == nil)
        let old = point(idle: 5, byModel: nil)
        #expect(ToolbarGPUHistory.idle(of: "H200", at: old, isOnlyPool: true) == 5)
        #expect(ToolbarGPUHistory.idle(of: "H200", at: old, isOnlyPool: false) == nil)
        #expect(ToolbarGPUHistory.idle(of: "H200", at: point(idle: 5, unknown: 2, byModel: nil), isOnlyPool: true) == nil)
    }

    @Test("New points record each model with known allocation; old history still decodes")
    func trendPointModels() throws {
        let snapshot = ClusterSnapshot(
            collectedAt: "2026-12-03T12:00:00Z",
            jobs: [],
            nodes: [
                gpuNode("h1", gres: "gpu:nvidia_h200:8", total: 8, allocated: 5, partition: "gpu"),
                gpuNode("l1", gres: "gpu:nvidia_l40:4", total: 4, allocated: 4, partition: "lovelace")
            ]
        )
        #expect(TrendPoint(snapshot: snapshot).gpuIdleByModel == ["H200": 3, "L40": 0])
        #expect(TrendPoint(snapshot: ClusterSnapshot(collectedAt: "2026-12-03T12:00:00Z")).gpuIdleByModel == nil)

        let line = #"{"collectedAt":"2026-12-03T12:00:00Z","totalJobs":1,"runningJobs":1,"pendingJobs":0,"gpuTotal":8,"gpuAllocated":5,"gpuIdle":3,"unavailableGpuNodes":0}"#
        let decoded = try JSONDecoder().decode(TrendPoint.self, from: Data(line.utf8))
        #expect(decoded.gpuIdleByModel == nil)
        let roundTrip = try JSONDecoder().decode(TrendPoint.self, from: JSONEncoder().encode(TrendPoint(snapshot: snapshot)))
        #expect(roundTrip.gpuIdleByModel == ["H200": 3, "L40": 0])
    }
}

/// The window as the app builds it: the toolbar is identified and
/// customisable, one configuration for every cluster page and one for the
/// overview.
@MainActor
@Suite(
    "Toolbar: customisation",
    .serialized,
    .enabled(if: LayoutHost.windowServerAvailable, "needs a logged-in macOS session (a window server)")
)
struct ToolbarCustomisationTests {
    @Test("Each page's toolbar can be customised, with the default items in order")
    func customisable() throws {
        let model = PreviewModels.fixtureModel { session, snapshot in
            session.installPreviewState(snapshot: snapshot, isLoggedIn: true, statusMessage: "Last refresh 11:49:50")
        }
        model.selection = .cluster(.calder)
        let controller = NSHostingController(rootView: ContentView(model: model))
        controller.sceneBridgingOptions = [.toolbars, .title]
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1220, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.toolbarStyle = .unified
        window.contentViewController = controller
        window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
        window.orderFrontRegardless()
        defer { window.tearDownForTests() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))

        let cluster = try #require(window.toolbar)
        #expect(cluster.identifier == "cluster")
        #expect(cluster.allowsUserCustomization)
        let delegate = try #require(cluster.delegate)
        let defaults = delegate.toolbarDefaultItemIdentifiers?(cluster).map(\.rawValue) ?? []
        #expect(defaults.filter { ["gpus", "status", "refresh", "goto", "inspector"].contains($0) } == ["gpus", "status", "refresh", "goto", "inspector"])

        model.selection = .overview
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        let overview = try #require(window.toolbar)
        #expect(overview.identifier == "overview")
        #expect(overview.allowsUserCustomization)
    }
}

extension NSWindow {
    /// Takes a test window down with its bridged toolbar. An identified
    /// toolbar stays in the family of every live toolbar sharing its
    /// identifier, and AppKit mirrors an item one member inserts into the
    /// others at the same index: a window left alive with fewer items makes
    /// the next window's insert raise ("index>=0 && index<=[_currentItems
    /// count]"). The app has one dashboard window; tests open many.
    func tearDownForTests() {
        orderOut(nil)
        toolbar = nil
        contentViewController = nil
    }
}
