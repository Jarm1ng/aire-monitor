import HPCCore
import SwiftUI

struct ContentView: View {
    @ObservedObject var model: AppModel
    /// Connect's sheet-or-direct decision, the sign-in sheet and the
    /// window's session-action dialog.
    @StateObject private var signInFlow: SignInFlow
    /// The window's one cancel confirmation (list menus, the inspector).
    @StateObject private var cancelFlow = JobCancelFlow()
    /// The page on screen shows the inspector, and the window's width:
    /// shrinking the window below what both need closes the inspector.
    @State private var inspectorShown = false
    @State private var windowWidth: CGFloat = 0

    init(model: AppModel) {
        self.model = model
        _signInFlow = StateObject(wrappedValue: SignInFlow(model: model))
    }

    /// The smallest main window: the sidebar at its ideal width beside the
    /// narrowest detail column. Every cluster tab, sign-in screen and the
    /// overview must fit the detail column at this size; the layout tests
    /// (MinimumWindowLayoutTests) measure exactly that.
    static let minimumWindowSize = CGSize(width: 880, height: 600)
    /// The sidebar column's width range; it opens at the ideal width.
    static let sidebarMinimumWidth: CGFloat = 200
    static let sidebarIdealWidth: CGFloat = 220
    static let sidebarMaximumWidth: CGFloat = 280
    /// The unified toolbar (title, subtitle and items) above both columns.
    static let toolbarHeight: CGFloat = 52
    /// The narrowest and shortest the detail column gets: the minimum
    /// window minus the sidebar at its ideal width (the split view's 1 pt
    /// divider aside), and minus the toolbar. The detail column never gets
    /// narrower: at the minimum window the sidebar cannot widen past its
    /// ideal width.
    static var minimumDetailSize: CGSize {
        CGSize(width: minimumWindowSize.width - sidebarIdealWidth, height: minimumContentHeight)
    }
    /// The narrowest window that holds a page at its minimum and the
    /// inspector beside it. Opening the inspector on a narrower window
    /// makes AppKit grow the window to fit; making the window narrower than
    /// this while the inspector is open closes the inspector, as a sidebar
    /// collapses, rather than squeezing the page.
    static var minimumWidthWithInspector: CGFloat {
        minimumWindowSize.width + InspectorPresentation.minimumWidth
    }

    /// The root view's own minimum height. SwiftUI lays the root out under
    /// the toolbar and adds the toolbar to the window's minimum, so this is
    /// what keeps the whole window at `minimumWindowSize`.
    static var minimumContentHeight: CGFloat {
        minimumWindowSize.height - toolbarHeight
    }

    var body: some View {
        NavigationSplitView {
            AppSidebar(model: model)
                .navigationSplitViewColumnWidth(
                    min: Self.sidebarMinimumWidth,
                    ideal: Self.sidebarIdealWidth,
                    max: Self.sidebarMaximumWidth
                )
        } detail: {
            Group {
                switch model.selection {
                case .overview:
                    OverviewDashboard(model: model)
                case .cluster(let id):
                    if let session = model.session(for: id) {
                        ClusterDashboardView(model: model, session: session)
                            // A distinct identity per cluster keeps SwiftUI from
                            // reusing one cluster's view state for another.
                            .id(id)
                    } else {
                        OverviewDashboard(model: model)
                    }
                }
            }
            .frame(minWidth: Self.minimumDetailSize.width)
            // A figure that changes inside a state change (a partition
            // picked, a section opened) rolls its digits; on a refresh
            // nothing animates, so it simply changes.
            .contentTransition(.numericText())
            .background(DashboardBackdrop())
            .onPreferenceChange(InspectorShownKey.self) { shown in
                inspectorShown = shown
            }
        }
        .frame(minWidth: Self.minimumWindowSize.width, minHeight: Self.minimumContentHeight)
        .background {
            GeometryReader { proxy in
                Color.clear.preference(key: WindowWidthKey.self, value: proxy.size.width)
            }
        }
        .onPreferenceChange(WindowWidthKey.self) { width in
            let narrowed = InspectorWidthRule.closesInspector(
                isShown: inspectorShown,
                from: windowWidth,
                to: width,
                minimum: Self.minimumWidthWithInspector
            )
            windowWidth = width
            if narrowed {
                model.inspector.isPresented = false
            }
        }
        .environment(\.signInFlow, signInFlow)
        .onAppear {
            // The menu bar's Connect goes through this window's flow; one
            // it asked for before the window existed is taken now.
            model.windowSignInFlow = signInFlow
            if let ids = model.takePendingConnect() {
                signInFlow.connect(ids)
            }
        }
        .environment(\.jobCancelFlow, cancelFlow)
        .jobCancelConfirmation(cancelFlow)
        .sheet(item: $signInFlow.sheet, onDismiss: { signInFlow.sheetDismissed() }) { request in
            SignInSheet(
                model: model,
                request: request,
                onCancel: { signInFlow.cancel() },
                onConnect: { signInFlow.submit(request) }
            )
        }
        .sessionActionConfirmation(
            $signInFlow.confirmation,
            perform: { signInFlow.perform($0) },
            cancel: { signInFlow.dialogCancelled() }
        )
        .onChange(of: model.passwordRefusal) { _, refusal in
            if let refusal {
                signInFlow.present(refusal)
            }
        }
    }
}

