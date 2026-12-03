import HPCCore
import HPCDesign
import AppKit
import SwiftUI
import Testing
@testable import AIREMonitorApp

// Two suites share the fixtures and hosting helpers below:
//
// - "Minimum window layout" (always on): hosts the real dashboards at the
//   narrowest the detail column can get and fails when anything needs more
//   width. This is the assertion the renders below never made — the AIRE
//   Nodes overflow shipped although a render showed it.
// - "Preview renders" (opt-in, scripts/render_previews.sh): PNG screenshots
//   for reviewing layout by eye when a screen capture is not possible.
//
// Nothing here touches the network, the Keychain or the real runtime
// directory: the models point at a throwaway project root and a username
// with no control sockets, and start no timers. The only process a hosted
// view starts is the Files tab's `ssh -O check` pre-flight, which asks a
// control socket that does not exist and never opens a connection.

// MARK: - Minimum window layout

/// Every cluster tab, sign-in screen and the overview must fit the detail
/// column at ContentView's minimum window size. A width check sees overflow
/// (content wider than the column, which AppKit then clips or centres off
/// both edges); it cannot see text that wraps or truncates to fit, which is
/// what `lineLimit(1)`/`fixedSize()` on labels turn into measurable overflow.
@MainActor
@Suite(
    "Minimum window layout",
    .enabled(if: LayoutHost.windowServerAvailable, "needs a logged-in macOS session (a window server)")
)
struct MinimumWindowLayoutTests {
    /// The narrowest the detail column gets: ContentView's minimum window
    /// width minus the sidebar column's minimum width.
    static let detailWidth: CGFloat = ContentView.minimumDetailSize.width
    /// ContentView's minimum height. Height only scrolls; it matters for the
    /// panes that fill the column (Files, Terminal).
    static let detailHeight: CGFloat = ContentView.minimumDetailSize.height

    @Test("Each cluster tab fits while live", arguments: catalogIDs, DashboardTab.allCases)
    func liveTab(id: ClusterID, tab: DashboardTab) throws {
        let model = PreviewModels.fixtureModel { session, snapshot in
            session.installPreviewState(
                snapshot: snapshot,
                history: PreviewModels.history(from: snapshot),
                isLoggedIn: true,
                statusMessage: "Last refresh 11:49:50"
            )
        }
        try expectClusterFits(model: model, id: id, tab: tab)
    }

    @Test("Each cluster tab fits while showing a cached snapshot", arguments: catalogIDs, DashboardTab.allCases)
    func cachedTab(id: ClusterID, tab: DashboardTab) throws {
        // Not signed in, with an error banner, instead of the live refresh
        // controls: the stale phase with Connect in the header once
        // installPreviewState marks the startup probe as done, the
        // "checking" phase while it does not.
        let model = PreviewModels.fixtureModel { session, snapshot in
            session.installPreviewState(
                snapshot: snapshot,
                history: PreviewModels.history(from: snapshot),
                isLoggedIn: false,
                statusMessage: "Showing the snapshot from 12:49",
                errorMessage: "\(session.displayName) SSH session expired — use Connect to sign in to \(session.displayName) again."
            )
        }
        try expectClusterFits(model: model, id: id, tab: tab)
    }

    @Test("The status strip fits for every refresh failure kind", arguments: catalogIDs, PreviewModels.FailureState.allCases)
    func failureStrip(id: ClusterID, state: PreviewModels.FailureState) throws {
        let model = PreviewModels.fixtureModel { session, snapshot in
            state.install(on: session, snapshot: snapshot)
        }
        try expectClusterFits(model: model, id: id, tab: .jobs)
    }

    @Test("The status strip fits with its details open")
    func expandedStrip() {
        for state in PreviewModels.FailureState.allCases {
            let input = state.input(clusterName: "Calder")
            let content = ClusterStatusContent.make(input)
            #expect(content?.details != nil, "\(state.rawValue) has no details to open")
            guard let content else {
                continue
            }
            // Placed as the cluster page places it: one line inside the
            // page margin, across the narrowest detail column. (On macOS 14
            // and 15 a push button's bezel reaches a few points past its
            // layout frame; the margin is where it lands, as for the tab
            // row's buttons above.)
            let measurement = LayoutHost.measure(
                StatusStripView(content: content, clusterName: "Calder", initiallyExpanded: true)
                    .padding(.horizontal, Spacing.pageMargin),
                width: Self.detailWidth,
                height: Self.detailHeight
            )
            #expect(measurement.fits, "\(state.rawValue) strip, details open: \(measurement.problem)")
        }
    }

    @Test("Capacity fits while GPU allocation is unknown", arguments: catalogIDs, [DashboardTab.capacity])
    func unknownGPUAllocation(id: ClusterID, tab: DashboardTab) throws {
        let model = PreviewModels.fixtureModel { session, snapshot in
            PreviewModels.installUnknownGPUAllocation(on: session, snapshot: snapshot)
        }
        try expectClusterFits(model: model, id: id, tab: tab)
    }

    @Test("Sign-in screens fit", arguments: catalogIDs, PreviewModels.SignInState.allCases)
    func signInScreen(id: ClusterID, state: PreviewModels.SignInState) throws {
        let model = PreviewModels.fixtureModel { session, _ in
            state.install(on: session)
        }
        try expectClusterFits(model: model, id: id, tab: .jobs)
    }

    @Test("The window, toolbar included, shrinks to exactly 880 x 600")
    func windowMinimum() throws {
        let model = PreviewModels.fixtureModel { session, snapshot in
            session.installPreviewState(snapshot: snapshot, isLoggedIn: true, statusMessage: "Last refresh 11:49:50")
        }
        model.selection = .cluster(.aire)
        // As DashboardWindowPresenter builds it: the pages' toolbars and
        // titles become the window's own unified toolbar.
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
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        #expect(window.toolbar != nil, "the toolbar is bridged into the window")
        window.setContentSize(NSSize(width: 100, height: 100))
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let minimum = ContentView.minimumWindowSize
        #expect(abs(window.frame.width - minimum.width) <= 1, "width \(window.frame.width)")
        #expect(abs(window.frame.height - minimum.height) <= 1, "height \(window.frame.height)")
    }

    @Test("The session bar fits the narrowest sidebar in every state", arguments: PreviewModels.SessionBarState.allCases)
    func sessionBar(state: PreviewModels.SessionBarState) {
        let model = PreviewModels.sessionBarModel(state)
        let measurement = LayoutHost.measure(
            SessionBar(model: model),
            width: ContentView.sidebarMinimumWidth,
            height: 1200
        )
        #expect(measurement.fits, "Session bar (\(state.rawValue)): \(measurement.problem)")
    }

    @Test("The overview fits", arguments: PreviewModels.OverviewState.allCases)
    func overview(state: PreviewModels.OverviewState) {
        let model = PreviewModels.fixtureModel { session, snapshot in
            state.install(on: session, snapshot: snapshot)
        }
        model.selection = .overview
        let measurement = LayoutHost.measure(OverviewDashboard(model: model), width: Self.detailWidth, height: Self.detailHeight)
        #expect(measurement.fits, "Overview (\(state.rawValue)): \(measurement.problem)")
    }

    private func expectClusterFits(model: AppModel, id: ClusterID, tab: DashboardTab) throws {
        let session = try #require(model.session(for: id))
        model.selection = .cluster(id)
        session.dashboard.selectedTab = tab
        let measurement = LayoutHost.measure(
            ClusterDashboardView(model: model, session: session),
            width: Self.detailWidth,
            height: Self.detailHeight
        )
        #expect(measurement.fits, "\(session.displayName) · \(tab.title): \(measurement.problem)")
    }
}

// MARK: - Offscreen renders

/// Offscreen screenshots of the real UI, for reviewing layout without a
/// display session (screen capture is often unavailable to tooling).
///
/// Disabled unless HPC_RENDER_PREVIEWS names an output directory; run it
/// through scripts/render_previews.sh. Snapshot data comes from
/// HPC_PREVIEW_DATA (a directory laid out like .runtime/clusters/<id>/ with
/// latest_snapshot.json and optionally snapshot_history.jsonl); a cluster
/// without one there falls back to the checked-in fixtures (CoreFixtures).
/// The minimum-size renders are also measured, so real data that overflows
/// the column fails the run (the PNG is still written).
@MainActor
@Suite(
    "Preview renders",
    .enabled(if: ProcessInfo.processInfo.environment["HPC_RENDER_PREVIEWS"] != nil),
    // One at a time: a render blocks the main actor for its whole run, and
    // the Files render waits on main-actor tasks of its own.
    .serialized
)
struct PreviewRenderTests {
    private let outputDirectory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HPC_RENDER_PREVIEWS"] ?? "/tmp")
    /// Job actions that do nothing, for renders.
    static let noJobActions = JobActions(tailOutput: { _ in }, browseWorkDir: { _ in }, cancel: { _ in })

    /// The attention lines the status item's menu starts with, as the
    /// controller builds them.
    /// Room for a menu that a long row widens.
    static let menuRenderWidth: CGFloat = 480

    static func menuAttention(_ model: AppModel) -> [MenuAttentionLine] {
        MenuAttentionLine.lines(OverviewDigest(sessions: model.sessions).attentionRows)
    }
    private let dataDirectory = ProcessInfo.processInfo.environment["HPC_PREVIEW_DATA"]

    private static let comfortable = CGSize(width: 1440, height: 920)
    private static let minimum = ContentView.minimumWindowSize
    /// The detail column of the comfortable window, for renders of one
    /// cluster's dashboard on its own (no sidebar-column artefact).
    private static let comfortableDetail = CGSize(width: 1100, height: 760)

