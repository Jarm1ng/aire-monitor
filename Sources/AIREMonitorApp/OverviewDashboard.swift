import HPCCore
import AppKit
import SwiftUI

// MARK: - Overview

/// The default landing view: what needs attention, the user's jobs from
/// every cluster in one list (the Jobs page's row with a cluster column),
/// then one block per cluster with its state and the figures worth a
/// glance, each opening its page.
///
/// Two rules shape everything on this page (see OverviewModel.swift):
/// - Capacity from different clusters is never silently added together. An
///   L40S and an H200 are different pools, Slurm job ids and node names are
///   only unique within one controller, and the /users home quota is one NFS
///   export that every cluster reports. Anything cross-cluster is shown per
///   cluster, tagged with its badge.
/// - A cluster without a snapshot shows an explicit "not connected" / "off"
///   state, never zeros, so "no data" can never read as "nothing running".
struct OverviewDashboard: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var inspector: InspectorPresentation

    @Environment(\.signInFlow) private var signInFlow
    @Environment(\.jobCancelFlow) private var cancelFlow

    /// Rows of the job list before each cluster's "Show all".
    static let jobRowLimit = 8

    init(model: AppModel) {
        self.model = model
        _inspector = ObservedObject(wrappedValue: model.inspector)
    }

    var body: some View {
        let _ = RenderCounter.tick("OverviewDashboard")
        // One pass over every session per render; each section below reads
        // from this digest instead of re-filtering the snapshots itself.
        let digest = OverviewDigest(sessions: model.sessions)
        let attention = digest.attentionRows

        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.section) {
                // Skipped while what it draws is the same (`OverviewPage.==`);
                // the blocks below follow their own sessions.
                OverviewPage(
                    model: model,
                    inspector: inspector,
                    digest: digest,
                    attention: attention,
                    jobList: digest.jobList(limit: Self.jobRowLimit),
                    sampleJobUsage: model.sampleJobUsage
                )
                .equatable()
                OverviewAdaptiveGrid(minimumColumnWidth: OverviewClusterBlock.minimumWidth, spacing: Spacing.group) {
                    ForEach(model.sessions) { session in
                        OverviewClusterBlock(
                            model: model,
                            session: session,
                            onConnect: { signInFlow?.connect([session.id]) }
                        )
                    }
                }
            }
            .padding(Spacing.pageMargin)
        }
        .navigationTitle("Overview")
        .background {
            // The subtitle carries relative ages ("updated 12 s ago"); the
            // timeline keeps them ticking between refreshes, and while every
            // cluster is paused or offline, when nothing else repaints.
            TimelineView(.periodic(from: .now, by: 15)) { context in
                Color.clear
                    .navigationSubtitle(digest.summary(now: context.date))
            }
            .accessibilityHidden(true)
        }
        .dashboardInspector(isPresented: $inspector.isPresented) {
            overviewInspector
        }
        // Customisable like the cluster page's: every cluster's status,
        // Refresh all, Go to… and the inspector.
        .toolbar(id: "overview") {
            ToolbarItem(id: "status", placement: .primaryAction) {
                OverviewStatusControl(model: model)
            }
            .customizationBehavior(.reorderable)
            ToolbarItem(id: "refresh", placement: .primaryAction) {
                refreshAllButton
            }
            ToolbarItem(id: "goto", placement: .primaryAction) {
                GoToButton(model: model, goTo: model.goTo)
            }
            .customizationBehavior(.reorderable)
            ToolbarItem(id: "inspector", placement: .primaryAction) {
                InspectorToggleButton(inspector: inspector)
            }
        }
        .animation(AppMotion.tabSwitch, value: digest.reporting.count)
        .animation(AppMotion.banner, value: attention.count)
    }

    // MARK: Toolbar

    private var refreshAllButton: some View {
        Button {
            model.refreshAll()
        } label: {
            Label {
                Text(model.isAnyRefreshing ? "Refreshing" : "Refresh all")
            } icon: {
                RefreshGlyph(
                    isRefreshing: model.isAnyRefreshing,
                    failed: model.enabledSessions.contains { $0.lastRefreshFailure != nil }
                )
            }
        }
        // Only clusters that can be refreshed: a never-signed-in cluster
        // would just paint "control master is not running" in red.
        .disabled(!model.enabledSessions.contains { $0.presentation.allowsRefresh })
        // ⌘R is View > Refresh All, which does the same.
        .help("Refresh every connected cluster now (⌘R)")
    }

    // MARK: Inspector

    @ViewBuilder
    private var overviewInspector: some View {
        if let reference = inspector.overviewJob, let session = model.session(for: reference.clusterID) {
            JobInspector(
                session: session,
                dashboard: session.dashboard,
                jobID: reference.jobID,
                actions: jobActions(for: session),
                isSampling: Binding(
                    get: { model.sampleJobUsage },
                    set: { model.sampleJobUsage = $0 }
                )
            )
        } else {
            JobInspectorPlaceholder(text: "No job selected")
        }
    }

    /// Tail and browse open the job's cluster on the right tab; cancel asks
    /// in the window's one confirmation.
    private func jobActions(for session: ClusterSession) -> JobActions {
        JobActions(
            tailOutput: { job in model.tailOutput(of: job, on: session.id) },
            browseWorkDir: { job in model.browseWorkDir(of: job, on: session.id) },
            cancel: { job in cancelFlow?.ask(job, on: session) },
            isGone: { job in !(session.snapshot?.jobs.contains { $0.jobId == job.jobId } ?? false) },
            cancelStatus: { job in session.dashboard.cancelStatus[job.jobId] }
        )
    }
}