/// When a narrowing window closes the inspector: only on the way down
/// across the minimum, never while the window grows to make room for it.
enum InspectorWidthRule {
    static func closesInspector(isShown: Bool, from old: CGFloat, to new: CGFloat, minimum: CGFloat) -> Bool {
        isShown && new < old && old >= minimum && new < minimum
    }
}

/// The window content's width, for the inspector's width rule.
private struct WindowWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

// MARK: - Dashboard shell

enum DashboardTab: String, CaseIterable, Identifiable {
    case jobs
    case capacity
    case storage
    case files
    case terminal

    var id: String { rawValue }

    var title: String {
        switch self {
        case .jobs:
            return "Jobs"
        case .capacity:
            return "Capacity"
        case .storage:
            return "Storage"
        case .files:
            return "Files"
        case .terminal:
            return "Terminal"
        }
    }

    var systemImage: String {
        switch self {
        case .jobs:
            return "list.bullet.rectangle"
        case .capacity:
            return "server.rack"
        case .storage:
            return "internaldrive"
        case .files:
            return "folder"
        case .terminal:
            return "terminal"
        }
    }

    /// The Go menu's ⌥⌘1…⌥⌘5 select tabs in `allCases` order.
    var shortcutHint: String {
        let index = (Self.allCases.firstIndex(of: self) ?? 0) + 1
        return "⌥⌘\(index)"
    }

}

/// A small count on a tab pill ("Jobs 14", "Nodes ⚠ 2"), replacing the row
/// of pinned summary tiles that repeated each tab's own figures.
struct DashboardTabBadge: Equatable {
    let text: String
    var systemImage: String?
    /// nil for a plain count; a tone for figures that signal health.
    var tone: StatusTone?
    /// Full sentence for the tooltip and VoiceOver.
    let help: String
}

/// One cluster's tabbed dashboard. All state comes from the session, and
/// per-tab UI state (selected tab, filters, the inspector's selection) lives on the
/// session's `ClusterDashboardState`, so switching clusters in the sidebar
/// and back restores exactly where the user was.
struct ClusterDashboardView: View {
    /// For actions only, deliberately NOT observed: AppModel republishes
    /// every session's changes, so observing it here re-ran this cluster's
    /// whole dashboard (every job card) whenever the OTHER cluster refreshed
    /// or a key was typed in the sign-in sheet. Views that display app-level
    /// state (the empty state) observe it themselves.
    let model: AppModel
    @ObservedObject var session: ClusterSession
    @ObservedObject private var dashboard: ClusterDashboardState
    /// Observed for the Terminal tab's badge and to keep the tab bar
    /// reachable while shells are open.
    @ObservedObject private var terminals: TerminalManager
    /// The window's inspector (shown on the Jobs page).
    @ObservedObject private var inspector: InspectorPresentation

    @Environment(\.signInFlow) private var signInFlow
    @Environment(\.jobCancelFlow) private var cancelFlow
    /// Shared by the Jobs queue chart, Capacity and Storage, so all chart the
    /// same period.
    @AppStorage(TrendWindow.storageKey) private var trendWindow: TrendWindow = .hour

    init(model: AppModel, session: ClusterSession) {
        self.model = model
        self.session = session
        self._dashboard = ObservedObject(wrappedValue: session.dashboard)
        self._terminals = ObservedObject(wrappedValue: session.terminals)
        self._inspector = ObservedObject(wrappedValue: model.inspector)
    }

    /// Tabs appear as soon as the SSH session is usable, not only once a
    /// snapshot exists: Terminal and Files need just the master, and a
    /// terminal is exactly the tool for debugging a collector that keeps
    /// failing. Open terminals keep the bar reachable even if the session
    /// later drops to "not connected". A switched-off cluster shows its
    /// empty state instead of days-old data with live remote actions.
    private var showsTabs: Bool {
        guard session.isEnabled else {
            return false
        }
        return session.snapshot != nil || session.isLoggedIn || !terminals.sessions.isEmpty
    }