    @Test("Render every main surface")
    func renderAll() throws {
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            let suffix = appearance == .darkAqua ? "dark" : "light"
            // Everything live, comfortable window.
            let model = makeModel()
            model.selection = .overview
            try render(ContentView(model: model), size: Self.comfortable, appearance: appearance, name: "overview-live-\(suffix)")
            guard appearance == .darkAqua else {
                // Jobs, plus Capacity, drawn in node-state colours (state
                // pills, node cells and legends), whose contrast light mode
                // tests hardest.
                for session in model.sessions {
                    model.selection = .cluster(session.id)
                    for tab in [DashboardTab.jobs, .capacity] {
                        session.dashboard.selectedTab = tab
                        try render(ContentView(model: model), size: Self.comfortable, appearance: appearance, name: "\(session.id.rawValue)-\(tab.rawValue)-\(suffix)")
                    }
                }
                // Tinted text on tinted fills is where light mode loses
                // contrast: check the status strip there too.
                try renderStrips(appearance: appearance, suffix: suffix)
                continue
            }
            for session in model.sessions {
                model.selection = .cluster(session.id)
                for tab in DashboardTab.allCases {
                    session.dashboard.selectedTab = tab
                    try render(ContentView(model: model), size: Self.comfortable, appearance: appearance, name: "\(session.id.rawValue)-\(tab.rawValue)-\(suffix)")
                    // Minimum window size: catches truncation by eye and
                    // overflow by measurement.
                    let measurement = LayoutHost.measure(
                        ClusterDashboardView(model: model, session: session),
                        width: MinimumWindowLayoutTests.detailWidth,
                        height: MinimumWindowLayoutTests.detailHeight
                    )
                    #expect(measurement.fits, "\(session.displayName) · \(tab.title) with this data: \(measurement.problem)")
                    // …and by eye: the detail column alone at that size.
                    try renderDetail(model: model, session: session, size: ContentView.minimumDetailSize, appearance: appearance, name: "\(session.id.rawValue)-\(tab.rawValue)-detail-min-\(suffix)")
                }
                session.dashboard.selectedTab = .capacity
                try render(ContentView(model: model), size: Self.minimum, appearance: appearance, name: "\(session.id.rawValue)-capacity-min-\(suffix)")
                // A little above the minimum, to compare how the start
                // rows and the node map's controls reflow once there is
                // room (AIRE's four node classes step the controls down at
                // the minimum).
                for width in [1100, 1220] {
                    try render(ContentView(model: model), size: CGSize(width: width, height: 760), appearance: appearance, name: "\(session.id.rawValue)-capacity-\(width)x760-\(suffix)")
                }
            }
            model.selection = .overview
            try render(ContentView(model: model), size: Self.minimum, appearance: appearance, name: "overview-min-\(suffix)")

            // Sidebar on its own (NavigationSplitView's sidebar column uses a
            // material background that layer rendering cannot draw).
            try render(
                AppSidebar(model: model).environment(\.colorScheme, appearance == .darkAqua ? .dark : .light),
                size: CGSize(width: ContentView.sidebarIdealWidth, height: 600),
                appearance: appearance,
                name: "sidebar-\(suffix)"
            )

            // Menu bar menu (a stand-in: an NSMenu cannot be drawn offscreen).
            try render(
                MenuBarMenuPreview(entries: MenuBarMenuLayout.build(digest: MenuBarDigest(model: model), attention: Self.menuAttention(model)))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10),
                size: CGSize(width: Self.menuRenderWidth, height: 760),
                appearance: appearance,
                name: "menubar-live-\(suffix)"
            )

            // The inspector for the first job anywhere.
            if let session = model.sessions.first(where: { ($0.snapshot?.jobs.isEmpty ?? true) == false }),
               let job = session.snapshot?.jobs.sorted(by: jobDisplayOrder).first {
                let inspector = JobInspectorContent(profile: session.profile, job: job, actions: Self.noJobActions, isSampling: .constant(true))
                try render(inspector, size: CGSize(width: InspectorPresentation.idealWidth, height: 1000), appearance: appearance, name: "\(session.id.rawValue)-job-inspector-\(suffix)")
            }

            // The inspector for a pending array remainder ("123_[2-58]"),
            // with its running tasks passed in, as the page does.
            if let session = model.sessions.first(where: { $0.snapshot?.jobs.contains(where: \.isArrayRemainder) == true }),
               let jobs = session.snapshot?.jobs,
               let remainder = jobs.first(where: \.isArrayRemainder) {
                let inspector = JobInspectorContent(
                    profile: session.profile,
                    job: remainder,
                    runningSiblings: JobsDashboard.runningSiblings(of: remainder, in: jobs),
                    actions: Self.noJobActions,
                    isSampling: .constant(true)
                )
                try render(inspector, size: CGSize(width: InspectorPresentation.idealWidth, height: 1000), appearance: appearance, name: "\(session.id.rawValue)-job-inspector-array-remainder-\(suffix)")
            }

            // The status strip for each refresh failure kind, on the
            // detail column at the minimum window size.
            for state in PreviewModels.FailureState.allCases {
                let failing = makeModel()
                if let calder = failing.session(for: .calder), let snapshot = calder.snapshot {
                    state.install(on: calder, snapshot: snapshot)
                    calder.dashboard.selectedTab = .jobs
                    try renderDetail(model: failing, session: calder, size: ContentView.minimumDetailSize, appearance: appearance, name: "calder-strip-\(state.rawValue)-min-\(suffix)")
                }
            }
            try renderStrips(appearance: appearance, suffix: suffix)

            // A paused cluster's Trends ("Last point … · paused").
            let paused = makeModel()
            if let aire = paused.session(for: .aire), let snapshot = aire.snapshot {
                aire.installPreviewState(
                    snapshot: snapshot,
                    history: PreviewModels.history(from: snapshot),
                    isLoggedIn: true,
                    statusMessage: aire.pausedStatusText,
                    isPaused: true
                )
                aire.dashboard.selectedTab = .capacity
                try renderDetail(model: paused, session: aire, size: Self.comfortableDetail, appearance: appearance, name: "aire-capacity-paused-\(suffix)")
            }


            // GPU allocation unknown (node details failed): the pool meters,
            // the start rows and the idle-GPU chart must say so, not show a
            // free pool or a dip to 0.
            let unknownGPUs = makeModel()
            for session in unknownGPUs.sessions {
                guard let snapshot = session.snapshot else {
                    continue
                }
                PreviewModels.installUnknownGPUAllocation(on: session, snapshot: snapshot)
                for tab in [DashboardTab.capacity] {
                    session.dashboard.selectedTab = tab
                    try renderDetail(model: unknownGPUs, session: session, size: Self.comfortableDetail, appearance: appearance, name: "\(session.id.rawValue)-\(tab.rawValue)-gpu-unknown-\(suffix)")
                }
            }

            // The confirmations' wording (the system dialog itself cannot be
            // rendered offscreen): route change, disconnect, reconnect.
            for (name, confirmation) in PreviewModels.sampleConfirmations {
                try render(
                    ConfirmationCopyPreview(confirmation: confirmation),
                    size: CGSize(width: 420, height: 400),
                    appearance: appearance,
                    name: "confirm-\(name)-\(suffix)"
                )
            }