// MARK: - The page

/// What needs attention and My jobs. Equatable over what it draws, so a
/// refresh that changed none of it (the jobs' rows as they are drawn, the
/// attention rows, the section's lines) leaves it alone; the toolbar, the
/// subtitle and the cluster blocks follow the model and the sessions on
/// their own.
private struct OverviewPage: View, Equatable {
    /// For actions only.
    let model: AppModel
    /// The selected job: a selection re-renders the page.
    @ObservedObject var inspector: InspectorPresentation
    let digest: OverviewDigest
    let attention: [OverviewAttentionRow]
    let jobList: OverviewJobList
    let sampleJobUsage: Bool

    @Environment(\.signInFlow) private var signInFlow
    @Environment(\.jobCancelFlow) private var cancelFlow
    @Environment(\.openSettings) private var openSettings

    @State private var listWidth: CGFloat = 0

    /// The lines the My jobs section shows besides its rows.
    struct Lines: Equatable {
        let subtitle: String
        let emptyQueueDetail: String
        let reportingIsEmpty: Bool
        let missingIsEmpty: Bool
        let hasJobs: Bool
    }

    nonisolated var lines: Lines {
        Lines(
            subtitle: digest.jobsSubtitle,
            emptyQueueDetail: digest.emptyQueueDetail,
            reportingIsEmpty: digest.reporting.isEmpty,
            missingIsEmpty: digest.missing.isEmpty,
            hasJobs: !digest.jobItems.isEmpty
        )
    }

    nonisolated static func == (lhs: OverviewPage, rhs: OverviewPage) -> Bool {
        lhs.attention == rhs.attention && lhs.jobList.rows.map(\.shown) == rhs.jobList.rows.map(\.shown)
            && lhs.jobList.showAll == rhs.jobList.showAll && lhs.sampleJobUsage == rhs.sampleJobUsage
            && lhs.lines == rhs.lines
    }

    var body: some View {
        let _ = RenderCounter.tick("OverviewPage")
        VStack(alignment: .leading, spacing: Spacing.section) {
            if !attention.isEmpty {
                attentionSection(attention)
                    .transition(AppMotion.slide(.top))
            }
            jobsSection
        }
    }

    // MARK: Needs attention