    var body: some View {
        let _ = RenderCounter.tick("ClusterDashboardView")
        let presentation = session.presentation
        let showsTabs = showsTabs

        // The page margin sits inside the scroll view, not around it: a
        // visible scroller then sits at the window's edge instead of over
        // the content.
        VStack(alignment: .leading, spacing: Spacing.group) {
            if showsTabs {
                DashboardTabBar(selection: $dashboard.selectedTab, badges: tabBadges) { compact in
                    pageActions(compact: compact)
                }
                .padding(.horizontal, Spacing.pageMargin)

                // One line under the tab row; the last snapshot stays on
                // screen under it.
                ClusterStatusStrip(
                    session: session,
                    presentation: presentation,
                    onConnect: { signInFlow?.connect([session.id]) },
                    onCancelSignIn: { session.cancelLogin() }
                )
                .padding(.horizontal, Spacing.pageMargin)

                tabArea(presentation)
            } else {
                ClusterEmptyStateView(model: model, session: session)
                    .padding([.horizontal, .bottom], Spacing.pageMargin)
            }
        }
        .padding(.top, Spacing.pageMargin)
        .navigationTitle(session.displayName)
        .background {
            ClusterToolbarSubtitle(session: session)
        }
        .dashboardInspector(isPresented: inspectorPresented) {
            if dashboard.selectedTab == .capacity {
                NodeInspector(
                    session: session,
                    nodeName: dashboard.selectedNodeName,
                    onOpenJob: openJob
                )
            } else {
                JobInspector(
                    session: session,
                    dashboard: dashboard,
                    jobID: dashboard.selectedJobID,
                    actions: jobActions,
                    isSampling: samplingBinding
                )
            }
        }
        .toolbar {
            clusterToolbar(presentation)
        }
        // The selected job's last-seen copy follows the queue, and cancel
        // outcomes of jobs that left it go, whether or not the inspector
        // is open.
        .onChange(of: session.snapshot?.jobs) { _, jobs in
            dashboard.noteJobs(jobs ?? [])
        }
        .animation(AppMotion.tabSwitch, value: showsTabs)
        .animation(AppMotion.tabSwitch, value: presentation.phase)
    }

    // MARK: Inspector and job actions

    /// The inspector belongs to the Jobs page (a job) and Capacity (a
    /// node); elsewhere it is hidden, and the user's choice waits for the
    /// next visit.
    private var hostsInspector: Bool {
        showsTabs && (dashboard.selectedTab == .jobs || dashboard.selectedTab == .capacity) && session.snapshot != nil
    }

    private var inspectorPresented: Binding<Bool> {
        Binding(
            get: { inspector.isPresented && hostsInspector },
            set: { inspector.isPresented = $0 }
        )
    }

    private var samplingBinding: Binding<Bool> {
        Binding(
            get: { model.sampleJobUsage },
            set: { model.sampleJobUsage = $0 }
        )
    }

    /// Tail, browse and cancel for this cluster's jobs, from the list's
    /// menu and the inspector alike.
    private var jobActions: JobActions {
        JobActions(
            tailOutput: { job in openTailSession(for: job) },
            browseWorkDir: { job in openFileBrowser(for: job) },
            cancel: { job in cancelFlow?.ask(job, on: session) },
            isGone: { job in !(session.snapshot?.jobs.contains { $0.jobId == job.jobId } ?? false) },
            cancelStatus: { job in dashboard.cancelStatus[job.jobId] }
        )
    }

    // MARK: Page actions

    /// The selected page's own actions, at the trailing end of the tab row;
    /// `compact` when the row is short of room.
    @ViewBuilder
    private func pageActions(compact: Bool) -> some View {
        switch dashboard.selectedTab {
        case .jobs:
            JobsTabActions(filter: $dashboard.jobFilter, window: $trendWindow, compact: compact)
        case .capacity, .storage:
            TrendWindowPicker(window: $trendWindow, isMenu: compact)
        case .files:
            FilesTabActions(
                session: session,
                files: session.files,
                showNewFolderSheet: $dashboard.filesNewFolderPresented,
                showUploadImporter: $dashboard.filesUploadPresented
            )
        case .terminal:
            TerminalTabActions(session: session, manager: session.terminals, compact: compact)
        }
    }

    // MARK: Tab content