            // Calder not signed in (never connected), signing in, loading.
            let partial = makeModel()
            if let calder = partial.session(for: .calder) {
                PreviewModels.SignInState.notConnected.install(on: calder)
                partial.selection = .overview
                try render(ContentView(model: partial), size: Self.comfortable, appearance: appearance, name: "overview-calder-not-connected-\(suffix)")
                partial.selection = .cluster(.calder)
                try render(ContentView(model: partial), size: Self.comfortable, appearance: appearance, name: "calder-hero-not-connected-\(suffix)")
                PreviewModels.SignInState.signingIn.install(on: calder)
                try render(ContentView(model: partial), size: Self.comfortable, appearance: appearance, name: "calder-hero-signing-in-\(suffix)")
                PreviewModels.SignInState.loadingFirstSnapshot.install(on: calder)
                try render(ContentView(model: partial), size: Self.comfortable, appearance: appearance, name: "calder-hero-loading-\(suffix)")
                PreviewModels.SignInState.setupProblem.install(on: calder)
                try renderDetail(model: partial, session: calder, size: Self.comfortableDetail, appearance: appearance, name: "calder-hero-setup-problem-\(suffix)")
                // The sidebar while Calder needs a sign-in: Connect in the
                // session bar.
                PreviewModels.SignInState.notConnected.install(on: calder)
                partial.selection = .cluster(.calder)
                try render(
                    AppSidebar(model: partial).environment(\.colorScheme, appearance == .darkAqua ? .dark : .light),
                    size: CGSize(width: ContentView.sidebarIdealWidth, height: 600),
                    appearance: appearance,
                    name: "sidebar-sign-in-\(suffix)"
                )
                // The menu bar while Calder is signed in but has no snapshot yet.
                try render(
                    MenuBarMenuPreview(entries: MenuBarMenuLayout.build(digest: MenuBarDigest(model: partial), attention: Self.menuAttention(partial)))
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(10),
                    size: CGSize(width: Self.menuRenderWidth, height: 760),
                    appearance: appearance,
                    name: "menubar-partial-\(suffix)"
                )
            }
        }
    }

    @Test("Render the session bar, Resource use and a job's usage")
    func renderSessionsAndUsage() throws {
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let now = Date()
        let report = SessionSharingReport(
            sessions: [
                SharedSessionStatus(name: "rash", displayName: "rash", socketPath: "/tmp/jump.sock", stableLinkPath: "/tmp/rash.sock", since: now.addingTimeInterval(-23 * 3600 - 300)),
                SharedSessionStatus(name: "aire", displayName: "AIRE", socketPath: "/tmp/aire.sock", stableLinkPath: "/tmp/aire.sock", since: now.addingTimeInterval(-10 * 3600 - 49 * 60))
            ],
            aliases: [
                SharedAliasStatus(alias: "aire", sessionName: "aire", state: .linked),
                SharedAliasStatus(alias: "rash", sessionName: "rash", state: .linked),
                SharedAliasStatus(alias: "aire-rash", sessionName: "aire", state: .heldByOtherSession(since: now.addingTimeInterval(-36_000)))
            ],
            isSharing: true
        )
        let jobs = [
            Job(jobId: "489997", partition: "gpu_hopper", name: "train-llm", state: "RUNNING", elapsed: "3:12:09", nodes: "1", tresPerNode: "gres/gpu:nvidia_h200:4"),
            Job(jobId: "490008", partition: "cpu_turin", name: "preprocess", state: "RUNNING", elapsed: "0:42:10", nodes: "1"),
            Job(jobId: "490032", partition: "gpu_hopper", name: "eval", state: "PENDING", nodes: "1", tresPerNode: "gres/gpu:nvidia_h200:1")
        ]
        func gpu(_ index: Int, _ utilization: Double, _ memory: Double) -> GPUUsage {
            GPUUsage(index: index, name: "NVIDIA H200", utilizationPercent: utilization, memoryUsedMB: memory, memoryTotalMB: 143_771, powerWatts: 120 + utilization * 5.5, temperatureC: 38 + utilization / 3)
        }
        let rows = [
            JobNodeUsage(jobID: "489997", displayID: "489997", node: "calder-h200-03", cpusAllocated: 64, cpusBusy: 9.4,
                         memoryUsedMB: 98_000, memoryPeakMB: 120_000, memoryLimitMB: 512_000, gpuIndices: [0, 1, 2, 3],
                         gpus: [gpu(0, 97, 121_000), gpu(1, 1, 600), gpu(2, 0, 600), gpu(3, 95, 118_000)]),
            JobNodeUsage(jobID: "490008", displayID: "490008", node: "calder-cpu-12", cpusAllocated: 32, cpusBusy: 30.1,
                         memoryUsedMB: 40_000, memoryPeakMB: 52_000, memoryLimitMB: 128_000)
        ]
        let usage = JobUsageSummary.summaries(from: rows, sampledAt: now.addingTimeInterval(-25))
        var history = JobUsageHistory()
        for minute in stride(from: 90, through: 0, by: -1) {
            let wobble = Double((minute * 37) % 23) - 11
            let sample = JobUsageSummary.summaries(from: [
                JobNodeUsage(jobID: "489997", displayID: "489997", node: "calder-h200-03", cpusAllocated: 64, cpusBusy: 9 + wobble / 4,
                             memoryUsedMB: 98_000, memoryLimitMB: 512_000, gpuIndices: [0, 1, 2, 3],
                             gpus: [gpu(0, 90 + wobble / 2, 121_000), gpu(1, 1, 600), gpu(2, 0, 600), gpu(3, 88 + wobble / 2, 118_000)])
            ], sampledAt: now.addingTimeInterval(Double(-minute) * 60))
            history.record(sample, running: ["489997", "490008"])
        }
        let profile = ClusterProfile.calder

        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            let suffix = appearance == .darkAqua ? "dark" : "light"
            let model = makeModel()
            model.installPreviewSharing(
                report,
                drops: [.calder: SessionDrop(at: now.addingTimeInterval(-600), lasted: 3 * 3600 + 610)],
                dropped: [.calder]
            )
            model.sessions.first { $0.id == .calder }?.installPreviewState(snapshot: nil, isLoggedIn: false)
            try render(
                SessionBar(model: model)
                    .environment(\.colorScheme, appearance == .darkAqua ? .dark : .light),
                size: CGSize(width: ContentView.sidebarIdealWidth, height: 220),
                appearance: appearance,
                name: "session-bar-\(suffix)"
            )
            // The Jobs list with sampling on: the Usage column's figures.
            // The summary line reads the session's snapshot, so the jobs go
            // there too.
            let dashboardState = ClusterDashboardState()
            let jobsSession = try #require(model.session(for: .calder))
            jobsSession.installPreviewState(
                snapshot: ClusterSnapshot(collectedAt: SoakSnapshots.stamp(now), jobs: jobs),
                isLoggedIn: true
            )
            try render(
                JobsDashboard(
                    profile: profile,
                    jobs: jobs,
                    collectedAt: now,
                    dashboard: dashboardState,
                    session: jobsSession,
                    trendWindow: .hour,
                    usage: usage,
                    isSampling: true,
                    actions: Self.noJobActions
                ),
                size: CGSize(width: 1000, height: 420),
                appearance: appearance,
                name: "calder-job-usage-\(suffix)"
            )
            let inspector = JobInspectorContent(
                profile: profile,
                job: jobs[0],
                usage: usage["489997"],
                usageSeries: history.series(for: "489997"),
                actions: Self.noJobActions,
                isSampling: .constant(true)
            )
            try render(inspector, size: CGSize(width: InspectorPresentation.idealWidth, height: 1300), appearance: appearance, name: "calder-job-inspector-usage-\(suffix)")
        }
    }

    @Test("Render the desktop widget's cluster blocks, live and cached")
    func renderWidgetBlocks() throws {
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let model = makeModel()
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            let suffix = appearance == .darkAqua ? "dark" : "light"
            for isStale in [false, true] {
                // The widget's panel (glass, header, footer) lives in its own
                // executable; this stand-in draws the shared blocks as the
                // widget lays them out (548 pt wide, its 10 pt surfaces).
                let blocks = model.sessions.map { session in
                    ClusterBlockModel.make(
                        name: session.displayName,
                        monogram: session.profile.monogram,
                        stateText: isStale ? "Cached · 12 min ago" : "Live",
                        stateTone: isStale ? .warning : .normal,
                        isStale: isStale,
                        snapshot: session.snapshot
                    )
                }
                let accents = model.sessions.map { $0.profile.accent.color }
                let panel = VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                        ClusterBlockView(model: block, accent: accents[index])
                            .padding(10)
                            .background(AppColor.groupFill, in: RoundedRectangle(cornerRadius: Radius.group, style: .continuous))
                    }
                }
                .padding(14)
                .frame(width: 548, alignment: .topLeading)
                .background(DashboardBackdrop())
                let height = blocks.reduce(28) { $0 + ClusterBlockView.height(for: $1) + 20 } + CGFloat(blocks.count - 1) * 8
                try render(panel, size: CGSize(width: 548, height: height), appearance: appearance, name: "widget-blocks-\(isStale ? "cached" : "live")-\(suffix)")
            }
        }
    }

    @Test("Render the node map's cells with and without Differentiate Without Colour")
    func renderNodeCellCues() throws {
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            let suffix = appearance == .darkAqua ? "dark" : "light"
            let rows = VStack(alignment: .leading, spacing: 12) {
                ForEach([false, true], id: \.self) { marked in
                    HStack(spacing: 16) {
                        Text(marked ? "Differentiate Without Colour" : "Colour only")
                            .font(AppFont.caption)
                            .foregroundStyle(AppColor.textSecondary)
                            .frame(width: 190, alignment: .leading)
                        ForEach(NodeCellState.allCases, id: \.self) { state in
                            VStack(spacing: 4) {
                                NodeCellView(cell: NodeCell(sampleState: state), forcesOccupancyMark: marked)
                                Text(state.title)
                                    .font(AppFont.caption)
                                    .foregroundStyle(AppColor.textSecondary)
                            }
                            .frame(width: 76)
                        }
                    }
                }
            }
            .padding(16)
            .frame(width: 720, alignment: .leading)
            .background(DashboardBackdrop())
            try render(rows, size: CGSize(width: 720, height: 130), appearance: appearance, name: "node-cells-cues-\(suffix)")
        }
    }

    @Test("Render the session bar in every state")
    func renderSessionBarStates() throws {
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        for state in PreviewModels.SessionBarState.allCases {
            for appearance in [NSAppearance.Name.darkAqua, .aqua] {
                let suffix = appearance == .darkAqua ? "dark" : "light"
                let model = PreviewModels.sessionBarModel(state)
                let bar = SessionBar(model: model)
                    .frame(width: ContentView.sidebarIdealWidth)
                    .environment(\.colorScheme, appearance == .darkAqua ? .dark : .light)
                let height = NSHostingController(rootView: bar)
                    .sizeThatFits(in: CGSize(width: ContentView.sidebarIdealWidth, height: 10_000)).height
                try render(bar, size: CGSize(width: ContentView.sidebarIdealWidth, height: ceil(height)), appearance: appearance, name: "session-bar-\(state.rawValue)-\(suffix)")
            }
        }
    }

    /// The toolbar's popovers, each drawn on its own as it opens: the
    /// cluster status (live, and after a failed refresh), the overview's
    /// status, a GPU chip's pool and the cluster's chip of every pool, and
    /// Go to… with a query.
    @Test("Render the toolbar's popovers for review")
    func renderToolbarPopovers() throws {
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        func shot<V: View>(_ view: V, width: CGFloat, name: String, appearance: NSAppearance.Name) throws {
            let scheme: ColorScheme = appearance == .darkAqua ? .dark : .light
            let framed = view
                .frame(width: width)
                .fixedSize(horizontal: false, vertical: true)
                .background(DashboardBackdrop())
                .environment(\.colorScheme, scheme)
            let height = NSHostingController(rootView: framed).sizeThatFits(in: CGSize(width: width, height: 10_000)).height
            try render(framed, size: CGSize(width: width, height: ceil(height)), appearance: appearance, name: name)
        }
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            let suffix = appearance == .darkAqua ? "dark" : "light"
            let model = makeModel()
            let calder = try #require(model.session(for: .calder))
            try shot(ClusterStatusPopover(model: model, session: calder, signInFlow: nil) {}, width: 360, name: "toolbar-status-live-\(suffix)", appearance: appearance)
            try shot(OverviewStatusPopover(model: model, signInFlow: nil) {}, width: 360, name: "toolbar-overview-status-\(suffix)", appearance: appearance)

            let fleet = calder.gpuFleet
            let mine = MyGPUs.byPool(jobs: calder.snapshot?.jobs ?? [], profile: calder.profile, pools: fleet.pools)
            if let first = fleet.pools.first {
                try shot(GPUPoolsPopover(pools: [first], mine: mine, session: calder) {}, width: 340, name: "toolbar-gpu-pool-\(suffix)", appearance: appearance)
            }
            try shot(GPUPoolsPopover(pools: fleet.pools, mine: mine, session: calder) {}, width: 340, name: "toolbar-gpu-pools-\(suffix)", appearance: appearance)

            for query in ["calder capacity", "h200", "train"] {
                try shot(GoToPanel(model: model, query: query) {}, width: 440, name: "toolbar-goto-\(query.replacingOccurrences(of: " ", with: "-"))-\(suffix)", appearance: appearance)
            }

            let failing = makeModel()
            let failingCalder = try #require(failing.session(for: .calder))
            if let snapshot = failingCalder.snapshot {
                PreviewModels.FailureState.transport.install(on: failingCalder, snapshot: snapshot)
            }
            try shot(ClusterStatusPopover(model: failing, session: failingCalder, signInFlow: nil) {}, width: 360, name: "toolbar-status-failed-\(suffix)", appearance: appearance)
        }
    }

    /// The scheduling details on Calder, with invented answers: Capacity's
    /// reservation lines and node marks, the Jobs page's Finished section
    /// and a queued job that waits for maintenance, the inspectors, the
    /// status popover; then the same places while the queries do not answer.
    @Test("Render the scheduling details for review")
    func renderSchedulingDetails() throws {
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let clusterClock = DateFormatter()
        clusterClock.locale = Locale(identifier: "en_US_POSIX")
        clusterClock.timeZone = SlurmTimestamp.clusterTimeZone
        clusterClock.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        let now = Date()
        func at(_ offset: TimeInterval) -> String { clusterClock.string(from: now.addingTimeInterval(offset)) }
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            let suffix = appearance == .darkAqua ? "dark" : "light"
            let model = makeModel()
            let calder = try #require(model.session(for: .calder))
            let snapshot = try #require(calder.snapshot)
            let nodes = snapshot.nodes.map(\.node)
            let gpuNodes = snapshot.nodes.filter { $0.gpuCount > 0 }.map(\.node)
            let reservations = [
                Reservation(name: "maint-dec", state: "INACTIVE", startTime: at(2 * 3600), endTime: at(12 * 3600),
                            nodes: nodes, nodeCount: nodes.count, flags: ["MAINT", "IGNORE_JOBS", "ALL_NODES"]),
                Reservation(name: "gpu-course", state: "ACTIVE", startTime: at(-3 * 3600), endTime: at(5 * 3600),
                            nodes: Array(gpuNodes.prefix(2)), nodeCount: min(gpuNodes.count, 2), partition: "gpu_hopper",
                            flags: ["SPEC_NODES"])
            ]
            let finished = [
                FinishedJob(jobId: "40100", name: "finetune-lora", partition: "gpu_hopper", state: "COMPLETED", exitCode: 0, signal: 0,
                            elapsed: "05:12:09", timeLimit: "2-00:00:00", startTime: at(-9 * 3600), endTime: at(-4 * 3600), nodeList: gpuNodes.first),
                FinishedJob(jobId: "40102", name: "eval|sweep", partition: "gpu_hopper", state: "FAILED", exitCode: 1, signal: 0,
                            elapsed: "00:03:41", timeLimit: "1-00:00:00", startTime: at(-3 * 3600), endTime: at(-3 * 3600 + 221), nodeList: gpuNodes.first),
                FinishedJob(jobId: "40103", name: "preprocess", partition: "cpu_turin", state: "TIMEOUT", exitCode: 0, signal: 15,
                            elapsed: "1-00:00:12", timeLimit: "1-00:00:00", startTime: at(-26 * 3600), endTime: at(-2 * 3600), nodeList: nodes.last),
                FinishedJob(jobId: "40104_7", name: "sweep", partition: "gpu_hopper", state: "OUT_OF_MEMORY", exitCode: 0, signal: 125,
                            elapsed: "00:41:02", timeLimit: "04:00:00", startTime: at(-90 * 60), endTime: at(-49 * 60), nodeList: gpuNodes.last),
                FinishedJob(jobId: "40105", name: "wrong-partition", partition: "gpu_hopper", state: "CANCELLED", stateText: "CANCELLED by 12345",
                            exitCode: 0, signal: 0, elapsed: "00:00:00", timeLimit: "1-00:00:00", endTime: at(-30 * 60))
            ]
            let pending = snapshot.jobs.filter { $0.jobState.isPending }
            let priorities = pending.map {
                JobPriority(jobId: $0.jobId, priority: 7100, age: 1200, fairShare: 4800, jobSize: 100, partition: 1000, qos: 0, nice: 0)
            }
            calder.installPreviewScheduling(SchedulingDetails(
                reservations: .answered(reservations, at: now),
                finishedJobs: .answered(finished, at: now),
                fairShare: .answered([FairShareRow(account: "arc-users", fairShare: 0.8125)], at: now),
                priorities: .answered(priorities, at: now)
            ))
            calder.dashboard.selectedTab = .capacity
            try renderDetail(model: model, session: calder, size: Self.comfortableDetail, appearance: appearance, name: "scheduling-capacity-\(suffix)")
            calder.dashboard.selectedTab = .jobs
            calder.dashboard.finishedJobsShown = true
            try renderDetail(model: model, session: calder, size: CGSize(width: 1100, height: 1000), appearance: appearance, name: "scheduling-jobs-\(suffix)")

            let width = InspectorPresentation.idealWidth
            if let job = pending.first(where: { !$0.isArrayRemainder }) ?? pending.first {
                let windows = ReservationSchedule.windows(reservations, now: now)
                let inspector = JobInspectorContent(
                    profile: calder.profile, job: job, priority: priorities.first { $0.jobId == job.jobId }, priorityAnsweredAt: now,
                    maintenance: MaintenanceConflict.conflicts(jobs: [job], windows: windows, nodes: snapshot.nodes, now: now)[job.jobId],
                    actions: Self.noJobActions, isSampling: .constant(true)
                )
                try render(inspector, size: CGSize(width: width, height: 1000), appearance: appearance, name: "scheduling-inspector-pending-\(suffix)")
            }
            let record = finished[2]
            let gone = JobInspectorContent(profile: calder.profile, job: record.asJob, isGone: true, finalRecord: record,
                                           actions: Self.noJobActions, isSampling: .constant(true))
            try render(gone, size: CGSize(width: width, height: 800), appearance: appearance, name: "scheduling-inspector-finished-\(suffix)")
            if let node = gpuNodes.first {
                try render(NodeInspector(session: calder, nodeName: node) { _ in }, size: CGSize(width: width, height: 1100),
                           appearance: appearance, name: "scheduling-node-inspector-\(suffix)")
            }
            let popover = ClusterStatusPopover(model: model, session: calder, signInFlow: nil) {}
                .frame(width: 360)
                .fixedSize(horizontal: false, vertical: true)
                .background(DashboardBackdrop())
            let height = NSHostingController(rootView: popover).sizeThatFits(in: CGSize(width: 360, height: 10_000)).height
            try render(popover, size: CGSize(width: 360, height: ceil(height)), appearance: appearance, name: "scheduling-status-popover-\(suffix)")

            // The same places while the queries do not answer.
            calder.installPreviewScheduling(SchedulingDetails(
                reservations: .unavailable, finishedJobs: .unavailable, fairShare: .unavailable, priorities: .unavailable
            ))
            calder.dashboard.selectedTab = .capacity
            try renderDetail(model: model, session: calder, size: Self.comfortableDetail, appearance: appearance, name: "scheduling-capacity-unavailable-\(suffix)")
            calder.dashboard.selectedTab = .jobs
            try renderDetail(model: model, session: calder, size: CGSize(width: 1100, height: 900), appearance: appearance, name: "scheduling-jobs-unavailable-\(suffix)")
        }
    }

    /// The shell for review, in both colour schemes, at the minimum window
    /// and at 1440 x 900: the cluster page with its toolbar and tab row,
    /// the overview, the banner for each failure kind, the session bar in
    /// each state, each empty and waiting state, and the Settings tabs.
    @Test("Render the shell for review")
    func renderShell() throws {
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let sizes: [(label: String, size: CGSize)] = [
            ("880x600", ContentView.minimumWindowSize),
            ("1440x900", CGSize(width: 1440, height: 900)),
        ]
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            let suffix = appearance == .darkAqua ? "dark" : "light"
            for (label, size) in sizes {
                func shot(_ model: AppModel, _ name: String, inspector: AnyView? = nil) throws {
                    try renderShellWindow(model, size: size, appearance: appearance, name: "shell-\(name)-\(label)-\(suffix)", inspector: inspector)
                }
                func calder(of model: AppModel) throws -> ClusterSession {
                    try #require(model.session(for: .calder))
                }

                let live = makeModel()
                live.selection = .cluster(.aire)
                try shot(live, "aire-jobs")
                live.selection = .overview
                try shot(live, "overview")

                // The overview with its first job in the inspector.
                let overviewInspected = makeModel()
                overviewInspected.selection = .overview
                if let first = OverviewDigest(sessions: overviewInspected.sessions).jobList(limit: OverviewDashboard.jobRowLimit).rows.first,
                   let session = overviewInspected.session(for: first.clusterID) {
                    overviewInspected.inspector.overviewJob = first.id
                    session.dashboard.selectJob(first.job.jobId, in: session.snapshot?.jobs ?? [])
                    try shot(overviewInspected, "overview-inspector", inspector: Self.jobInspector(session))
                }

                // The Jobs page with the inspector: a running job selected,
                // then nothing selected; and a queue with no jobs.
                let inspected = makeModel()
                inspected.selection = .cluster(.aire)
                let inspectedAIRE = try #require(inspected.session(for: .aire))
                let aireJobs = inspectedAIRE.snapshot?.jobs ?? []
                if let first = JobListSection.sections(JobListItem.items(for: aireJobs, profile: inspectedAIRE.profile)).first?.items.first {
                    inspectedAIRE.dashboard.selectJob(first.job.jobId, in: aireJobs)
                }
                try shot(inspected, "aire-jobs-inspector", inspector: Self.jobInspector(inspectedAIRE))
                inspected.inspector.isPresented = false
                inspected.selection = .cluster(.calder)
                try shot(inspected, "calder-jobs-inspector-none-selected", inspector: Self.jobInspector(try calder(of: inspected)))
                let empty = makeModel()
                let emptyCalder = try calder(of: empty)
                if let snapshot = emptyCalder.snapshot {
                    emptyCalder.installPreviewState(snapshot: PreviewModels.snapshot(snapshot, jobs: []), history: emptyCalder.history, isLoggedIn: true)
                }
                empty.selection = .cluster(.calder)
                try shot(empty, "calder-jobs-none")

                // Capacity: the map, a GPU node in the inspector, then the
                // list with the unavailable nodes open; AIRE with one
                // partition picked in "What can start now".
                let capacity = makeModel()
                capacity.selection = .cluster(.calder)
                let capacityCalder = try calder(of: capacity)
                capacityCalder.dashboard.selectedTab = .capacity
                try shot(capacity, "calder-capacity")
                if let node = capacityCalder.snapshot?.nodes.first(where: { $0.gpuCount > 0 && $0.stateInfo.isAvailable }) {
                    capacityCalder.dashboard.selectedNodeName = node.node
                    try shot(capacity, "calder-capacity-inspector", inspector: Self.nodeInspector(capacityCalder))
                }
                capacity.inspector.isPresented = false
                capacityCalder.dashboard.nodeListShown = true
                capacityCalder.dashboard.unavailableExpanded = true
                try shot(capacity, "calder-capacity-list")
                let capacityAIRE = try #require(capacity.session(for: .aire))
                capacityAIRE.dashboard.selectedTab = .capacity
                capacityAIRE.dashboard.nodeMapFilter.partition = "gpu"
                capacity.selection = .cluster(.aire)
                try shot(capacity, "aire-capacity-gpu-partition")

                // Storage: one block per space.
                let storagePage = makeModel()
                for id in [ClusterID.aire, .calder] {
                    storagePage.session(for: id)?.dashboard.selectedTab = .storage
                    storagePage.selection = .cluster(id)
                    try shot(storagePage, "\(id.rawValue)-storage")
                }

                // Terminal with tabs: two shells, a job's output and a quick
                // command, over a manager that never starts ssh (the
                // terminals stay "connecting" and draw nothing: stand-ins).
                let terminalModel = makeModel(terminals: { _ in makeTestTerminalManager() })
                terminalModel.selection = .cluster(.aire)
                let terminalAIRE = try #require(terminalModel.session(for: .aire))
                terminalAIRE.dashboard.selectedTab = .terminal
                terminalAIRE.terminals.openShell(settings: terminalAIRE.settings)
                terminalAIRE.terminals.openShell(settings: terminalAIRE.settings)
                if let job = terminalAIRE.snapshot?.jobs.first(where: { $0.jobState.occupiesNodes && !($0.stdoutPath ?? "").isEmpty }) {
                    terminalAIRE.terminals.openTail(job: job, settings: terminalAIRE.settings)
                }
                terminalAIRE.terminals.open(command: "squeue --me", title: "My jobs", settings: terminalAIRE.settings)
                try shot(terminalModel, "aire-terminal-tabs")

                // Sampling off: no usage column, the inspector says so.
                let unsampled = makeModel()
                unsampled.sampleJobUsage = false
                unsampled.selection = .cluster(.aire)
                try shot(unsampled, "aire-jobs-sampling-off")

                // A cluster that reports no GPU nodes.
                let noGPU = makeModel()
                let noGPUCalder = try calder(of: noGPU)
                if let snapshot = noGPUCalder.snapshot {
                    noGPUCalder.installPreviewState(
                        snapshot: PreviewModels.snapshot(snapshot, nodes: snapshot.nodes.filter { $0.gpuCount == 0 }),
                        history: noGPUCalder.history,
                        isLoggedIn: true
                    )
                }
                noGPU.selection = .cluster(.calder)
                try shot(noGPU, "calder-jobs-no-gpu-nodes")
                noGPUCalder.dashboard.selectedTab = .capacity
                try shot(noGPU, "calder-capacity-no-gpu-nodes")
                noGPU.selection = .overview
                try shot(noGPU, "overview-no-gpu-nodes")

                for state in PreviewModels.FailureState.allCases {
                    let model = makeModel()
                    let session = try calder(of: model)
                    let snapshot = try #require(session.snapshot)
                    state.install(on: session, snapshot: snapshot)
                    model.selection = .cluster(.calder)
                    try shot(model, "banner-\(state.rawValue)")
                }

                for state in PreviewModels.SessionBarState.allCases {
                    let model = PreviewModels.sessionBarModel(state)
                    model.selection = .cluster(.aire)
                    try shot(model, "session-bar-\(state.rawValue)")
                }

                for state in PreviewModels.SignInState.allCases {
                    let model = makeModel()
                    state.install(on: try calder(of: model))
                    model.selection = .cluster(.calder)
                    // The session bar's signing-in state comes with it.
                    try shot(model, "empty-\(state.rawValue)")
                }
                let checking = makeModel()
                try calder(of: checking).installPreviewState(snapshot: nil, isLoggedIn: false, hasCompletedFirstProbe: false)
                checking.selection = .cluster(.calder)
                try shot(checking, "empty-checking")
                let paused = makeModel()
                try calder(of: paused).installPreviewState(snapshot: nil, isLoggedIn: false, isPaused: true)
                paused.selection = .cluster(.calder)
                try shot(paused, "empty-paused")
                let off = makeModel()
                try calder(of: off).isEnabled = false
                off.selection = .cluster(.calder)
                try shot(off, "empty-off")

                let tabs = makeModel()
                tabs.selection = .cluster(.aire)
                let aire = try #require(tabs.session(for: .aire))
                aire.dashboard.selectedTab = .terminal
                try shot(tabs, "empty-no-shells")
                aire.dashboard.selectedTab = .files
                try shot(tabs, "empty-no-files")
            }

            // The Settings tabs at the window's width; the real window
            // shows the tab names as toolbar buttons above the form. The
            // Advanced rows are shown open, then put back.
            let defaults = UserDefaults.standard
            let advancedKeys = [SettingsTab.accountAdvancedKey, SettingsTab.generalAdvancedKey]
            let saved = advancedKeys.map { defaults.object(forKey: $0) }
            advancedKeys.forEach { defaults.set(true, forKey: $0) }
            defer {
                for (key, value) in zip(advancedKeys, saved) {
                    if let value {
                        defaults.set(value, forKey: key)
                    } else {
                        defaults.removeObject(forKey: key)
                    }
                }
            }
            let settingsModel = PreviewModels.sessionBarModel(.awayKeychain)
            let tabs: [(String, AnyView)] = [
                ("account", AnyView(AccountSettings(model: settingsModel))),
                ("sessions", AnyView(SessionsSettings(model: settingsModel))),
                ("notifications", AnyView(NotificationsSettings(model: settingsModel))),
                ("general", AnyView(GeneralSettings(model: settingsModel))),
            ]
            for (name, view) in tabs {
                let content = view
                    .frame(width: SettingsView.width)
                    .fixedSize(horizontal: false, vertical: true)
                    .environment(\.colorScheme, appearance == .darkAqua ? .dark : .light)
                let height = NSHostingController(rootView: content)
                    .sizeThatFits(in: CGSize(width: SettingsView.width, height: 10_000)).height
                try render(content, size: CGSize(width: SettingsView.width, height: min(max(ceil(height), 200), 900)), appearance: appearance, name: "settings-\(name)-\(suffix)")
            }
        }
    }

    @Test("Render the sign-in sheet: empty, and after a rejected password")
    func renderSignInSheet() throws {
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            let suffix = appearance == .darkAqua ? "dark" : "light"
            let cases: [(name: String, username: String, reason: SignInSheetReason)] = [
                ("empty", "", .noUsername),
                ("rejected", "user1", .refused("AIRE rejected the password. Check it and sign in again.")),
            ]
            for item in cases {
                let model = makeModel()
                model.username = item.username
                for session in model.sessions {
                    session.installPreviewState(snapshot: session.snapshot, isLoggedIn: false, statusMessage: "Not signed in")
                }
                let sheet = SignInSheet(
                    model: model,
                    request: SignInSheetRequest(action: .signIn(nil), reason: item.reason),
                    onCancel: {},
                    onConnect: {}
                )
                .environment(\.colorScheme, appearance == .darkAqua ? .dark : .light)
                let height = NSHostingController(rootView: sheet)
                    .sizeThatFits(in: CGSize(width: SignInSheet.width, height: 10_000)).height
                try render(sheet, size: CGSize(width: SignInSheet.width, height: ceil(height)), appearance: appearance, name: "sign-in-sheet-\(item.name)-\(suffix)")
            }
        }
    }

    @Test("Render the Files tab over a fake remote")
    func renderFiles() async throws {
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            let suffix = appearance == .darkAqua ? "dark" : "light"
            try await renderFilesTab(appearance: appearance, name: "aire-files-fake-\(suffix)")
            // The window at both sizes over the same invented listing: two
            // rows selected, and a message in the bottom strip.
            for (label, size) in [("880x600", ContentView.minimumWindowSize), ("1440x900", CGSize(width: 1440, height: 900))] {
                let model = try await filesWindowModel()
                try renderShellWindow(model, size: size, appearance: appearance, name: "shell-aire-files-\(label)-\(suffix)")
            }
        }
    }

    /// AIRE's Files tab over `PreviewModels.filesListing` (invented names),
    /// home open, two rows selected, a message in the strip.
    private func filesWindowModel() async throws -> AppModel {
        let files = FileBrowserModel(service: RemoteFileService(runner: Self.fakeFilesRunner(home: "/users/abcd1234")))
        files.activity.downloadsDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hpc-preview-downloads-\(UUID().uuidString)")
        let model = makeModel(files: { $0 == .aire ? files : nil })
        let session = try #require(model.session(for: .aire))
        model.selection = .cluster(.aire)
        session.dashboard.selectedTab = .files
        files.attach(session: session)
        files.openHome()
        let deadline = Date().addingTimeInterval(5)
        while files.listing == nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(files.listing != nil, "the fake listing never arrived: \(files.banner?.message ?? "no banner")")
        files.selection = Set(files.visibleEntries.filter { $0.name.hasPrefix("slurm-") }.map(\.id))
        files.showInfo("Copied the AIRE path /users/abcd1234/results.csv to the clipboard", persistent: true)
        return model
    }

    nonisolated static func fakeFilesRunner(home: String) -> FakeRemoteRunner {
        FakeRemoteRunner { script, arguments, _ in
            switch script {
            case "roots":
                return ok(["home": home, "roots": [home, "/mnt/scratch/abcd1234"]])
            case "listing":
                return ok(PreviewModels.filesListing(arguments.first ?? home))
            default:
                return ProcessResult(stdout: "", stderr: "not available in previews", exitCode: 1)
            }
        }
    }

    // MARK: Fixtures

    /// Real data from HPC_PREVIEW_DATA where present, fixtures otherwise.
    /// Fixtures are re-stamped to "just now", so headers read "updated just
    /// now" and the charts' window (relative to the clock) holds their
    /// history instead of showing only "no points" captions.
    private func makeModel(
        files: (ClusterID) -> FileBrowserModel? = { _ in nil },
        terminals: (ClusterID) -> TerminalManager? = { _ in nil }
    ) -> AppModel {
        let now = Date().addingTimeInterval(-20)
        return PreviewModels.model(snapshot: { id in
            loadSnapshot(id) ?? CoreFixtures.snapshot(for: id).map { PreviewModels.restamped($0, at: now) }
        }, files: files, terminals: terminals) { session, snapshot in
            let history = loadHistory(session.id)
            session.installPreviewState(
                snapshot: snapshot,
                history: history.isEmpty ? snapshot.map { PreviewModels.history(from: $0) } ?? [] : history,
                isLoggedIn: snapshot != nil,
                statusMessage: snapshot == nil ? "Not signed in to \(session.displayName)" : "Last refresh 11:30:00"
            )
        }
    }

    private func loadSnapshot(_ id: ClusterID) -> ClusterSnapshot? {
        guard let dataDirectory,
              let data = try? Data(contentsOf: URL(fileURLWithPath: "\(dataDirectory)/\(id.rawValue)/latest_snapshot.json")) else {
            return nil
        }
        return try? JSONDecoder().decode(ClusterSnapshot.self, from: data)
    }

    /// The app's history log (one TrendPoint per line), or the legacy JSON
    /// array a cache from an older build may still hold.
    private func loadHistory(_ id: ClusterID) -> [TrendPoint] {
        guard let dataDirectory else {
            return []
        }
        let decoder = JSONDecoder()
        let directory = "\(dataDirectory)/\(id.rawValue)"
        if let log = try? String(contentsOfFile: "\(directory)/snapshot_history.jsonl", encoding: .utf8) {
            return log.split(separator: "\n").compactMap { line in
                try? decoder.decode(TrendPoint.self, from: Data(line.utf8))
            }
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: "\(directory)/snapshot_history.json")) else {
            return []
        }
        return (try? decoder.decode([TrendPoint].self, from: data)) ?? []
    }

    // MARK: Rendering

    /// Each failure kind's strip on its own, Details open.
    private func renderStrips(appearance: NSAppearance.Name, suffix: String) throws {
        for state in PreviewModels.FailureState.allCases {
            guard let content = ClusterStatusContent.make(state.input(clusterName: "Calder")) else {
                continue
            }
            try render(
                StatusStripView(content: content, clusterName: "Calder", initiallyExpanded: true)
                    .padding(16)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .background(DashboardBackdrop()),
                size: CGSize(width: 760, height: 260),
                appearance: appearance,
                name: "strip-\(state.rawValue)-details-\(suffix)"
            )
        }
    }

    /// One cluster's dashboard on its own, as the detail column shows it.
    /// Avoids the full window's blank sidebar column and its occasional
    /// dropped header row (both layer-render artefacts).
    private func renderDetail(model: AppModel, session: ClusterSession, size: CGSize, appearance: NSAppearance.Name, name: String) throws {
        model.selection = .cluster(session.id)
        try render(
            ClusterDashboardView(model: model, session: session).background(DashboardBackdrop()),
            size: size,
            appearance: appearance,
            name: name
        )
    }

    /// The Files tab driven by a fake remote runner: a home folder with
    /// folders and files, and a capped listing so the footer shows. Nothing
    /// runs: the fake answers every script, and downloads go to a
    /// throwaway directory.
    private func renderFilesTab(appearance: NSAppearance.Name, name: String) async throws {
        let home = "/users/abcd1234"
        let runner = FakeRemoteRunner { script, arguments, _ in
            switch script {
            case "roots":
                return ok(["home": home, "roots": [home, "/mnt/scratch/abcd1234"]])
            case "listing":
                return ok(PreviewModels.filesListing(arguments.first ?? home))
            default:
                return ProcessResult(stdout: "", stderr: "not available in previews", exitCode: 1)
            }
        }
        let model = makeModel()
        let session = try #require(model.session(for: .aire))
        let files = FileBrowserModel(service: RemoteFileService(runner: runner))
        files.activity.downloadsDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hpc-preview-downloads-\(UUID().uuidString)")
        files.attach(session: session)
        files.openHome()
        // Yield the main actor (spinning the run loop would not): the
        // model's tasks run on it.
        let deadline = Date().addingTimeInterval(5)
        while files.listing == nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(files.listing != nil, "the fake listing never arrived: \(files.banner?.message ?? "no banner")")
        try render(
            FilesDashboard(session: session, files: files, showNewFolderSheet: .constant(false), showUploadImporter: .constant(false))
                .padding(18)
                .background(DashboardBackdrop()),
            size: Self.comfortableDetail,
            appearance: appearance,
            name: name
        )
    }

    /// The real window, as `DashboardWindowPresenter` builds it: titled,
    /// with the unified toolbar the pages bridge into it, drawn with
    /// `cacheDisplay` of its frame view so the toolbar, title and subtitle
    /// show. The sidebar column is drawn on its own and put in place: the
    /// offscreen renderer cannot draw the sidebar material, so its
    /// background is a flat stand-in, and a selected row's highlight (a
    /// material too) comes out dark.
    /// The inspector a cluster's Jobs page shows, for `renderShellWindow`.
    static func jobInspector(_ session: ClusterSession) -> AnyView {
        AnyView(JobInspector(
            session: session,
            dashboard: session.dashboard,
            jobID: session.dashboard.selectedJobID,
            actions: noJobActions,
            isSampling: .constant(true)
        ))
    }

    /// The inspector the Capacity page shows, for `renderShellWindow`.
    static func nodeInspector(_ session: ClusterSession) -> AnyView {
        AnyView(NodeInspector(session: session, nodeName: session.dashboard.selectedNodeName, onOpenJob: { _ in }))
    }

    /// The real window. With `inspector`, the inspector is opened once the
    /// window is laid out, as the app opens it (so a narrow window grows to
    /// fit), and `inspector` is drawn in its column: like the sidebar, the
    /// column's material cannot be captured offscreen.
    private func renderShellWindow(_ model: AppModel, size: CGSize, appearance: NSAppearance.Name, name: String, inspector: AnyView? = nil) throws {
        // HPC_RENDER_ONLY=<part of a name> renders just those shots.
        if let only = ProcessInfo.processInfo.environment["HPC_RENDER_ONLY"], !name.contains(only) {
            return
        }
        let settle = ProcessInfo.processInfo.environment["HPC_RENDER_SETTLE"].flatMap(TimeInterval.init) ?? 1.0
        _ = NSApplication.shared
        let controller = NSHostingController(rootView: ContentView(model: model))
        controller.sceneBridgingOptions = [.toolbars, .title]
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.toolbarStyle = .unified
        window.title = "Leeds HPC Monitor"
        window.appearance = NSAppearance(named: appearance)
        window.contentViewController = controller
        window.setContentSize(size)
        window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
        window.orderFrontRegardless()
        defer { window.tearDownForTests() }
        RunLoop.main.run(until: Date().addingTimeInterval(settle))
        if inspector != nil {
            // Offscreen the column's animation never runs: open it without.
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                model.inspector.isPresented = true
            }
            RunLoop.main.run(until: Date().addingTimeInterval(settle))
        }
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        let frameView = try #require(window.contentView?.superview)
        frameView.layoutSubtreeIfNeeded()
        let bounds = frameView.bounds
        let windowRep = try #require(frameView.bitmapImageRepForCachingDisplay(in: bounds))
        frameView.cacheDisplay(in: bounds, to: windowRep)

        let sidebarWidth = Self.sidebarColumnWidth(in: frameView) ?? ContentView.sidebarIdealWidth
        let sidebarSize = CGSize(width: sidebarWidth, height: bounds.height - ContentView.toolbarHeight)
        let hosted = LayoutHost.host(
            AppSidebar(model: model).environment(\.colorScheme, appearance == .darkAqua ? .dark : .light),
            size: sidebarSize,
            appearance: appearance,
            settle: 0.5
        )
        defer { hosted.window.orderOut(nil) }
        let sidebarLayer = try #require(hosted.view.layer)

        // The inspector column, drawn the same way.
        var inspectorPaste: (frame: NSRect, layer: CALayer, window: NSWindow)?
        if let inspector, let column = Self.inspectorColumnFrame(in: frameView) {
            let inspectorSize = CGSize(width: column.width, height: bounds.height - ContentView.toolbarHeight)
            let hostedInspector = LayoutHost.host(
                inspector.environment(\.colorScheme, appearance == .darkAqua ? .dark : .light),
                size: inspectorSize,
                appearance: appearance,
                settle: 0.8
            )
            inspectorPaste = (NSRect(x: column.minX, y: 0, width: column.width, height: inspectorSize.height), try #require(hostedInspector.view.layer), hostedInspector.window)
        }
        defer { inspectorPaste?.window.orderOut(nil) }

        let scale: CGFloat = 2
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * scale), pixelsHigh: Int(bounds.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let context = try #require(NSGraphicsContext(bitmapImageRep: rep))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance {
            let cg = context.cgContext
            cg.scaleBy(x: scale, y: scale)
            windowRep.draw(in: NSRect(origin: .zero, size: bounds.size))
            // The sidebar column, top to bottom, with the window's buttons.
            NSColor(white: appearance == .darkAqua ? 0.155 : 0.925, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: sidebarWidth, height: bounds.height).fill()
            let lights = [
                NSColor(red: 1, green: 0.37, blue: 0.34, alpha: 1),
                NSColor(red: 1, green: 0.74, blue: 0.18, alpha: 1),
                NSColor(red: 0.16, green: 0.79, blue: 0.25, alpha: 1),
            ]
            for (index, color) in lights.enumerated() {
                color.setFill()
                NSBezierPath(ovalIn: NSRect(x: 14 + CGFloat(index) * 20, y: bounds.height - ContentView.toolbarHeight / 2 - 6, width: 12, height: 12)).fill()
            }
            cg.saveGState()
            cg.translateBy(x: 0, y: sidebarSize.height)
            cg.scaleBy(x: 1, y: -1)
            sidebarLayer.render(in: cg)
            cg.restoreGState()
            NSColor.separatorColor.setFill()
            NSRect(x: sidebarWidth, y: 0, width: 1, height: bounds.height).fill()
            if let inspectorPaste {
                NSColor.windowBackgroundColor.setFill()
                inspectorPaste.frame.fill()
                cg.saveGState()
                cg.translateBy(x: inspectorPaste.frame.minX, y: inspectorPaste.frame.height)
                cg.scaleBy(x: 1, y: -1)
                inspectorPaste.layer.render(in: cg)
                cg.restoreGState()
                NSColor.separatorColor.setFill()
                NSRect(x: inspectorPaste.frame.minX, y: 0, width: 1, height: inspectorPaste.frame.height).fill()
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        let png = try #require(rep.representation(using: .png, properties: [:]))
        try png.write(to: outputDirectory.appendingPathComponent("\(name).png"))
    }

    /// The inspector column in the window's coordinates: the second pane of
    /// the split view nested in the detail column, when it shows.
    private static func inspectorColumnFrame(in frameView: NSView) -> NSRect? {
        func find(_ view: NSView, insideSplit: Bool) -> NSRect? {
            if let split = view as? NSSplitView, split.isVertical {
                if insideSplit, split.arrangedSubviews.count == 2,
                   let pane = split.arrangedSubviews.last, !pane.isHidden, pane.frame.width > 0 {
                    return split.convert(pane.frame, to: frameView)
                }
                for subview in split.subviews {
                    if let found = find(subview, insideSplit: true) {
                        return found
                    }
                }
                return nil
            }
            for subview in view.subviews {
                if let found = find(subview, insideSplit: insideSplit) {
                    return found
                }
            }
            return nil
        }
        return find(frameView, insideSplit: false)
    }

    /// The split view's sidebar column, as laid out in the window: where
    /// its first divider sits.
    private static func sidebarColumnWidth(in view: NSView) -> CGFloat? {
        if let split = view as? NSSplitView, split.isVertical, split.arrangedSubviews.count > 1 {
            return split.arrangedSubviews[0].frame.width
        }
        for subview in view.subviews {
            if let width = sidebarColumnWidth(in: subview) {
                return width
            }
        }
        return nil
    }

    /// Hosts `view` in a borderless window parked off-screen, lets SwiftUI
    /// and AppKit lay out for a moment, then renders the layer tree.
    private func render<V: View>(_ view: V, size: CGSize, appearance: NSAppearance.Name, name: String) throws {
        let hosted = LayoutHost.host(view, size: size, appearance: appearance, settle: 1.2)
        defer { hosted.window.orderOut(nil) }
        let host = hosted.view

        let scale: CGFloat = 2
        let width = Int(size.width * scale)
        let height = Int(size.height * scale)
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let context = try #require(NSGraphicsContext(bitmapImageRep: rep))
        NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance {
            context.cgContext.setFillColor(NSColor.windowBackgroundColor.cgColor)
        }
        context.cgContext.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.cgContext.scaleBy(x: scale, y: scale)
        context.cgContext.translateBy(x: 0, y: size.height)
        context.cgContext.scaleBy(x: 1, y: -1)
        try #require(host.layer).render(in: context.cgContext)

        let png = try #require(rep.representation(using: .png, properties: [:]))
        try png.write(to: outputDirectory.appendingPathComponent("\(name).png"))
    }
}