    private func attentionSection(_ rows: [OverviewAttentionRow]) -> some View {
        VStack(alignment: .leading, spacing: Spacing.item) {
            Text("Needs attention")
                .font(AppFont.sectionTitle)
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    if index > 0 {
                        Divider()
                    }
                    OverviewAttentionRowView(row: row) {
                        perform(row.item.fix, on: row.profile.id)
                    }
                    .equatable()
                }
            }
            .groupSurface(padding: Spacing.item)
        }
    }

    private func perform(_ fix: OverviewFix, on id: ClusterID) {
        switch fix {
        case .connect:
            signInFlow?.connect([id])
        case .open(let tab):
            model.selectCluster(id, tab: tab)
        case .checkSettings:
            SettingsTab.general.open(with: openSettings, showingAdvanced: true)
        case .openCluster:
            model.selectCluster(id)
        }
    }

    // MARK: My jobs

    @ViewBuilder
    private var jobsSection: some View {
        VStack(alignment: .leading, spacing: Spacing.item) {
            HStack(alignment: .firstTextBaseline) {
                Text("My jobs")
                    .font(AppFont.sectionTitle)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Text(digest.jobsSubtitle)
                    .font(AppFont.caption.monospacedDigit())
                    .foregroundStyle(AppColor.textSecondary)
            }

            if digest.reporting.isEmpty {
                OverviewNotice(
                    systemImage: "list.bullet.rectangle",
                    title: "No job data yet",
                    detail: digest.missing.isEmpty
                        ? "Every cluster is switched off. Turn one on to see your Slurm jobs here."
                        : "Connect to a cluster to see your Slurm jobs here. Nothing is listed until a real snapshot arrives."
                )
            } else if digest.jobItems.isEmpty {
                OverviewNotice(
                    systemImage: "checkmark.circle",
                    title: "No jobs in any queue",
                    detail: digest.emptyQueueDetail
                )
            } else {
                list(jobList)
            }
        }
    }

    private func list(_ list: OverviewJobList) -> some View {
        let layout = JobListLayout(width: listWidth, showsUsage: sampleJobUsage, showsCluster: true)
        return VStack(alignment: .leading, spacing: 0) {
            JobListHeaderRow(layout: layout)
            JobListRows(
                sections: [JobListSection(kind: .running, items: list.rows)],
                layout: layout,
                selection: jobSelection,
                showsSectionHeaders: false,
                cancelStatus: { item in model.session(for: item.clusterID)?.dashboard.cancelStatus[item.job.jobId] },
                onOpen: { _ in
                    withAnimation(AppMotion.inspector) {
                        inspector.isPresented = true
                    }
                },
                menu: { item in
                    if let session = model.session(for: item.clusterID) {
                        JobRowMenu(item: item, actions: jobActions(for: session))
                    }
                }
            )
            if !list.showAll.isEmpty {
                HStack(spacing: Spacing.groupLarge) {
                    ForEach(list.showAll) { link in
                        Button(link.title) {
                            model.selectCluster(link.profile.id, tab: .jobs)
                        }
                        .buttonStyle(.link)
                        .font(AppFont.supporting)
                        .help("Open \(link.profile.displayName)'s Jobs page")
                    }
                }
                .padding(.horizontal, JobListColumn.rowInset)
                .padding(.top, Spacing.item)
            }
        }
        // The page's width, not the rows' own: the columns are laid out
        // from it.
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            GeometryReader { geometry in
                Color.clear.preference(key: OverviewListWidthKey.self, value: geometry.size.width)
            }
        }
        .onPreferenceChange(OverviewListWidthKey.self) { width in
            if abs(width - listWidth) >= 1 {
                listWidth = width
            }
        }
    }

    /// The overview's selection is a job on one cluster; that cluster's own
    /// Jobs page selects it too, so the inspector shows the same job there.
    private var jobSelection: Binding<JobReference?> {
        Binding(
            get: { inspector.overviewJob },
            set: { reference in
                inspector.overviewJob = reference
                if let reference, let session = model.session(for: reference.clusterID) {
                    session.dashboard.selectJob(reference.jobID, in: session.snapshot?.jobs ?? [])
                }
            }
        )
    }


    /// Tail and browse open the job's cluster on the right tab; cancel asks
    /// in the window's one confirmation.
    private func jobActions(for session: ClusterSession) -> JobActions {
        JobActions(
            tailOutput: { job in model.tailOutput(of: job, on: session.id) },
            browseWorkDir: { job in model.browseWorkDir(of: job, on: session.id) },
            cancel: { job in cancelFlow?.ask(job, on: session) },
            isGone: { job in !(session.snapshot?.jobs.contains { $0.jobId == job.jobId } ?? false) },
            cancelStatus: { job in session.dashboard.cancelStatus[job.jobId] }
        )
    }
}