    @ViewBuilder
    private func tabArea(_ presentation: ClusterPresentation) -> some View {
        switch dashboard.selectedTab {
        case .terminal:
            // The terminal fills the remaining space and manages its own
            // scrollback — never wrap it in the dashboard scroller.
            TerminalDashboard(session: session, manager: session.terminals)
                .padding([.horizontal, .bottom], Spacing.pageMargin)
        case .files:
            // The file table likewise scrolls itself; wrapping it in the
            // shared scroller would collapse its height.
            FilesDashboard(
                session: session,
                files: session.files,
                onOpenShellAt: { path in
                    openShellSession(at: path)
                },
                onOpenVim: { path in
                    openVimSession(for: path)
                },
                showNewFolderSheet: $dashboard.filesNewFolderPresented,
                showUploadImporter: $dashboard.filesUploadPresented
            )
            .padding([.horizontal, .bottom], Spacing.pageMargin)
        case .jobs where session.snapshot != nil:
            // The Jobs page scrolls itself: its column header stays pinned
            // while the list moves under it.
            JobsDashboard(
                profile: session.profile,
                jobs: session.snapshot?.jobs ?? [],
                collectedAt: session.snapshot.flatMap { SlurmTimestamp.parse($0.collectedAt) },
                dashboard: dashboard,
                session: session,
                trendWindow: trendWindow,
                usage: session.jobUsage,
                isSampling: model.sampleJobUsage,
                actions: jobActions,
                onOpen: {
                    withAnimation(AppMotion.inspector) {
                        inspector.isPresented = true
                    }
                }
            )
            // Skipped while the jobs are the same (`JobsDashboard.==`).
            .equatable()
        case .capacity where session.snapshot != nil:
            // Capacity scrolls itself, like Jobs.
            if let snapshot = session.snapshot {
                CapacityDashboard(
                    profile: session.profile,
                    snapshot: snapshot,
                    fleet: session.gpuFleet,
                    session: session,
                    trendWindow: trendWindow,
                    dashboard: dashboard,
                    onOpenNode: {
                        withAnimation(AppMotion.inspector) {
                            inspector.isPresented = true
                        }
                    }
                )
                // Skipped while the figures are the same (`CapacityDashboard.==`).
                .equatable()
            }
        default:
            if session.snapshot == nil {
                EmptyStateView(
                    content: ClusterEmptyState.firstSnapshot(
                        clusterName: session.displayName,
                        tab: dashboard.selectedTab,
                        isLoading: presentation.showsProgress
                    ),
                    isActionDisabled: !session.isLoggedIn
                ) { _ in
                    openShell()
                }
                .padding([.horizontal, .bottom], Spacing.pageMargin)
            } else {
                ScrollView {
                    tabContent
                        .padding(.horizontal, Spacing.pageMargin)
                        .padding(.bottom, Spacing.pageMargin)
                }
            }
        }
    }

    @ViewBuilder
    private var tabContent: some View {
        switch dashboard.selectedTab {
        case .jobs:
            // Rendered by `tabArea` (outside the shared ScrollView).
            EmptyView()
        case .capacity:
            // Rendered by `tabArea` (outside the shared ScrollView).
            EmptyView()
        case .storage:
            StorageDashboard(
                profile: session.profile,
                storage: session.snapshot?.sortedStorage ?? [],
                session: session
            )
            // Skipped while the spaces' figures are the same.
            .equatable()
        case .files, .terminal:
            // Rendered by `tabArea` (outside the ScrollView); these arms only
            // satisfy exhaustiveness.
            EmptyView()
        }
    }

    // MARK: Tab badges

    /// Counts that used to sit in four pinned tiles above the tab bar, now
    /// on the tabs they belong to. Only figures worth a glance get a badge.
    private var tabBadges: [DashboardTab: DashboardTabBadge] {
        var badges: [DashboardTab: DashboardTabBadge] = [:]
        if let snapshot = session.snapshot {
            let counts = JobQueueCounts(jobs: snapshot.jobs)
            if counts.total > 0 {
                badges[.jobs] = DashboardTabBadge(
                    text: "\(counts.total)",
                    help: "\(counts.total) job\(counts.total == 1 ? "" : "s"): \(counts.summary)"
                )
            }
            let unavailable = snapshot.nodes.filter { !$0.stateInfo.isAvailable }.count
            if unavailable > 0 {
                badges[.capacity] = DashboardTabBadge(
                    text: "\(unavailable)",
                    systemImage: "exclamationmark.triangle",
                    tone: .unavailable,
                    help: "\(unavailable) of \(snapshot.nodes.count) nodes accept no work (down, drained, maintenance or not responding)"
                )
            }
            // The space under the most pressure (space or file count, as
            // the Storage tab measures it), only once it needs a look.
            if let fullest = snapshot.sortedStorage
                .filter({ $0.usageTone == .warning || $0.usageTone == .critical })
                .max(by: { ($0.pressurePercent ?? 0) < ($1.pressurePercent ?? 0) }) {
                let rounded = Int((fullest.pressurePercent ?? 100).rounded())
                badges[.storage] = DashboardTabBadge(
                    text: fullest.overQuota == true ? "over" : "\(rounded)%",
                    tone: fullest.usageTone,
                    help: fullest.overQuota == true
                        ? "\(fullest.label) is over its quota"
                        : "\(fullest.label) is at \(rounded)% of its \(fullest.fileCountDominates ? "file-count quota" : "space")"
                )
            }
        }
        if !terminals.sessions.isEmpty {
            let count = terminals.sessions.count
            badges[.terminal] = DashboardTabBadge(
                text: "\(count)",
                help: "\(count) terminal session\(count == 1 ? "" : "s") open on \(session.displayName)"
            )
        }
        return badges
    }