// MARK: - Preview models

/// Coordinators wired to preview sessions: no preferences or Keychain
/// access, no notification prompt, no refresh timers, no SSH.
@MainActor
enum PreviewModels {
    /// `snapshot` with other jobs or nodes.
    static func snapshot(_ snapshot: ClusterSnapshot, jobs: [Job]? = nil, nodes: [NodeSummary]? = nil) -> ClusterSnapshot {
        ClusterSnapshot(
            schemaVersion: snapshot.schemaVersion, collectedAt: snapshot.collectedAt, startedAt: snapshot.startedAt,
            durationMs: snapshot.durationMs, timings: snapshot.timings, storageSkipped: snapshot.storageSkipped,
            cluster: snapshot.cluster, remote: snapshot.remote, jobs: jobs ?? snapshot.jobs, partitions: snapshot.partitions,
            nodes: nodes ?? snapshot.nodes, storage: snapshot.storage, errors: snapshot.errors, warnings: snapshot.warnings,
            jobUsage: snapshot.jobUsage
        )
    }

    /// A model whose clusters start from the given snapshots; `configure`
    /// installs each session's state.
    static func model(
        snapshot: (ClusterID) -> ClusterSnapshot?,
        files: (ClusterID) -> FileBrowserModel? = { _ in nil },
        terminals: (ClusterID) -> TerminalManager? = { _ in nil },
        configure: (ClusterSession, ClusterSnapshot?) -> Void
    ) -> AppModel {
        let sessions = ClusterCatalog.all.map { profile in
            ClusterSession(
                profile: profile,
                isEnabled: true,
                hostname: nil,
                terminals: terminals(profile.id) ?? TerminalManager(),
                files: files(profile.id) ?? FileBrowserModel()
            )
        }
        let model = AppModel(
            previewSessions: sessions,
            projectRoot: FileManager.default.temporaryDirectory
                .appendingPathComponent("hpc-preview-root-\(UUID().uuidString)").path
        )
        for session in sessions {
            configure(session, snapshot(session.id))
        }
        return model
    }