private struct OverviewListWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// One-line stand-in for an empty section: says why it is empty without
/// taking the height of a full empty-state card, so the cluster cards
/// below stay within reach.
private struct OverviewNotice: View {
    let systemImage: String
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .center, spacing: Spacing.group) {
            Image(systemName: systemImage)
                .font(AppFont.sectionTitle)
                .foregroundStyle(AppColor.textSecondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Spacing.hairline) {
                Text(title)
                    .font(AppFont.bodyEmphasised)
                Text(detail)
                    .font(AppFont.caption)
                    .foregroundStyle(AppColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .groupSurface(padding: Spacing.group)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Needs attention row

/// One thing to act on: its status icon, the cluster, one sentence, and
/// the one button that goes to the fix.
private struct OverviewAttentionRowView: View, Equatable {
    let row: OverviewAttentionRow
    let onFix: () -> Void

    /// The fix is left out: it acts on the same cluster whichever closure
    /// carries it.
    nonisolated static func == (lhs: OverviewAttentionRowView, rhs: OverviewAttentionRowView) -> Bool {
        lhs.row == rhs.row
    }

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let _ = RenderCounter.tick("OverviewAttentionRowView")
        let item = row.item
        HStack(alignment: .center, spacing: Spacing.item) {
            Image(systemName: item.systemImage)
                .foregroundStyle(item.tone.color.legibleText(in: colorScheme))
                .frame(width: 18)
                .accessibilityHidden(true)
            ClusterBadge(profile: row.profile, size: 18)
            Text(item.sentence)
                .font(AppFont.body)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(item.fix.title(clusterName: row.profile.displayName), action: onFix)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
        }
        .padding(.vertical, Spacing.iconToLabel)
        .help(item.help)
        // One element: the cluster, the sentence, and the fix as its action.
        .accessibilityElement(children: .combine)
        .accessibilityLabel(row.profile.displayName)
        .accessibilityValue(item.sentence)
    }
}

// MARK: - Cluster block

/// One cluster at a glance: its state and session age, then my running and
/// pending jobs, idle GPUs per model with the meter, idle CPU cores,
/// unavailable nodes and the fullest storage space. Each figure opens its
/// page. It observes its own session, so it repaints whenever that cluster
/// changes, independently of the page.
struct OverviewClusterBlock: View {
    /// Used for actions only (selection). Not observed: everything the
    /// block displays comes from `session`.
    let model: AppModel
    @ObservedObject var session: ClusterSession
    /// Connect, routed through the window's sign-in flow.
    let onConnect: () -> Void

    /// Narrower than this, the blocks stack.
    static let minimumWidth: CGFloat = 300

    var body: some View {
        let _ = RenderCounter.tick("OverviewClusterBlock")
        let snapshot = session.isEnabled ? session.snapshot : nil
        // Skipped while what it draws is the same: a refresh that changed
        // none of the cluster's figures re-renders only the age line.
        OverviewClusterBlockBody(
            model: model,
            session: session,
            onConnect: onConnect,
            presentation: session.presentation,
            stats: snapshot.map { OverviewClusterStats(profile: session.profile, snapshot: $0, fleet: session.gpuFleet) },
            displayName: session.displayName,
            hostname: session.hostname,
            isAnyLoginActive: model.isAnyLoginActive
        )
        .equatable()
    }
}

/// "updated 12 s ago", "up 3 h 13 min" beside a block's state. It ticks and
/// follows the session itself, so the block around it need not.
private struct OverviewClusterAgeLine: View {
    let model: AppModel
    @ObservedObject var session: ClusterSession

    var body: some View {
        let isLive = session.presentation.phase == .live
        let collectedAt = session.isEnabled ? session.snapshot?.collectedAt : nil
        TimelineView(.periodic(from: .now, by: 30)) { context in
            if let age = OverviewClusterAge.text(
                isLive: isLive,
                sessionSince: model.sharingReport.session(named: session.id.rawValue)?.since,
                collectedAt: collectedAt,
                now: context.date
            ) {
                Text(age)
                    .font(AppFont.caption.monospacedDigit())
                    .foregroundStyle(AppColor.textSecondary)
                    .lineLimit(1)
            }
        }
    }
}

/// A cluster's block: its header, then its figures or what stands in for
/// them. Equatable over what it draws.
private struct OverviewClusterBlockBody: View, Equatable {
    /// For actions, and the age line, which observes the session itself.
    let model: AppModel
    let session: ClusterSession
    let onConnect: () -> Void
    let presentation: ClusterPresentation
    let stats: OverviewClusterStats?
    let displayName: String
    let hostname: String
    let isAnyLoginActive: Bool

    /// The state as the block shows it. Its detail (the session's status
    /// line, which names the time of each refresh) shows only in the
    /// stand-in without figures, so it counts only there.
    nonisolated static func == (lhs: OverviewClusterBlockBody, rhs: OverviewClusterBlockBody) -> Bool {
        let (left, right) = (lhs.presentation, rhs.presentation)
        return lhs.session === rhs.session && lhs.stats == rhs.stats
            && left.phase == right.phase && left.title == right.title && left.tint == right.tint
            && left.showsProgress == right.showsProgress && left.primaryAction == right.primaryAction
            && (lhs.stats != nil || left.detail == right.detail)
            && lhs.displayName == rhs.displayName && lhs.hostname == rhs.hostname
            && lhs.isAnyLoginActive == rhs.isAnyLoginActive
    }

    var body: some View {
        let _ = RenderCounter.tick("OverviewClusterBlockBody")
        VStack(alignment: .leading, spacing: Spacing.group) {
            header(presentation)
            if let stats {
                OverviewClusterFigures(model: model, session: session, stats: stats)
            } else {
                placeholder(presentation)
            }
        }
        // As tall as its content and no taller: a block beside a taller one
        // ends where its last row ends instead of carrying an empty band.
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .groupSurface(padding: Spacing.groupLarge)
        .animation(AppMotion.tabSwitch, value: presentation.phase)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(displayName) cluster")
    }

    /// The login host the session actually uses: a blank host field in
    /// Settings falls back to the profile default, exactly like `settings`.
    private var loginHost: String {
        let trimmed = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? session.profile.defaultHostname : trimmed
    }

    private func header(_ presentation: ClusterPresentation) -> some View {
        HStack(alignment: .center, spacing: Spacing.item) {
            ClusterBadge(profile: session.profile, size: 22)
            Text(displayName)
                .font(AppFont.sectionTitle)
            Spacer(minLength: Spacing.item)
            ConnectionStatePill(presentation: presentation)
            OverviewClusterAgeLine(model: model, session: session)
        }
    }

    /// Stand-in while there is no snapshot to show: what is happening and
    /// the one action that helps, right under the explanation (not 300 pt
    /// lower in the footer). The pill already names the state, so the title
    /// says what to expect rather than repeating it.
    @ViewBuilder
    private func placeholder(_ presentation: ClusterPresentation) -> some View {
        let name = displayName
        switch presentation.phase {
        case .off:
            OverviewCardPlaceholder(
                systemImage: "power.circle",
                title: "Monitoring is off",
                detail: "\(name) is not being polled, so nothing is shown here. Turn it on to see your jobs, idle GPUs and storage.",
                showsProgress: false
            ) {
                Button {
                    session.isEnabled = true
                } label: {
                    Label("Turn on", systemImage: "power")
                }
                .buttonStyle(.borderedProminent)
                .disabled(isAnyLoginActive)
                .help("Start monitoring \(name)")
            }
        case .signingIn, .queued:
            OverviewCardPlaceholder(
                systemImage: "person.badge.key",
                title: presentation.phase == .queued ? "Waiting to sign in" : "Signing in…",
                detail: presentation.detail,
                showsProgress: true
            ) {
                Button(role: .cancel) {
                    session.cancelLogin()
                } label: {
                    Text("Cancel sign-in")
                }
                .help(ClusterStatusContent.cancelSignInHelp(clusterName: name, isQueued: presentation.phase == .queued))
            }
        case .loadingFirstSnapshot:
            OverviewCardPlaceholder(
                systemImage: "arrow.triangle.2.circlepath",
                title: "Collecting the first snapshot…",
                detail: "Jobs, GPUs and storage appear as soon as it lands.",
                showsProgress: true
            ) {
                EmptyView()
            }
        case .checking:
            // Startup / route-change probe: it reuses an SSH session that is
            // already open, and settles on "Not connected" otherwise. No
            // Connect here — it would replace the master being confirmed.
            OverviewCardPlaceholder(
                systemImage: "antenna.radiowaves.left.and.right",
                title: "Checking for an open session…",
                detail: "Looking for an SSH session to \(loginHost) that is already open.",
                showsProgress: true
            ) {
                EmptyView()
            }
        case .paused:
            OverviewCardPlaceholder(
                systemImage: "pause.circle",
                title: "Nothing collected yet",
                detail: "Monitoring is paused before the first snapshot. Resume to start polling \(loginHost).",
                showsProgress: false
            ) {
                Button {
                    session.togglePause()
                } label: {
                    Label("Resume", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
            }
        case .notConnected, .stale, .live:
            OverviewCardPlaceholder(
                systemImage: "bolt.horizontal.circle",
                title: "Sign in to see \(name)",
                detail: "Your jobs, idle GPUs and storage from \(loginHost) appear after sign-in. No numbers are shown until a real snapshot arrives.",
                showsProgress: false
            ) {
                Button(action: onConnect) {
                    Label("Connect", systemImage: "person.crop.circle.badge.checkmark")
                }
                .buttonStyle(.borderedProminent)
                .help("Sign in to \(name)")
            }
        }
    }

}

/// The block's figures, one row each, every row opening its page.
private struct OverviewClusterFigures: View {
    let model: AppModel
    let session: ClusterSession
    let stats: OverviewClusterStats

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let _ = RenderCounter.tick("OverviewClusterFigures")
        let counts = stats.counts
        VStack(alignment: .leading, spacing: Spacing.hairline) {
            OverviewFigureRow(label: "My jobs", help: "Open \(session.displayName)'s Jobs page", action: { open(.jobs) }) {
                Text(jobsText(counts))
                    .font(AppFont.bodyEmphasised.monospacedDigit())
            }
            if stats.nodeCount > 0 {
                ForEach(stats.fleet.pools) { pool in
                    OverviewFigureRow(label: pool.label, help: pool.breakdownHelp, action: { open(.capacity) }) {
                        VStack(alignment: .leading, spacing: Spacing.tight) {
                            HStack(alignment: .firstTextBaseline, spacing: Spacing.tight) {
                                Text(pool.idleFigure)
                                    .font(AppFont.bodyEmphasised.monospacedDigit())
                                    .foregroundStyle(pool.idleTint.legibleText(in: colorScheme))
                                Text("of \(pool.total) idle")
                                    .font(AppFont.supporting.monospacedDigit())
                                    .foregroundStyle(AppColor.textSecondary)
                            }
                            GPUPoolMeter(pool: pool, height: MeterSize.row)
                        }
                    }
                }
                if stats.fleet.isEmpty {
                    OverviewFigureRow(label: "GPUs", help: "No GPU nodes in this snapshot", action: { open(.capacity) }) {
                        Text("none reported")
                            .font(AppFont.supporting)
                            .foregroundStyle(AppColor.textSecondary)
                    }
                }
                OverviewFigureRow(label: "CPU cores", help: "Idle cores on CPU nodes that accept work. GPU nodes' cores are left out: they exist to feed their GPUs.", action: { open(.capacity) }) {
                    if stats.cpuNodesReporting == 0 {
                        Text(missingValuePlaceholder)
                            .font(AppFont.bodyEmphasised)
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: Spacing.tight) {
                            Text(groupedNumber(stats.cpuIdle))
                                .font(AppFont.bodyEmphasised.monospacedDigit())
                            Text("idle of \(groupedNumber(stats.cpuTotal))")
                                .font(AppFont.supporting.monospacedDigit())
                                .foregroundStyle(AppColor.textSecondary)
                        }
                    }
                }
                OverviewFigureRow(label: "Unavailable", help: "Nodes that accept no new work: down, drained or draining, in a maintenance reservation, not responding, or in a state this app does not recognise.", action: { open(.capacity) }) {
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.tight) {
                        Text("\(stats.unavailableNodes)")
                            .font(AppFont.bodyEmphasised.monospacedDigit())
                        Text("of \(groupedNumber(stats.nodeCount)) nodes")
                            .font(AppFont.supporting.monospacedDigit())
                            .foregroundStyle(AppColor.textSecondary)
                    }
                }
            }
            if let storage = stats.fullestStorage {
                OverviewFigureRow(label: storage.label, help: storageHelp(storage), action: { open(.storage) }) {
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.tight) {
                        Text(storageFigure(storage))
                            .font(AppFont.bodyEmphasised.monospacedDigit())
                            // Plain while the space is fine; toned from the
                            // warning threshold (never green).
                            .foregroundStyle(storage.usageTone == .normal ? AppColor.textPrimary : storage.usageTone.color.legibleText(in: colorScheme))
                        Text(storageDetail(storage))
                            .font(AppFont.supporting.monospacedDigit())
                            .foregroundStyle(AppColor.textSecondary)
                            .lineLimit(1)
                    }
                }
            }
        }
    }

    private func open(_ tab: DashboardTab) {
        model.selectCluster(session.id, tab: tab)
    }

    private func jobsText(_ counts: JobQueueCounts) -> String {
        OverviewFormat.jobsText(counts)
    }

    private func storageFigure(_ item: StorageSummary) -> String {
        OverviewFormat.storageFigure(item)
    }

    private func storageDetail(_ item: StorageSummary) -> String {
        OverviewFormat.storageDetail(item)
    }

    private func storageHelp(_ item: StorageSummary) -> String {
        var lines = ["The fullest of \(session.displayName)'s spaces: \(OverviewFormat.usageText(item))"]
        if let caption = OverviewFormat.quotaCaption(item) {
            lines.append(caption)
        }
        if item.kind.isSharedAcrossClusters {
            lines.append("/users is one NFS export mounted on every Leeds cluster: the same quota on each cluster, not a separate allowance.")
        }
        return lines.joined(separator: "\n")
    }
}