    // MARK: Cross-tab actions

    /// A job of mine on a node (the node inspector): the Jobs page with
    /// the job selected, the inspector staying open on it.
    private func openJob(_ jobID: String) {
        dashboard.selectJob(jobID, in: session.snapshot?.jobs ?? [])
        withAnimation(AppMotion.tabSwitch) {
            dashboard.selectedTab = .jobs
        }
        inspector.isPresented = true
    }

    private func openShell() {
        withAnimation(AppMotion.tabSwitch) {
            dashboard.selectedTab = .terminal
        }
        session.terminals.focusOrOpenShell(settings: session.settings)
    }

    /// Jumps to the Files tab and opens the job's working directory in
    /// this cluster's file browser. The job stays selected for the way
    /// back.
    private func openFileBrowser(for job: Job) {
        guard let workDir = job.workDir, !workDir.isEmpty else {
            return
        }
        withAnimation(AppMotion.tabSwitch) {
            dashboard.selectedTab = .files
        }
        session.files.navigate(to: workDir)
    }

    /// Files tab → terminal: opens a shell landing in `path` (quoted inside
    /// `openShell(settings:startDirectory:)`).
    private func openShellSession(at path: String) {
        withAnimation(AppMotion.tabSwitch) {
            dashboard.selectedTab = .terminal
        }
        session.terminals.openShell(settings: session.settings, startDirectory: path)
    }

    /// Files preview → terminal: edits the file with vim over the live SSH
    /// session. The remote path is untrusted listing data, so it is
    /// single-quoted before interpolation.
    private func openVimSession(for path: String) {
        withAnimation(AppMotion.tabSwitch) {
            dashboard.selectedTab = .terminal
        }
        session.terminals.open(
            command: "vim \(SSHTerminalCommand.shellQuote(path))",
            title: "vim \((path as NSString).lastPathComponent)",
            settings: session.settings
        )
    }

    /// Jumps to the terminal tab and tails the job's stdout over this
    /// cluster's SSH session.
    private func openTailSession(for job: Job) {
        withAnimation(AppMotion.tabSwitch) {
            dashboard.selectedTab = .terminal
        }
        session.terminals.openTail(job: job, settings: session.settings)
    }

    // MARK: Toolbar

    /// The window toolbar on a cluster page: the idle GPU chips, the
    /// connection state (only when not live: "Live" needs no word),
    /// Refresh and the cluster's session actions. The title is the
    /// cluster's name; the subtitle (`ClusterToolbarSubtitle`) says where
    /// the data comes from and how old it is. The account lives in the
    /// session bar.
    @ToolbarContentBuilder
    private func clusterToolbar(_ presentation: ClusterPresentation) -> some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if session.isEnabled, session.snapshot != nil, !session.gpuFleet.pools.isEmpty {
                // Per GPU model, never one summed "H200 + L40" figure; the
                // toolbar moves what does not fit into its overflow menu.
                HeaderGPUChips(fleet: session.gpuFleet, limit: 2, isCompact: false)
            }
            if presentation.phase != .live {
                ConnectionStatePill(presentation: presentation)
            }
            Button {
                session.refresh()
            } label: {
                Label(session.isRefreshing ? "Refreshing" : "Refresh", systemImage: "arrow.clockwise")
            }
            .disabled(session.isRefreshing || !presentation.allowsRefresh)
            // ⌘R is View > Refresh, which does the same.
            .help(refreshHelp(presentation))
            ClusterSessionMenu(model: model, session: session)
            if hostsInspector {
                InspectorToggleButton(inspector: inspector)
            }
        }
    }

    private func refreshHelp(_ presentation: ClusterPresentation) -> String {
        if presentation.allowsRefresh {
            return "Refresh \(session.displayName) now (⌘R) • auto-refreshes every \(session.refreshIntervalText)"
        }
        switch presentation.phase {
        case .off:
            return "\(session.displayName) monitoring is off"
        case .signingIn, .queued:
            return "Available once the sign-in finishes"
        case .checking:
            return "A check for an open session is already running"
        default:
            return "Sign in to \(session.displayName) to refresh"
        }
    }
}