    /// The session bar's states for layout checks and renders: the
    /// automatic sign-in settings, and what the drop rows and notes say.
    enum SessionBarState: String, CaseIterable, Sendable {
        case off
        case presentDropped
        case awayQuietHours
        case awayUnanswered
        case awayDeclined
        case awayThreeUnanswered
        case awayKeychain
        case awayNoQuietHours
        case awayRashBothDropped
    }

    static func sessionBarModel(_ state: SessionBarState) -> AppModel {
        let now = Date()
        let dropped: [ClusterID] = state == .awayRashBothDropped ? [.aire, .calder] : (state == .off ? [] : [.calder])
        let model = fixtureModel { session, snapshot in
            session.installPreviewState(snapshot: snapshot, isLoggedIn: !dropped.contains(session.id), statusMessage: "Last refresh 11:49:50")
        }
        model.connectionRoute = state == .awayRashBothDropped ? .rashJump : .directVPN
        var sessions = [
            SharedSessionStatus(name: "aire", displayName: "AIRE", socketPath: "/tmp/aire.sock", stableLinkPath: "/tmp/aire.sock", since: now.addingTimeInterval(-10 * 3600 - 49 * 60))
        ]
        if state == .awayRashBothDropped {
            sessions = [SharedSessionStatus(name: "rash", displayName: "rash", socketPath: "/tmp/jump.sock", stableLinkPath: "/tmp/rash.sock", since: now.addingTimeInterval(-23 * 3600 - 300))]
        }
        let report = SessionSharingReport(
            sessions: sessions,
            aliases: [SharedAliasStatus(alias: "aire", sessionName: "aire", state: .linked)],
            isSharing: true
        )
        var drops: [ClusterID: SessionDrop] = [:]
        for id in dropped {
            drops[id] = SessionDrop(at: now.addingTimeInterval(-600), lasted: 11 * 3600 + 52 * 60)
        }
        model.installPreviewSharing(report, drops: drops, dropped: dropped, hasSavedPassword: true)
        switch state {
        case .off:
            model.reconnectAutomatically = false
        case .presentDropped:
            break
        default:
            model.reconnectWhileAway = true
        }
        // Quiet hours around now, so the row says when they end.
        let minute = QuietHours.minuteOfDay(now, calendar: .current)
        if state == .awayQuietHours {
            model.quietHours = QuietHours(isEnabled: true, start: minute - 60, end: minute + 7 * 60)
        } else if state == .awayNoQuietHours {
            model.quietHours = QuietHours(isEnabled: false, start: 0, end: 8 * 60)
        } else {
            // Clear of now, so the other states show their own wording.
            model.quietHours = QuietHours(isEnabled: true, start: minute + 120, end: minute + 120 + 8 * 60)
        }
        var policy = AutoReconnectPolicy()
        for id in dropped {
            policy.sessionDropped(id, at: now.addingTimeInterval(-600))
        }
        func push(_ duo: DuoPush, at date: Date) {
            guard let id = dropped.first else {
                return
            }
            policy.attemptStarted(id, at: date)
            policy.record(.duoNotApproved, for: id, automatic: true, at: date, duo: duo, mode: .alsoWhileAway)
        }
        switch state {
        case .awayUnanswered:
            push(.unanswered, at: now.addingTimeInterval(-120))
        case .awayDeclined:
            push(.declined, at: now.addingTimeInterval(-120))
        case .awayThreeUnanswered, .awayRashBothDropped:
            push(.unanswered, at: now.addingTimeInterval(-7200))
            push(.unanswered, at: now.addingTimeInterval(-3600))
            push(.unanswered, at: now.addingTimeInterval(-120))
        case .awayKeychain:
            model.installPreviewKeychainNeedsUser(true)
        default:
            break
        }
        if state != .off {
            model.installAutoReconnectPolicy(policy)
        }
        return model
    }