/// "Label   figure": a figure that opens its page, with the hover fill.
private struct OverviewFigureRow<Figure: View>: View {
    let label: String
    let help: String
    let action: () -> Void
    @ViewBuilder let figure: Figure

    @State private var isHovered = false

    static var labelWidth: CGFloat { 84 }

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.item) {
                Text(label)
                    .font(AppFont.caption)
                    .foregroundStyle(AppColor.textSecondary)
                    .lineLimit(1)
                    .frame(width: Self.labelWidth, alignment: .leading)
                figure
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(AppSymbol.control)
                    .foregroundStyle(AppColor.textSecondary)
                    .opacity(isHovered ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, Spacing.iconToLabel)
            .padding(.vertical, Spacing.iconToLabel)
            .background {
                if isHovered {
                    RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                        .fill(AppColor.hoverFill)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(AppMotion.selection, value: isHovered)
        .help(help)
        .accessibilityHint("Opens its page")
    }
}

/// Friendly stand-in for a card's figures while there is no snapshot to
/// show. Deliberately shaped like content, not like zeroed metrics, and
/// only as tall as its text.
private struct OverviewCardPlaceholder<Action: View>: View {
    let systemImage: String
    let title: String
    let detail: String
    let showsProgress: Bool
    @ViewBuilder let action: Action

    var body: some View {
        HStack(alignment: .top, spacing: Spacing.group) {
            ZStack {
                Circle()
                    .fill(Color.primary.opacity(Opacity.groupFillStrong))
                if showsProgress {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: systemImage)
                        .font(AppSymbol.placeholder)
                        .foregroundStyle(AppColor.textSecondary)
                }
            }
            .frame(width: 48, height: 48)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: Spacing.item) {
                VStack(alignment: .leading, spacing: Spacing.tight) {
                    Text(title)
                        .font(AppFont.bodyEmphasised)
                    Text(detail)
                        .font(AppFont.caption)
                        .foregroundStyle(AppColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                action
            }
            Spacer(minLength: 0)
        }
        .padding(Spacing.groupLarge)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .groupSurface(padding: 0)
        .accessibilityElement(children: .contain)
    }
}


// MARK: - Layouts

/// Adaptive grid: as many columns of at least `minimumColumnWidth` as fit,
/// rows as tall as their tallest cell, one column when the window is
/// narrow. It proposes the row's height to every cell; the cluster blocks
/// take only their content's height, top-aligned, so a block beside a
/// taller one has no empty band under its last row.
private struct OverviewAdaptiveGrid: Layout {
    var minimumColumnWidth: CGFloat
    var spacing: CGFloat

    private struct Row {
        var indices: Range<Int>
        var height: CGFloat
    }

    private struct Plan {
        var columnWidth: CGFloat
        var rows: [Row]
        var height: CGFloat
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else {
            return .zero
        }
        let width = resolvedWidth(proposal, count: subviews.count)
        return CGSize(width: width, height: plan(width: width, subviews: subviews).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else {
            return
        }
        let plan = plan(width: bounds.width, subviews: subviews)
        var y = bounds.minY
        for row in plan.rows {
            for (column, index) in row.indices.enumerated() {
                let x = bounds.minX + CGFloat(column) * (plan.columnWidth + spacing)
                subviews[index].place(
                    at: CGPoint(x: x, y: y),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(width: plan.columnWidth, height: row.height)
                )
            }
            y += row.height + spacing
        }
    }

    private func resolvedWidth(_ proposal: ProposedViewSize, count: Int) -> CGFloat {
        if let width = proposal.width, width.isFinite {
            return width
        }
        // Ideal size: every cell side by side at the minimum width.
        let columns = CGFloat(count)
        return minimumColumnWidth * columns + spacing * (columns - 1)
    }

    private func plan(width: CGFloat, subviews: Subviews) -> Plan {
        let fitting = Int(((width + spacing) / (minimumColumnWidth + spacing)).rounded(.down))
        let columns = max(1, min(subviews.count, fitting))
        let columnWidth = max((width - spacing * CGFloat(columns - 1)) / CGFloat(columns), 0)
        var rows: [Row] = []
        var start = 0
        while start < subviews.count {
            let indices = start..<min(start + columns, subviews.count)
            let height = indices
                .map { subviews[$0].sizeThatFits(ProposedViewSize(width: columnWidth, height: nil)).height }
                .max() ?? 0
            rows.append(Row(indices: indices, height: height))
            start += columns
        }
        let height = rows.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(rows.count - 1, 0))
        return Plan(columnWidth: columnWidth, rows: rows, height: height)
    }
}