// MARK: - Toolbar subtitle

/// The cluster page's window subtitle: "login node · updated 12 s ago"
/// ("cached data from …" while not signed in), or the host and the
/// cluster's tagline before the first snapshot. Its own view, ticking
/// every 15 s, so the age keeps moving while nothing refreshes (paused,
/// offline) without re-rendering the page.
struct ClusterToolbarSubtitle: View {
    @ObservedObject var session: ClusterSession

    var body: some View {
        let _ = RenderCounter.tick("ClusterToolbarSubtitle")
        TimelineView(.periodic(from: .now, by: 15)) { context in
            Color.clear
                .navigationSubtitle(Self.text(session: session, now: context.date))
        }
        .accessibilityHidden(true)
    }

    @MainActor
    static func text(session: ClusterSession, now: Date) -> String {
        guard session.isEnabled, let snapshot = session.snapshot else {
            return "\(session.settings.hostname) · \(session.profile.tagline)"
        }
        let host = snapshot.remote.hostname.isEmpty ? session.settings.hostname : snapshot.remote.hostname
        return text(host: host, collectedAt: snapshot.collectedAt, isLoggedIn: session.isLoggedIn, now: now)
    }

    /// "login3.aire… · updated 12 s ago"; "… · cached data from 3 h ago"
    /// while not signed in. The account name is not in it.
    @MainActor
    static func text(host: String, collectedAt: String, isLoggedIn: Bool, now: Date) -> String {
        let updated = SlurmTimestamp.relativeText(collectedAt, reference: now)
        let staleness = isLoggedIn ? "updated \(updated)" : "cached data from \(updated)"
        return [host, staleness].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

// MARK: - Header GPU chips

/// "1 of 84 L40S idle" per GPU pool, largest pool first; "1 L40S idle" when
/// compact. The full breakdown is in each chip's tooltip.
private struct HeaderGPUChips: View {
    let fleet: GPUFleet
    let limit: Int
    let isCompact: Bool

    var body: some View {
        let _ = RenderCounter.tick("HeaderGPUChips")
        let shown = Array(fleet.pools.prefix(limit))
        let hidden = fleet.pools.count - shown.count
        HStack(spacing: Spacing.iconToLabel) {
            ForEach(shown) { pool in
                HeaderGPUChip(pool: pool, isCompact: isCompact)
            }
            if hidden > 0 {
                Text("+\(hidden)")
                    .font(AppFont.caption.weight(.semibold))
                    .foregroundStyle(AppColor.textSecondary)
                    .help(fleet.pools.dropFirst(shown.count).map(\.idleFigureSummary).joined(separator: "\n"))
                    .accessibilityLabel("\(hidden) more GPU model\(hidden == 1 ? "" : "s")")
            }
        }
        .fixedSize()
    }
}

private struct HeaderGPUChip: View {
    let pool: GPUPool
    let isCompact: Bool

    @Environment(\.colorScheme) private var colorScheme

    private var tint: Color {
        pool.idleTint
    }

    var body: some View {
        HStack(spacing: Spacing.iconToLabel) {
            Image(systemName: "memorychip")
                .font(AppFont.caption.weight(.semibold))
                .foregroundStyle(AppColor.textSecondary)
            Text(pool.idleFigure)
                .font(AppFont.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(tint.legibleText(in: colorScheme))
            Text(isCompact ? "\(pool.label) idle" : "of \(pool.total) \(pool.label) idle")
                .font(AppFont.caption.monospacedDigit())
                .foregroundStyle(AppColor.textSecondary)
        }
        .lineLimit(1)
        .chipSurface()
        .help(pool.breakdownHelp)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(pool.label) GPUs")
        .accessibilityValue("\(pool.idleSpokenSummary); \(pool.breakdownSummary)")
    }
}

// MARK: - First snapshot placeholder

// MARK: - Tab bar

/// The tab row under the toolbar: the seven tabs, slim, with no card or
/// fill of their own (the selected tab on the neutral selection fill), and
/// the selected page's actions at the trailing end. When the row is too
/// narrow it drops tab titles (keeping the selected one as long as
/// possible), then the actions' titles, instead of breaking labels
/// mid-word ("Parti-tions"); icon-only tabs and actions keep their title
/// as tooltip and accessibility label.
struct DashboardTabBar<Actions: View>: View {
    @Binding var selection: DashboardTab
    var badges: [DashboardTab: DashboardTabBadge] = [:]
    /// The page's actions; `true` asks for their compact form, the row's
    /// last resort.
    @ViewBuilder var actions: (_ compact: Bool) -> Actions
    @Namespace private var pillNamespace

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(titles: .all, iconOnlyActions: false)
            row(titles: .selectedOnly, iconOnlyActions: false)
            row(titles: .none, iconOnlyActions: false)
            row(titles: .none, iconOnlyActions: true)
        }
    }

    private func row(titles: TitleMode, iconOnlyActions: Bool) -> some View {
        HStack(spacing: Spacing.item) {
            pills(titles: titles)
                // VoiceOver gets a real segmented control (a tab group with
                // "Jobs, selected, 1 of 7"), not seven loose buttons.
                .accessibilityRepresentation {
                    Picker("Dashboard sections", selection: $selection) {
                        ForEach(DashboardTab.allCases) { tab in
                            Text(accessibilityTitle(for: tab)).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                }
            Spacer(minLength: 0)
            Group {
                if iconOnlyActions {
                    actions(true).labelStyle(.iconOnly)
                } else {
                    actions(false)
                }
            }
            .fixedSize()
        }
    }

    /// Which tabs keep their title as the row narrows: all of them, then
    /// only the selected one (so the user still reads where they are), then
    /// none.
    private enum TitleMode {
        case all
        case selectedOnly
        case none
    }

    private func pills(titles: TitleMode) -> some View {
        HStack(spacing: Spacing.hairline) {
            ForEach(DashboardTab.allCases) { tab in
                DashboardTabPill(
                    tab: tab,
                    isSelected: selection == tab,
                    showsTitle: titles == .all || (titles == .selectedOnly && selection == tab),
                    badge: badges[tab],
                    namespace: pillNamespace
                ) {
                    withAnimation(AppMotion.tabSwitch) {
                        selection = tab
                    }
                }
            }
        }
        .fixedSize()
    }

    private func accessibilityTitle(for tab: DashboardTab) -> String {
        guard let badge = badges[tab] else {
            return tab.title
        }
        return "\(tab.title), \(badge.help)"
    }
}

/// One segment of the tab switcher; hover shows the 5 % fill on the others.
private struct DashboardTabPill: View {
    let tab: DashboardTab
    let isSelected: Bool
    let showsTitle: Bool
    let badge: DashboardTabBadge?
    let namespace: Namespace.ID
    let action: () -> Void

    @State private var isHovered = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let _ = RenderCounter.tick("DashboardTabPill")
        Button(action: action) {
            HStack(spacing: Spacing.iconToLabel) {
                if showsTitle {
                    Label(tab.title, systemImage: tab.systemImage)
                } else {
                    Image(systemName: tab.systemImage)
                }
                if let badge {
                    badgeView(badge)
                }
            }
            .font(AppFont.body.weight(isSelected ? .medium : .regular))
            .foregroundStyle(isSelected ? Color.primary : AppColor.textSecondary)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, Spacing.item)
            .padding(.vertical, Spacing.tight)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                        .fill(AppColor.selectionFill)
                        .matchedGeometryEffect(id: "dashboard-tab-pill", in: namespace)
                } else if isHovered {
                    RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                        .fill(AppColor.hoverFill)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(AppMotion.selection, value: isHovered)
        .help(helpText)
    }

    private var helpText: String {
        var text = "\(tab.title) (\(tab.shortcutHint))"
        if let badge {
            text += " — \(badge.help)"
        }
        return text
    }

    /// The tab's count, plain: secondary, or its status colour when the
    /// figure signals health.
    private func badgeView(_ badge: DashboardTabBadge) -> some View {
        HStack(spacing: Spacing.hairline) {
            if let systemImage = badge.systemImage {
                Image(systemName: systemImage)
                    .font(AppFont.caption.weight(.semibold))
            }
            Text(badge.text)
                .font(AppFont.caption.weight(.semibold).monospacedDigit())
        }
        .foregroundStyle(badge.tone.map { $0.color.legibleText(in: colorScheme) } ?? AppColor.textSecondary)
    }
}

// MARK: - Page actions in the tab row

/// The Jobs page's actions: the queue chart's window and the filter.
/// ⌘F puts the keyboard in the filter; Escape there clears it. Compact, the
/// window is a menu and the field narrower.
struct JobsTabActions: View {
    @Binding var filter: String
    @Binding var window: TrendWindow
    var compact = false

    @FocusState private var filterFocused: Bool

    static let filterWidth: CGFloat = 168
    static let compactFilterWidth: CGFloat = 120

    var body: some View {
        HStack(spacing: Spacing.item) {
            TrendWindowPicker(window: $window, isMenu: compact)
            TextField("Filter", text: $filter, prompt: Text(compact ? "Filter" : "Filter jobs"))
                .textFieldStyle(.roundedBorder)
                .frame(width: compact ? Self.compactFilterWidth : Self.filterWidth)
                .focused($filterFocused)
                .onExitCommand {
                    filter = ""
                }
                .help("Filter by name, id, partition or state (⌘F)")
                .accessibilityLabel("Filter jobs")
            // ⌘F: the field has no shortcut of its own.
            Button("Find") {
                filterFocused = true
            }
            .keyboardShortcut("f", modifiers: .command)
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
        }
    }
}

/// The Files tab's actions: progress while changes run, Trash, New Folder
/// and Upload. Its own view, observing the file model, so file updates
/// re-render the row's buttons and not the whole cluster page.
struct FilesTabActions: View {
    @ObservedObject var session: ClusterSession
    @ObservedObject var files: FileBrowserModel
    @Binding var showNewFolderSheet: Bool
    @Binding var showUploadImporter: Bool

    var body: some View {
        let clusterName = session.displayName
        HStack(spacing: Spacing.item) {
            if files.isMutating {
                ProgressView()
                    .controlSize(.small)
                    .help("Changes in progress on \(clusterName)")
                    .accessibilityLabel("Changes in progress")
            }

            Button {
                files.isTrashPresented = true
            } label: {
                Label("Trash", systemImage: "trash")
            }
            .disabled(!session.isLoggedIn)
            .help("Review, restore and empty what you moved to the trash on \(clusterName)")

            Button {
                showNewFolderSheet = true
            } label: {
                Label("New folder", systemImage: "folder.badge.plus")
            }
            .disabled(files.currentPath.isEmpty)
            .help("Create a folder in the current \(clusterName) directory")

            Button {
                showUploadImporter = true
            } label: {
                Label("Upload", systemImage: "square.and.arrow.up")
            }
            .disabled(files.currentPath.isEmpty)
            .help("Upload local files to the current \(clusterName) directory")
        }
        .buttonStyle(.bordered)
    }
}

/// The Terminal tab's actions: text size, the quick commands (one menu:
/// My jobs, Cluster, Quota, GPU nodes, htop, each doing what its chip did)
/// and a new shell.
struct TerminalTabActions: View {
    @ObservedObject var session: ClusterSession
    @ObservedObject var manager: TerminalManager
    /// The tab row is narrow: the menu shows its icon only.
    var compact = false

    var body: some View {
        let clusterName = session.displayName
        HStack(spacing: Spacing.item) {
            HStack(spacing: Spacing.tight) {
                Button {
                    manager.adjustFontSize(by: -1)
                } label: {
                    Image(systemName: "textformat.size.smaller")
                }
                .keyboardShortcut("-", modifiers: .command)
                .help("Smaller terminal text (⌘−)")
                .accessibilityLabel("Smaller terminal text")

                Button {
                    manager.adjustFontSize(by: 1)
                } label: {
                    Image(systemName: "textformat.size.larger")
                }
                .keyboardShortcut("=", modifiers: .command)
                .help("Larger terminal text (⌘=)")
                .accessibilityLabel("Larger terminal text")
            }

            Menu {
                ForEach(TerminalQuickCommand.items(for: session.profile, partitions: session.snapshot?.partitions)) { item in
                    Button {
                        manager.runQuickCommand(
                            item.command,
                            title: item.title,
                            settings: session.settings,
                            prefersDedicatedSession: item.opensDedicatedSession
                        )
                    } label: {
                        Label(item.menuTitle, systemImage: item.systemImage)
                    }
                    .help(item.command)
                }
            } label: {
                if compact {
                    Image(systemName: "list.bullet.rectangle")
                } else {
                    Label("Commands", systemImage: "list.bullet.rectangle")
                }
            }
            .fixedSize()
            .help("Quick commands on \(clusterName): My jobs, the cluster, quota, GPU nodes, htop. Each types into the active shell unless a full-screen program is open there, or opens its own tab.")
            .accessibilityLabel("Quick commands on \(clusterName)")

            Button {
                manager.openShell(settings: session.settings)
            } label: {
                Image(systemName: "plus")
            }
            .keyboardShortcut(.return, modifiers: .command)
            .help("New shell on \(clusterName) (⌘⏎)")
            .accessibilityLabel("New shell on \(clusterName)")
        }
        .buttonStyle(.bordered)
    }
}