    /// A model built from the checked-in fixtures (AIRE plus multi-model
    /// Calder), so layout assertions never depend on whatever is cached on
    /// the machine running the tests.
    static func fixtureModel(configure: (ClusterSession, ClusterSnapshot) -> Void) -> AppModel {
        model(snapshot: { CoreFixtures.snapshot(for: $0) }) { session, snapshot in
            guard let snapshot else {
                preconditionFailure("no fixture snapshot for \(session.id)")
            }
            configure(session, snapshot)
        }
    }

    /// An hour of one-minute trend points ending at the snapshot, with a
    /// queue that builds up to the snapshot's so the charts have shape.
    static func history(from snapshot: ClusterSnapshot, points: Int = 60) -> [TrendPoint] {
        let end = SlurmTimestamp.parse(snapshot.collectedAt) ?? Date(timeIntervalSince1970: 1_791_892_185)
        let formatter = ISO8601DateFormatter()
        return (0..<points).map { index in
            let minutesBefore = points - 1 - index
            let jobs = Array(snapshot.jobs.prefix(snapshot.jobs.count - minutesBefore * snapshot.jobs.count / points))
            let point = ClusterSnapshot(
                collectedAt: formatter.string(from: end.addingTimeInterval(TimeInterval(-60 * minutesBefore))),
                cluster: snapshot.cluster,
                remote: snapshot.remote,
                jobs: jobs,
                partitions: snapshot.partitions,
                nodes: snapshot.nodes,
                storage: snapshot.storage
            )
            return TrendPoint(snapshot: point)
        }
    }

    /// `snapshot` as it arrives when the collector's `scontrol show node`
    /// section failed: every node without GPU allocation figures (and the
    /// other node-detail fields), so all GPU allocation is unknown.
    static func withoutNodeDetails(_ snapshot: ClusterSnapshot) -> ClusterSnapshot {
        let nodes = snapshot.nodes.map { node in
            NodeSummary(
                node: node.node,
                partitions: node.partitions,
                state: node.state,
                cpuAllocated: node.cpuAllocated,
                cpuIdle: node.cpuIdle,
                cpuOther: node.cpuOther,
                cpuTotal: node.cpuTotal,
                memoryMB: node.memoryMB,
                gres: node.gres,
                features: node.features,
                reason: node.reason
            )
        }
        return ClusterSnapshot(
            schemaVersion: snapshot.schemaVersion,
            collectedAt: snapshot.collectedAt,
            startedAt: snapshot.startedAt,
            durationMs: snapshot.durationMs,
            timings: snapshot.timings,
            storageSkipped: snapshot.storageSkipped,
            cluster: snapshot.cluster,
            remote: snapshot.remote,
            jobs: snapshot.jobs,
            partitions: snapshot.partitions,
            nodes: nodes,
            storage: snapshot.storage,
            errors: snapshot.errors,
            warnings: snapshot.warnings + ["Section 'node_details' failed: scontrol: error: Socket timed out on send/recv operation"]
        )
    }

    /// Live, with node details missing from the current snapshot and from
    /// the last quarter of the history, so the GPU charts end in a gap.
    static func installUnknownGPUAllocation(on session: ClusterSession, snapshot: ClusterSnapshot) {
        let stripped = withoutNodeDetails(snapshot)
        let known = history(from: snapshot)
        let unknown = history(from: stripped)
        let split = known.count * 3 / 4
        session.installPreviewState(
            snapshot: stripped,
            history: Array(known.prefix(split)) + Array(unknown.suffix(unknown.count - split)),
            isLoggedIn: true,
            statusMessage: "Last refresh 11:49:50"
        )
    }

    /// The confirmations the route picker, Disconnect and Reconnect show,
    /// with terminals and transfers running.
    static var sampleConfirmations: [(String, SessionActionConfirmation)] {
        let aire = SessionWork(clusterID: .aire, clusterName: "AIRE", isLive: true, runningTerminals: 2, activeTransfers: 1)
        let calder = SessionWork(clusterID: .calder, clusterName: "Calder", isLive: true)
        return [
            ("route", SessionActionConfirmation(kind: .changeRoute(.rashJump), work: [aire, calder], usesJumpHost: true)),
            ("disconnect-transfer", SessionActionConfirmation(
                kind: .disconnect,
                work: [SessionWork(clusterID: .aire, clusterName: "AIRE", isLive: true, activeTransfers: 1)],
                usesJumpHost: false
            )),
            ("reconnect", SessionActionConfirmation(kind: .reconnect, work: [aire, calder], usesJumpHost: false))
        ]
    }

    /// `snapshot` with `collectedAt` moved to `date`; everything else kept.
    static func restamped(_ snapshot: ClusterSnapshot, at date: Date) -> ClusterSnapshot {
        ClusterSnapshot(
            schemaVersion: snapshot.schemaVersion,
            collectedAt: ISO8601DateFormatter().string(from: date),
            startedAt: snapshot.startedAt,
            durationMs: snapshot.durationMs,
            timings: snapshot.timings,
            storageSkipped: snapshot.storageSkipped,
            cluster: snapshot.cluster,
            remote: snapshot.remote,
            jobs: snapshot.jobs,
            partitions: snapshot.partitions,
            nodes: snapshot.nodes,
            storage: snapshot.storage,
            errors: snapshot.errors,
            warnings: snapshot.warnings
        )
    }

    /// A listing payload for the Files render: folders first in the data,
    /// files with sizes and ages, capped so the "showing N of M" footer
    /// appears.
    nonisolated static func filesListing(_ path: String) -> [String: Any] {
        let now = Date().timeIntervalSince1970
        let folders = ["checkpoints", "datasets", "envs", "logs", "notebooks", "src"]
        let files: [(String, Int)] = [
            ("README.md", 4_812), ("environment.yml", 1_204), ("finetune.sbatch", 2_390),
            ("slurm-8248307_0.out", 18_734_112), ("slurm-8248307_1.out", 17_002_441),
            ("results.csv", 7_340_032), ("model.ckpt", 3_221_225_472)
        ]
        var entries: [[String: Any]] = folders.enumerated().map { index, name in
            ["name": name, "kind": "directory", "size": 4096, "mtime": now - Double(index) * 7_200 - 120, "owner": "abcd1234", "mode": "rwxr-xr-x", "lossy": false]
        }
        entries += files.enumerated().map { index, file in
            ["name": file.0, "kind": "file", "size": file.1, "mtime": now - Double(index) * 5_400 - 600, "owner": "abcd1234", "mode": "rw-r--r--", "lossy": false]
        }
        return [
            "requested": path,
            "resolved": path,
            "truncated": true,
            "total": 2_413,
            "matched": entries.count,
            "filter": "",
            "entries": entries
        ]
    }

    /// The three refresh failure kinds, as the status strip shows them.
    enum FailureState: String, CaseIterable, Sendable {
        /// Local setup: the collector script is missing. Session live.
        case configuration
        /// Slurm failing over a live session.
        case clusterSide
        /// The connection is gone; showing the cached snapshot.
        case transport

        func failure(clusterName: String) -> RefreshFailure {
            let date = Date(timeIntervalSince1970: 1_791_892_185)
            switch self {
            case .configuration:
                return RefreshFailure(
                    kind: .configuration,
                    message: "Collector script missing at ~/hpc-monitor/scripts/hpc_snapshot.py",
                    detail: "python3: can't open file '/Users/me/hpc-monitor/scripts/hpc_snapshot.py': [Errno 2] No such file or directory",
                    consecutiveCount: 3,
                    date: date
                )
            case .clusterSide:
                return RefreshFailure(
                    kind: .clusterSide,
                    message: "Slurm error on \(clusterName): Section 'jobs' failed with exit 1",
                    detail: "squeue: error: slurm_load_jobs error: Socket timed out on send/recv operation\nSection 'jobs' failed with exit 1",
                    consecutiveCount: 2,
                    date: date
                )
            case .transport:
                return RefreshFailure(
                    kind: .transport,
                    message: "\(clusterName) did not answer: the connection timed out",
                    detail: "ssh: connect to host \(clusterName.lowercased())-login.leeds.ac.uk port 22: Operation timed out\nmux_client_request_session: read from master failed: Broken pipe",
                    consecutiveCount: 4,
                    date: date
                )
            }
        }

        /// Still signed in for setup and Slurm problems; logged out (stale,
        /// Connect offered) after repeated transport failures.
        var isLoggedIn: Bool {
            self != .transport
        }

        @MainActor
        func install(on session: ClusterSession, snapshot: ClusterSnapshot) {
            session.installPreviewState(
                snapshot: snapshot,
                history: PreviewModels.history(from: snapshot),
                isLoggedIn: isLoggedIn,
                statusMessage: isLoggedIn ? "Retrying every 40s" : "Cached snapshot offline • retrying every 80s",
                lastRefreshFailure: failure(clusterName: session.displayName)
            )
        }

        /// The strip's input for this state without a session.
        func input(clusterName: String) -> ClusterStatusInput {
            ClusterStatusInput(
                displayName: clusterName,
                phase: isLoggedIn ? .live : .stale,
                presentationDetail: "",
                primaryAction: isLoggedIn ? nil : .connect,
                statusMessage: "Retrying",
                failure: failure(clusterName: clusterName),
                refreshIntervalText: "40s"
            )
        }
    }

    /// Cluster screens shown before the first snapshot.
    enum SignInState: String, CaseIterable, Sendable {
        case notConnected
        case signingIn
        case loadingFirstSnapshot
        case failed
        /// Not connected, and the startup probe failed for a reason no
        /// sign-in can fix (the empty state shows it).
        case setupProblem

        @MainActor
        func install(on session: ClusterSession) {
            let name = session.displayName
            switch self {
            case .notConnected:
                session.installPreviewState(snapshot: nil, isLoggedIn: false, statusMessage: "Not signed in to \(name)")
            case .signingIn:
                session.installPreviewState(
                    snapshot: nil, isLoggedIn: false, isLoggingIn: true,
                    loginProgress: "waiting for Duo approval on your phone (\(name))"
                )
            case .loadingFirstSnapshot:
                session.installPreviewState(snapshot: nil, isLoggedIn: true, statusMessage: "Connected to \(name.lowercased())-login-2")
            case .failed:
                session.installPreviewState(
                    snapshot: nil, isLoggedIn: false,
                    statusMessage: "Not signed in to \(name)",
                    errorMessage: "\(name) rejected the password or the Duo approval timed out. Check the password saved in Settings, then use Connect to try again."
                )
            case .setupProblem:
                session.installPreviewState(
                    snapshot: nil, isLoggedIn: false,
                    statusMessage: "Not signed in to \(name)",
                    lastRefreshFailure: FailureState.configuration.failure(clusterName: name)
                )
            }
        }
    }

    /// Overview situations: both clusters live, or one live and one signing in.
    enum OverviewState: String, CaseIterable, Sendable {
        case allLive
        case calderSigningIn
        case calderNotConnected

        @MainActor
        func install(on session: ClusterSession, snapshot: ClusterSnapshot) {
            switch (self, session.id) {
            case (.calderSigningIn, .calder):
                SignInState.signingIn.install(on: session)
            case (.calderNotConnected, .calder):
                SignInState.notConnected.install(on: session)
            default:
                session.installPreviewState(
                    snapshot: snapshot,
                    history: PreviewModels.history(from: snapshot),
                    isLoggedIn: true,
                    statusMessage: "Last refresh 11:49:50"
                )
            }
        }
    }
}

// MARK: - Hosting and measuring

/// What a view needs at a given width.
struct LayoutMeasurement {
    let width: CGFloat
    /// The width SwiftUI asks for when offered `width`; more is overflow.
    let requiredWidth: CGFloat
    /// AppKit-backed pieces (scroll views, controls) laid out outside the
    /// column, with their horizontal extent.
    let escapedViews: [String]

    var fits: Bool {
        requiredWidth <= width + 0.5 && escapedViews.isEmpty
    }

    var problem: String {
        var parts: [String] = []
        if requiredWidth > width + 0.5 {
            parts.append("needs \(Int(requiredWidth.rounded(.up))) pt but the detail column at the minimum window size is \(Int(width)) pt")
        }
        if !escapedViews.isEmpty {
            parts.append("laid out past the column edge: " + escapedViews.joined(separator: ", "))
        }
        return parts.isEmpty ? "fits" : parts.joined(separator: "; ")
    }
}

enum LayoutHost {
    /// Hosting AppKit views needs a window server connection: present in a
    /// logged-in session (and on CI's macOS runners), absent over plain ssh.
    static var windowServerAvailable: Bool {
        CGSessionCopyCurrentDictionary() != nil
    }

    /// Hosts `view` in a borderless window parked off-screen and lets
    /// SwiftUI and AppKit settle for `settle` seconds.
    @MainActor
    static func host<V: View>(
        _ view: V,
        size: CGSize,
        appearance: NSAppearance.Name = .darkAqua,
        settle: TimeInterval
    ) -> (window: NSWindow, view: NSHostingView<some View>) {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
        window.orderFrontRegardless()
        host.wantsLayer = true
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(settle))
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }

    /// Measures `view` two ways: the width SwiftUI requests when offered
    /// `width` (an overflowing header or segmented control raises it, even
    /// inside the dashboards' vertical ScrollView), and, hosted at exactly
    /// `width`, whether any AppKit-backed scroll view or control ends up
    /// outside the column.
    @MainActor
    static func measure<V: View>(_ view: V, width: CGFloat, height: CGFloat) -> LayoutMeasurement {
        _ = NSApplication.shared
        let controller = NSHostingController(rootView: view)
        let required = controller.sizeThatFits(in: CGSize(width: width, height: 10_000)).width

        let hosted = host(view, size: CGSize(width: width, height: height), settle: 0.15)
        defer { hosted.window.orderOut(nil) }
        var escaped: [String] = []
        collectEscapedViews(in: hosted.view, root: hosted.view, width: width, into: &escaped)
        return LayoutMeasurement(width: width, requiredWidth: required, escapedViews: escaped)
    }

    /// Scroll views and controls outside [0, width]. Content inside a scroll
    /// view's document is skipped: being scrolled out of view is its job.
    @MainActor
    private static func collectEscapedViews(in view: NSView, root: NSView, width: CGFloat, into escaped: inout [String]) {
        for subview in view.subviews where !subview.isHidden && subview.frame.width > 0 {
            if subview is NSScrollView || subview is NSControl {
                let frame = subview.convert(subview.bounds, to: root)
                if frame.minX < -0.5 || frame.maxX > width + 0.5 {
                    escaped.append("\(type(of: subview)) \(Int(frame.minX.rounded()))…\(Int(frame.maxX.rounded())) pt")
                }
            }
            if subview is NSScrollView {
                continue
            }
            collectEscapedViews(in: subview, root: root, width: width, into: &escaped)
        }
    }
}

/// Draws a `SessionActionConfirmation` the way the system confirmation
/// dialog lays it out (title, message, destructive and cancel buttons), for
/// reviewing its wording in a render: the real dialog is a separate window
/// that offscreen rendering cannot capture.
private struct ConfirmationCopyPreview: View {
    let confirmation: SessionActionConfirmation

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 34))
                .foregroundStyle(.orange)
            Text(confirmation.title)
                .font(.headline)
                .multilineTextAlignment(.center)
            Text(confirmation.message)
                .font(.callout)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 6) {
                Button(confirmation.confirmTitle, role: .destructive) {}
                    .frame(maxWidth: .infinity)
                Button("Cancel", role: .cancel) {}
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
        }
        .padding(20)
        .frame(width: 300)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DashboardBackdrop())
    }
}
