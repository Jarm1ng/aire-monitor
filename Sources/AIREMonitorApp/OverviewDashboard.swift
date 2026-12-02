import HPCCore
import AppKit
import SwiftUI

// MARK: - Overview

/// The default landing view: what needs attention, the user's jobs from
/// every cluster in one list, then each cluster's card with its idle
/// capacity and storage.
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

    /// The combined job list is capped until expanded, so the cluster cards
    /// stay within reach and a long array-job backlog does not cost
    /// hundreds of rows on every 10-second refresh.
    @State private var showAllJobs = false
    @State private var confirmation: SessionActionConfirmation?

    static let collapsedJobLimit = 8

    var body: some View {
        // One pass over every session per render; each section below reads
        // from this digest instead of re-filtering the snapshots itself.
        let digest = OverviewDigest(sessions: model.sessions)

        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.groupLarge) {
                header(digest)

                if !digest.attention.isEmpty {
                    OverviewAttentionPanel(lines: digest.attention, onOpen: openCluster)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }

                jobsSection(digest)

                OverviewAdaptiveGrid(minimumColumnWidth: 400, spacing: Spacing.group) {
                    ForEach(model.sessions) { session in
                        ClusterOverviewCard(
                            model: model,
                            session: session,
                            onConnect: { confirmation = model.signInOrConfirm([session.id]) }
                        )
                    }
                }
            }
            .padding(Spacing.pageMargin)
        }
        .animation(AppTheme.smoothEase, value: digest.reporting.count)
        .animation(AppTheme.smoothEase, value: digest.attention.count)
        .animation(AppTheme.smoothEase, value: showAllJobs)
        .sessionActionConfirmation($confirmation, model: model)
    }

    // MARK: Header

    private func header(_ digest: OverviewDigest) -> some View {
        // The subtitle carries relative ages ("updated 12 s ago"); the
        // timeline keeps them ticking between refreshes, and while every
        // cluster is paused or offline, when nothing else repaints the page.
        TimelineView(.periodic(from: .now, by: 15)) { context in
            PageHeader(
                title: "Overview",
                subtitle: digest.summary(now: context.date),
                systemImage: "rectangle.3.group"
            ) {
                refreshAllButton
            }
        }
    }

    private var refreshAllButton: some View {
        Button {
            model.refreshAll()
        } label: {
            HStack(spacing: Spacing.iconToLabel) {
                if model.isAnyRefreshing {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise")
                }
                Text("Refresh all")
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        // Only clusters that can be refreshed: a never-signed-in cluster
        // would just paint "control master is not running" in red.
        .disabled(!model.enabledSessions.contains { $0.presentation.allowsRefresh })
        .keyboardShortcut("r", modifiers: .command)
        .help("Refresh every connected cluster now (⌘R)")
    }

    // MARK: Jobs

    @ViewBuilder
    private func jobsSection(_ digest: OverviewDigest) -> some View {
        VStack(alignment: .leading, spacing: Spacing.group) {
            OverviewJobsHeader(digest: digest)

            if digest.reporting.isEmpty {
                OverviewNotice(
                    systemImage: "list.bullet.rectangle",
                    title: "No job data yet",
                    detail: digest.missing.isEmpty
                        ? "Every cluster is switched off. Turn one on to see your Slurm jobs here."
                        : "Connect to a cluster to see your Slurm jobs here. Nothing is listed until a real snapshot arrives."
                )
            } else if digest.jobs.isEmpty {
                OverviewNotice(
                    systemImage: "checkmark.circle",
                    title: "No jobs in any queue",
                    detail: digest.emptyQueueDetail
                )
            } else {
                let limit = Self.collapsedJobLimit
                let visible = showAllJobs ? digest.jobs : Array(digest.jobs.prefix(limit))
                VStack(spacing: 0) {
                    // Full columns when the window is wide enough; otherwise
                    // two-line rows that keep every field readable.
                    ViewThatFits(in: .horizontal) {
                        OverviewJobsWideTable(entries: visible, onOpen: openJob)
                        OverviewJobsCompactList(entries: visible, onOpen: openJob)
                    }

                    if digest.jobs.count > limit {
                        Divider()
                        Button(digest.jobListToggleTitle(showingAll: showAllJobs, limit: limit)) {
                            showAllJobs.toggle()
                        }
                        .buttonStyle(.link)
                        .font(AppFont.caption)
                        .padding(.vertical, Spacing.item)
                        .help(digest.rowsStandForMoreJobs
                            ? "A queued array remainder is one row standing for all of its tasks, so there are fewer rows than jobs."
                            : "")
                    }
                }
                .groupSurface(padding: Spacing.iconToLabel)
            }
        }
    }

    /// Jumps to the job's own cluster, on its Jobs tab, with the job sheet
    /// open. The dashboard state is set before the selection changes, so the
    /// cluster view already finds the job when it appears and its
    /// `sheet(item:)` presents it straight away.
    private func openJob(_ entry: OverviewJobEntry) {
        model.selectJob(entry.job.jobId, on: entry.profile.id)
    }

    /// Opens a cluster, on `tab` when given.
    private func openCluster(_ id: ClusterID, _ tab: DashboardTab?) {
        model.selectCluster(id, tab: tab)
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

// MARK: - Needs attention

/// The few things worth acting on, one line per cluster, only when there is
/// something to say: storage about to fill, jobs that will not start on
/// their own, a GPU model with no usable node, a failing refresh. Each item
/// opens the tab with the details.
private struct OverviewAttentionPanel: View {
    let lines: [OverviewAttentionLine]
    let onOpen: (ClusterID, DashboardTab?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.group) {
            Label("Needs attention", systemImage: "exclamationmark.circle")
                .font(AppFont.bodyEmphasised)

            ForEach(lines) { line in
                HStack(alignment: .firstTextBaseline, spacing: Spacing.item) {
                    ClusterTitle(profile: line.profile, font: AppFont.bodyEmphasised)
                        .frame(minWidth: 90, alignment: .leading)
                    OverviewFlowLayout(spacing: Spacing.iconToLabel, lineSpacing: Spacing.iconToLabel) {
                        ForEach(line.items) { item in
                            OverviewAttentionChip(item: item) {
                                onOpen(line.profile.id, item.tab)
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .groupSurface()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Needs attention")
    }
}

private struct OverviewAttentionChip: View {
    let item: OverviewAttentionItem
    let action: () -> Void

    @State private var isHovered = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            HStack(spacing: Spacing.iconToLabel) {
                Image(systemName: item.systemImage)
                    .foregroundStyle(item.tone.color)
                Text(item.text)
                    .foregroundStyle(.primary)
            }
            .font(AppFont.caption)
            .lineLimit(1)
            .chipSurface(horizontal: Spacing.item, vertical: Spacing.tight, isHovered: isHovered)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(AppTheme.smoothEase, value: isHovered)
        .help(item.help)
        .accessibilityLabel(item.text)
        .accessibilityHint(item.help)
    }
}

// MARK: - Cluster card

/// One cluster's at-a-glance card: identity, connection state, snapshot age,
/// the headline numbers and its storage. It observes its own session, so it
/// repaints whenever that cluster changes, independently of the page, and
/// computes its figures once per render.
struct ClusterOverviewCard: View {
    /// Used for actions only (selection). Not observed: everything the
    /// card displays comes from `session`.
    let model: AppModel
    @ObservedObject var session: ClusterSession
    /// Connect, routed through the page's confirmation.
    let onConnect: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let presentation = session.presentation
        let snapshot = session.isEnabled ? session.snapshot : nil

        VStack(alignment: .leading, spacing: Spacing.groupLarge) {
            header(presentation)

            if session.isEnabled, let error = session.errorMessage, !error.isEmpty {
                errorLine(error)
            }

            if let snapshot {
                OverviewClusterFigures(
                    profile: session.profile,
                    snapshot: snapshot,
                    stats: OverviewClusterStats(profile: session.profile, snapshot: snapshot, fleet: session.gpuFleet)
                )
            } else {
                placeholder(presentation)
            }

            // Absorbs the slack when the neighbouring card is taller, so
            // the footers line up and the placeholder keeps its own height.
            Spacer(minLength: 0)

            footer(presentation, showsFigures: snapshot != nil)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .groupSurface(padding: Spacing.groupLarge)
        .animation(AppTheme.smoothEase, value: presentation.phase)
        .animation(AppTheme.smoothEase, value: session.snapshot == nil)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(session.displayName) cluster")
    }

    /// The login host the session actually uses: a blank Advanced field
    /// falls back to the profile default, exactly like `settings`.
    private var hostname: String {
        let trimmed = session.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? session.profile.defaultHostname : trimmed
    }

    // MARK: Header

    private func header(_ presentation: ClusterPresentation) -> some View {
        HStack(alignment: .center, spacing: Spacing.group) {
            ClusterBadge(profile: session.profile, size: 38)

            VStack(alignment: .leading, spacing: Spacing.hairline) {
                Text(session.displayName)
                    .font(AppFont.sectionTitle)
                Text(hostname)
                    .font(AppFont.identifier)
                    .foregroundStyle(AppColor.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Text(session.profile.tagline)
                    .font(AppFont.caption)
                    .foregroundStyle(AppColor.textSecondary)
                    .lineLimit(1)
                    .help(session.profile.tagline)
            }

            Spacer(minLength: Spacing.item)

            VStack(alignment: .trailing, spacing: Spacing.iconToLabel) {
                ConnectionStatePill(presentation: presentation)
                if session.isEnabled, let collectedAt = session.snapshot?.collectedAt, !collectedAt.isEmpty {
                    StalenessBadge(collectedAt: collectedAt)
                }
            }
        }
    }

    private func errorLine(_ error: String) -> some View {
        // First line only: full collector/SSH errors can run to many lines
        // and are shown in full on the cluster tab and on hover.
        let firstLine = error
            .split(whereSeparator: \.isNewline)
            .first
            .map(String.init) ?? error
        return Label(firstLine, systemImage: "exclamationmark.triangle.fill")
            .font(AppFont.caption)
            .foregroundStyle(Color.red.legibleText(in: colorScheme))
            .lineLimit(2)
            .help(error)
            .accessibilityLabel("Error")
            .accessibilityValue(error)
    }

    // MARK: Placeholder

    /// Stand-in while there is no snapshot to show: what is happening and
    /// the one action that helps, right under the explanation (not 300 pt
    /// lower in the footer). The pill already names the state, so the title
    /// says what to expect rather than repeating it.
    @ViewBuilder
    private func placeholder(_ presentation: ClusterPresentation) -> some View {
        let name = session.displayName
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
                .disabled(model.isAnyLoginActive)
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
                detail: "Looking for an SSH session to \(hostname) that is already open.",
                showsProgress: true
            ) {
                EmptyView()
            }
        case .paused:
            OverviewCardPlaceholder(
                systemImage: "pause.circle",
                title: "Nothing collected yet",
                detail: "Monitoring is paused before the first snapshot. Resume to start polling \(hostname).",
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
                detail: "Your jobs, idle GPUs and storage from \(hostname) appear after sign-in. No numbers are shown until a real snapshot arrives.",
                showsProgress: false
            ) {
                Button(action: onConnect) {
                    Label("Connect", systemImage: "person.crop.circle.badge.checkmark")
                }
                .buttonStyle(.borderedProminent)
                .help("Sign in to \(name) with the account in the sidebar")
            }
        }
    }

    // MARK: Footer

    private func footer(_ presentation: ClusterPresentation, showsFigures: Bool) -> some View {
        VStack(spacing: Spacing.group) {
            Divider()
            HStack(spacing: Spacing.item) {
                // The status line belongs to the figures, and only when it
                // adds something: while live, "Last refresh 11:30" would just
                // repeat the age badge in the header; a placeholder has
                // already said everything there is to say.
                if showsFigures, presentation.phase != .live {
                    Text(session.isPaused ? session.pausedStatusText : session.statusMessage)
                        .font(AppFont.caption)
                        .foregroundStyle(AppColor.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(session.statusMessage)
                }

                Spacer(minLength: Spacing.item)

                HStack(spacing: Spacing.item) {
                    if showsFigures, let action = presentation.primaryAction {
                        primaryButton(action)
                    }
                    Button {
                        model.selection = .cluster(session.id)
                    } label: {
                        Label("Open dashboard", systemImage: "arrow.up.right.square")
                    }
                    .buttonStyle(.bordered)
                    .help("Show the full \(session.displayName) dashboard")
                }
                .fixedSize()
            }
        }
    }

    @ViewBuilder
    private func primaryButton(_ action: ClusterPresentation.Action) -> some View {
        switch action {
        case .connect:
            Button(action: onConnect) {
                Label("Connect", systemImage: "person.crop.circle.badge.checkmark")
            }
            .buttonStyle(.borderedProminent)
            .help("Sign in to \(session.displayName) with the account in the sidebar")
        case .resume:
            Button {
                session.togglePause()
            } label: {
                Label("Resume", systemImage: "play.fill")
            }
            .buttonStyle(.borderedProminent)
            .help("Resume background refreshes for \(session.displayName)")
        case .turnOn:
            Button {
                session.isEnabled = true
            } label: {
                Label("Turn on", systemImage: "power")
            }
            .buttonStyle(.borderedProminent)
            .help("Start monitoring \(session.displayName)")
        }
    }
}

/// Friendly stand-in for a card's figures while there is no snapshot to
/// show. Deliberately shaped like content, not like zeroed metrics, and
/// only as tall as its text: the card's spacer takes any slack.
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
        .frame(maxWidth: .infinity, minHeight: 120, alignment: .topLeading)
        .groupSurface(padding: 0)
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Card figures

private struct OverviewClusterFigures: View {
    let profile: ClusterProfile
    let snapshot: ClusterSnapshot
    let stats: OverviewClusterStats

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.group) {
            Grid(horizontalSpacing: Spacing.item, verticalSpacing: Spacing.item) {
                GridRow {
                    jobsTile
                    OverviewGPUTile(stats: stats)
                }
                GridRow {
                    cpuTile
                    nodesTile
                }
            }
            // Ideal height only: when this card is stretched to match a
            // taller neighbour, the slack goes to the card's spacer instead
            // of inflating the tiles.
            .fixedSize(horizontal: false, vertical: true)

            OverviewFlowLayout(spacing: Spacing.iconToLabel, lineSpacing: Spacing.iconToLabel) {
                if let walltime = stats.walltime {
                    InfoChip(
                        label: "Max walltime",
                        value: walltime.display,
                        systemImage: "hourglass"
                    )
                    .help(walltime.detail)
                }
                InfoChip(
                    label: "Partitions",
                    value: "\(stats.partitionCount)",
                    systemImage: "square.grid.2x2"
                )
                if !snapshot.warnings.isEmpty {
                    InfoChip(
                        label: "Collector warnings",
                        value: "\(snapshot.warnings.count)",
                        systemImage: "exclamationmark.triangle",
                        tone: .warning
                    )
                    .help(snapshot.warnings.joined(separator: "\n"))
                }
            }

            storageSection
        }
    }

    // MARK: Tiles

    private var jobsTile: some View {
        let counts = stats.counts
        var caption = "\(counts.pending) pending"
        if counts.held > 0 {
            caption += " · \(counts.held) held"
        }
        if counts.other > 0 {
            caption += " · \(counts.other) other"
        }
        return OverviewStatTile(
            title: "My jobs",
            systemImage: "list.bullet.rectangle",
            value: "\(counts.running)",
            valueColor: AppColor.idle,
            unit: "running",
            caption: caption,
            help: "Array backlogs count every queued task."
        ) {
            SegmentedMeter(
                segments: [
                    MeterSegment(id: "Running", value: counts.running, color: AppColor.idle),
                    MeterSegment(id: "Pending", value: counts.pending, color: .orange),
                    // Grey, as on the Jobs tab's queue mix: a held job will
                    // not start, and yellow is the Suspended colour.
                    MeterSegment(id: "Held", value: counts.held, color: .gray),
                    MeterSegment(id: "Other", value: counts.other, color: Color.secondary.opacity(Opacity.dimmed))
                ],
                height: MeterSize.primary
            )
        }
    }

    @ViewBuilder
    private var cpuTile: some View {
        if stats.cpuNodesReporting == 0 {
            OverviewStatTile(
                title: "Idle CPU cores",
                systemImage: "cpu",
                value: missingValuePlaceholder,
                unit: nil,
                caption: stats.nodeCount == 0 ? "No node data in this snapshot" : "No available CPU nodes reported"
            ) {
                SegmentedMeter(segments: [], height: MeterSize.primary)
            }
        } else {
            OverviewStatTile(
                title: "Idle CPU cores",
                systemImage: "cpu",
                value: stats.cpuIdle.formatted(),
                valueColor: stats.cpuIdle > 0 ? AppColor.idle : .orange,
                unit: "of \(stats.cpuTotal.formatted())",
                caption: "on \(stats.cpuNodesReporting) available CPU node\(stats.cpuNodesReporting == 1 ? "" : "s")",
                help: "Cores on CPU nodes that accept work. GPU nodes' cores are left out: they exist to feed their GPUs."
            ) {
                SegmentedMeter(
                    segments: [
                        MeterSegment(id: "Idle", value: stats.cpuIdle, color: AppColor.idle),
                        MeterSegment(id: "Busy", value: max(stats.cpuTotal - stats.cpuIdle, 0), color: AppColor.inUse)
                    ],
                    height: MeterSize.primary
                )
            }
        }
    }

    private var nodesTile: some View {
        let unavailable = stats.unavailableNodes
        return OverviewStatTile(
            title: "Unavailable nodes",
            systemImage: unavailable > 0 ? "exclamationmark.triangle" : "checkmark.seal",
            tone: unavailable > 0 ? StatusTone.warning.color : StatusTone.normal.color,
            value: stats.nodeCount == 0 ? missingValuePlaceholder : "\(unavailable)",
            unit: stats.nodeCount == 0 ? nil : "of \(stats.nodeCount)",
            caption: stats.nodeCount == 0
                ? "No node data in this snapshot"
                : (unavailable > 0 ? "Down, drained or in maintenance" : "Every node accepts work"),
            help: "Nodes that accept no new work: down, drained or draining, in a maintenance reservation, not responding, or in a state this app does not recognise."
        ) {
            SegmentedMeter(
                segments: [
                    MeterSegment(id: "Available", value: stats.nodeCount - unavailable, color: StatusTone.normal.color),
                    MeterSegment(id: "Unavailable", value: unavailable, color: AppColor.unavailable)
                ],
                height: MeterSize.primary
            )
        }
    }

    // MARK: Storage

    private var storageSection: some View {
        let storage = snapshot.sortedStorage
        return VStack(alignment: .leading, spacing: Spacing.group) {
            HStack(alignment: .firstTextBaseline) {
                Label("Storage", systemImage: "internaldrive")
                    .font(AppFont.bodyEmphasised)
                Spacer()
                Text(storage.count == 1 ? "1 space" : "\(storage.count) spaces")
                    .font(AppFont.caption)
                    .foregroundStyle(AppColor.textSecondary)
            }

            if storage.isEmpty {
                Text("No storage figures in this snapshot yet.")
                    .font(AppFont.caption)
                    .foregroundStyle(AppColor.textSecondary)
            } else {
                ForEach(storage) { item in
                    OverviewStorageRow(item: item)
                }
            }
        }
        .groupSurface(padding: Spacing.group)
    }
}

// MARK: - GPU tile

/// Idle GPUs, per model. One pool reads like the other tiles ("1 of 84"
/// idle L40S); several pools get one row each — an idle L40 is not an idle
/// H200, so they are never added into one "H200 + L40" figure.
private struct OverviewGPUTile: View {
    let stats: OverviewClusterStats

    var body: some View {
        let fleet = stats.fleet
        if stats.nodeCount == 0 {
            OverviewStatTile(
                title: "Idle GPUs",
                systemImage: "memorychip",
                value: missingValuePlaceholder,
                unit: nil,
                caption: "No node data in this snapshot"
            ) {
                SegmentedMeter(segments: [], height: MeterSize.primary)
            }
        } else if fleet.isEmpty {
            OverviewStatTile(
                title: "Idle GPUs",
                systemImage: "memorychip",
                value: "None",
                unit: nil,
                caption: "No GPU nodes reported"
            ) {
                SegmentedMeter(segments: [], height: MeterSize.primary)
            }
        } else if fleet.pools.count == 1, let pool = fleet.primary {
            OverviewStatTile(
                title: "Idle \(pool.label) GPUs",
                systemImage: "memorychip",
                value: pool.idleFigure,
                valueColor: pool.idleTint,
                unit: "of \(pool.total)",
                caption: pool.capacityCaption,
                help: pool.breakdownHelp
            ) {
                GPUPoolMeter(pool: pool, height: MeterSize.primary)
            }
        } else {
            OverviewGPUPoolsTile(fleet: fleet)
        }
    }
}

/// Several GPU models on one cluster (Calder's H200s next to a few L40s):
/// one row per model, largest pool first. Each row carries the figures the
/// single-pool tile does — idle of total, and every other GPU by why
/// (`GPUPool.capacityCaption`: in use · stranded · unavailable · unknown) —
/// beside the figure when the tile is wide enough, otherwise on a line of
/// its own under the meter. All rows switch together, so they stay aligned,
/// and no figure is ever dropped to make room.
private struct OverviewGPUPoolsTile: View {
    let fleet: GPUFleet

    private static let maximumRows = 3

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shown = Array(fleet.pools.prefix(Self.maximumRows))
        let hidden = fleet.pools.count - shown.count
        VStack(alignment: .leading, spacing: Spacing.iconToLabel) {
            HStack(spacing: Spacing.iconToLabel) {
                Image(systemName: "memorychip")
                    .font(AppFont.caption.weight(.semibold))
                    .foregroundStyle(AppColor.textSecondary)
                Text("Idle GPUs by model")
                    .font(AppFont.caption)
                    .foregroundStyle(AppColor.textSecondary)
                    .lineLimit(1)
            }
            ViewThatFits(in: .horizontal) {
                rows(shown, captionBeside: true)
                rows(shown, captionBeside: false)
            }
            if hidden > 0 {
                Text("+\(hidden) more model\(hidden == 1 ? "" : "s")")
                    .font(AppFont.caption)
                    .foregroundStyle(AppColor.textSecondary)
                    .help(fleet.pools.dropFirst(shown.count).map(\.idleFigureSummary).joined(separator: "\n"))
            }
        }
        .padding(Spacing.group)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .groupSurface(padding: 0)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Idle GPUs by model")
    }

    private func rows(_ pools: [GPUPool], captionBeside: Bool) -> some View {
        VStack(alignment: .leading, spacing: captionBeside ? Spacing.iconToLabel : Spacing.item) {
            ForEach(pools) { pool in
                row(pool, captionBeside: captionBeside)
            }
        }
    }

    private func row(_ pool: GPUPool, captionBeside: Bool) -> some View {
        VStack(alignment: .leading, spacing: Spacing.tight) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.tight) {
                Text(pool.label)
                    .font(AppFont.caption.weight(.semibold))
                    .frame(minWidth: 38, alignment: .leading)
                Text(pool.idleFigure)
                    .font(AppFont.bodyEmphasised.monospacedDigit())
                    .foregroundStyle(pool.idleTint.legibleText(in: colorScheme))
                Text("of \(pool.total)")
                    .font(AppFont.caption.monospacedDigit())
                    .foregroundStyle(AppColor.textSecondary)
                if captionBeside {
                    Spacer(minLength: Spacing.item)
                    caption(pool)
                        .fixedSize()
                }
            }
            GPUPoolMeter(pool: pool, height: MeterSize.row)
            if !captionBeside {
                caption(pool)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .help(pool.breakdownHelp)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(pool.label) GPUs")
        .accessibilityValue("\(pool.idleSpokenSummary); \(pool.capacityCaption)")
    }

    private func caption(_ pool: GPUPool) -> some View {
        Text(pool.capacityCaption)
            .font(AppFont.caption.monospacedDigit())
            .foregroundStyle(AppColor.textSecondary)
    }
}

/// One pool's GPUs split into idle (startable), in use, stranded,
/// unavailable and unknown, in the shared capacity colours. Shared by the
/// overview tiles and the menu bar's GPU rows, so a pool looks the same on
/// both.
struct GPUPoolMeter: View {
    let pool: GPUPool
    var height: CGFloat = MeterSize.primary

    var body: some View {
        SegmentedMeter(
            segments: [
                MeterSegment(id: "Idle", value: pool.idle, color: AppColor.idle),
                MeterSegment(id: "In use", value: pool.allocated, color: AppColor.inUse),
                MeterSegment(id: "Stranded", value: pool.stranded, color: AppColor.stranded),
                MeterSegment(id: "Unavailable", value: pool.unavailable, color: AppColor.unavailable),
                MeterSegment(id: "Unknown", value: pool.unknown, color: AppColor.unknown)
            ],
            height: height
        )
    }
}

/// Compact metric inside a cluster card: a group, so inside the card it
/// draws no chrome of its own.
private struct OverviewStatTile<Accessory: View>: View {
    let title: String
    let systemImage: String
    /// The status colour of the icon (and the figure), when the tile states
    /// a status; nil for a plain figure.
    var tone: Color?
    let value: String
    /// Colour of the headline number: the colour of the meter segment it
    /// counts (green for idle), so number and bar never disagree. Defaults
    /// to the tone, then to the primary colour.
    var valueColor: Color?
    let unit: String?
    let caption: String
    var help: String?
    @ViewBuilder let accessory: Accessory

    @Environment(\.colorScheme) private var colorScheme

    init(
        title: String,
        systemImage: String,
        tone: Color? = nil,
        value: String,
        valueColor: Color? = nil,
        unit: String?,
        caption: String,
        help: String? = nil,
        @ViewBuilder accessory: () -> Accessory
    ) {
        self.title = title
        self.systemImage = systemImage
        self.tone = tone
        self.value = value
        self.valueColor = valueColor
        self.unit = unit
        self.caption = caption
        self.help = help
        self.accessory = accessory()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.tight) {
            HStack(spacing: Spacing.iconToLabel) {
                Image(systemName: systemImage)
                    .font(AppFont.caption.weight(.semibold))
                    .foregroundStyle(tone ?? AppColor.textSecondary)
                Text(title)
                    .font(AppFont.caption)
                    .foregroundStyle(AppColor.textSecondary)
                    .lineLimit(1)
            }
            HStack(alignment: .firstTextBaseline, spacing: Spacing.tight) {
                Text(value)
                    .font(AppFont.sectionTitle.monospacedDigit())
                    .foregroundStyle((valueColor ?? tone ?? Color.primary).legibleText(in: colorScheme))
                if let unit {
                    Text(unit)
                        .font(AppFont.caption.monospacedDigit())
                        .foregroundStyle(AppColor.textSecondary)
                        .lineLimit(1)
                }
            }
            accessory
            Text(caption)
                .font(AppFont.caption)
                .foregroundStyle(AppColor.textSecondary)
                .lineLimit(1)
        }
        .padding(Spacing.group)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .groupSurface(padding: 0)
        .animation(AppTheme.softSpring, value: value)
        .help(help ?? "")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue([value, unit, caption].compactMap { $0 }.joined(separator: ", "))
    }
}

/// One storage space: usage bar, used/limit, and what kind of quota governs
/// it. The bar and percentage take the shared storage tone (`usageTone`:
/// 75 % warning, 90 % critical, over quota critical); the icon keeps the
/// storage kind's identity colour. The
/// home row says it is shared, because the same /users quota appears on
/// every cluster's card and must not be read as two separate allowances.
private struct OverviewStorageRow: View {
    let item: StorageSummary

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let kind = item.kind
        let percent = OverviewFormat.usedPercent(item)
        // The Storage tab's rule: over quota, or space or file count past
        // the shared thresholds, whichever is closer to its limit.
        let tone = item.usageTone
        let quotaCaption = OverviewFormat.quotaCaption(item)

        VStack(alignment: .leading, spacing: Spacing.iconToLabel) {
            HStack(alignment: .top, spacing: Spacing.item) {
                Image(systemName: kind.systemImage)
                    .font(AppFont.bodyEmphasised)
                    .foregroundStyle(AppColor.textSecondary)
                    .frame(width: 20)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: Spacing.hairline) {
                    HStack(spacing: Spacing.iconToLabel) {
                        Text(item.label)
                            .font(AppFont.bodyEmphasised)
                        if item.overQuota == true {
                            StatusDotLabel(text: "Over quota", color: StatusTone.critical.color)
                        }
                    }
                    HStack(spacing: Spacing.iconToLabel) {
                        if let quotaCaption {
                            Text(quotaCaption)
                        }
                        if kind.isSharedAcrossClusters {
                            Label("shared by all clusters", systemImage: "link")
                        }
                    }
                    .font(AppFont.caption)
                    .foregroundStyle(AppColor.textSecondary)
                    .lineLimit(1)
                }

                Spacer(minLength: Spacing.item)

                VStack(alignment: .trailing, spacing: Spacing.hairline) {
                    Text(OverviewFormat.usageText(item))
                        .font(AppFont.caption.monospacedDigit().weight(.semibold))
                        .lineLimit(1)
                    HStack(spacing: Spacing.tight) {
                        if tone == .warning || tone == .critical {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(AppFont.caption)
                                .foregroundStyle(tone.color)
                                .accessibilityHidden(true)
                        }
                        Text(percentText(percent))
                            .font(AppFont.caption.monospacedDigit().weight(.medium))
                            .foregroundStyle(tone == .normal || tone == .unavailable
                                ? AppColor.textSecondary
                                : tone.color.legibleText(in: colorScheme))
                    }
                }
            }

            CapsuleMeter(fraction: percent.map { $0 / 100 }, color: tone.color, height: MeterSize.row)
        }
        .help(helpText(quotaCaption: quotaCaption))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(item.label) storage")
        .accessibilityValue(accessibilityValue(percent: percent, quotaCaption: quotaCaption))
    }

    private func helpText(quotaCaption: String?) -> String {
        var lines = [item.path.isEmpty ? item.label : item.path]
        if let quotaCaption {
            lines.append(quotaCaption)
        }
        if item.kind.isSharedAcrossClusters {
            lines.append("/users is one NFS export mounted on every Leeds cluster: this is the same quota on each cluster's card, not a separate allowance.")
        }
        return lines.joined(separator: "\n")
    }

    private func accessibilityValue(percent: Double?, quotaCaption: String?) -> String {
        var parts = [OverviewFormat.usageText(item)]
        if let percent {
            parts.append("\(Int(percent.rounded())) percent used")
        }
        if let quotaCaption {
            parts.append(quotaCaption)
        }
        if item.kind.isSharedAcrossClusters {
            parts.append("shared by all clusters")
        }
        if item.overQuota == true {
            parts.append("over quota")
        }
        return parts.joined(separator: ", ")
    }
}

// MARK: - Combined jobs

private struct OverviewJobsHeader: View {
    let digest: OverviewDigest

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.item) {
            HStack(alignment: .firstTextBaseline) {
                Text("My jobs across clusters")
                    .font(AppFont.sectionTitle)
                Spacer()
                Text(digest.jobsSubtitle)
                    .font(AppFont.caption.monospacedDigit())
                    .foregroundStyle(AppColor.textSecondary)
            }
            // What the list covers, per cluster, so a missing cluster is
            // visibly missing rather than silently contributing zero jobs.
            OverviewFlowLayout(spacing: Spacing.iconToLabel, lineSpacing: Spacing.iconToLabel) {
                ForEach(digest.reporting) { report in
                    OverviewClusterTag(
                        profile: report.profile,
                        text: report.counts.total == 1 ? "1 job" : "\(report.counts.total) jobs",
                        note: report.isLive ? nil : "cached",
                        isMuted: false
                    )
                }
                ForEach(digest.missing) { cluster in
                    OverviewClusterTag(
                        profile: cluster.profile,
                        text: cluster.tagText,
                        note: nil,
                        isMuted: true
                    )
                }
                ForEach(digest.disabled) { profile in
                    OverviewClusterTag(profile: profile, text: "monitoring off", note: nil, isMuted: true)
                }
            }
        }
    }
}

private struct OverviewClusterTag: View {
    let profile: ClusterProfile
    let text: String
    let note: String?
    let isMuted: Bool

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: Spacing.iconToLabel) {
            ClusterBadge(profile: profile, size: 16)
            Text(profile.displayName)
                .fontWeight(.semibold)
            Text(text)
                .foregroundStyle(AppColor.textSecondary)
                .monospacedDigit()
            if let note {
                Text(note)
                    .foregroundStyle(Color.orange.legibleText(in: colorScheme))
            }
        }
        .font(AppFont.caption)
        .padding(.leading, Spacing.tight)
        .padding(.trailing, Spacing.item)
        .padding(.vertical, Spacing.tight)
        .background(AppColor.groupFill(in: colorScheme), in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
        .opacity(isMuted ? Opacity.solid : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(profile.displayName)
        .accessibilityValue([text, note].compactMap { $0 }.joined(separator: ", "))
    }
}

extension OverviewJobEntry {
    var partitionIcon: String {
        isGPU ? PartitionRole.gpu.systemImage : PartitionRole.cpu.systemImage
    }

    /// Partition names are neutral; the GPU or CPU symbol tells them apart.
    var partitionColor: Color {
        AppColor.textSecondary
    }
}

/// Column geometry shared by the wide table's header and rows. The flexible
/// columns declare an ideal width so `ViewThatFits` can judge the table by
/// a stable width instead of by whatever the longest job name happens to be.
private enum OverviewJobColumn {
    static let cluster: CGFloat = 92
    static let jobID: CGFloat = 104
    static let state: CGFloat = 104
    static let partition: CGFloat = 150
    static let time: CGFloat = 150
    static let flexibleMinimum: CGFloat = 110
    static let flexibleIdeal: CGFloat = 150
    static let spacing: CGFloat = Spacing.item
}

private struct OverviewJobsWideTable: View {
    let entries: [OverviewJobEntry]
    let onOpen: @MainActor (OverviewJobEntry) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: OverviewJobColumn.spacing) {
                Text("Cluster")
                    .frame(width: OverviewJobColumn.cluster, alignment: .leading)
                Text("Job ID")
                    .frame(width: OverviewJobColumn.jobID, alignment: .leading)
                Text("Name")
                    .frame(
                        minWidth: OverviewJobColumn.flexibleMinimum,
                        idealWidth: OverviewJobColumn.flexibleIdeal,
                        maxWidth: .infinity,
                        alignment: .leading
                    )
                Text("State")
                    .frame(width: OverviewJobColumn.state, alignment: .leading)
                Text("Partition")
                    .frame(width: OverviewJobColumn.partition, alignment: .leading)
                Text("Time")
                    .frame(width: OverviewJobColumn.time, alignment: .leading)
                Text("Nodes / reason")
                    .frame(
                        minWidth: OverviewJobColumn.flexibleMinimum,
                        idealWidth: OverviewJobColumn.flexibleIdeal,
                        maxWidth: .infinity,
                        alignment: .leading
                    )
            }
            .font(AppFont.caption.weight(.semibold))
            .foregroundStyle(AppColor.textSecondary)
            .lineLimit(1)
            .padding(.horizontal, Spacing.group)
            .padding(.vertical, Spacing.iconToLabel)
            .accessibilityHidden(true)

            Divider()

            ForEach(entries) { entry in
                OverviewJobRowButton(entry: entry, onOpen: onOpen) {
                    OverviewJobWideRow(entry: entry)
                }
                if entry.id != entries.last?.id {
                    Divider()
                        .opacity(Opacity.partial)
                }
            }
        }
    }
}

private struct OverviewJobWideRow: View {
    let entry: OverviewJobEntry

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: OverviewJobColumn.spacing) {
            HStack(spacing: Spacing.iconToLabel) {
                ClusterBadge(profile: entry.profile, size: 18)
                Text(entry.profile.displayName)
                    .font(AppFont.bodyEmphasised)
                    .lineLimit(1)
            }
            .frame(width: OverviewJobColumn.cluster, alignment: .leading)

            Text(entry.job.displayJobID)
                .font(AppFont.body.monospacedDigit())
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: OverviewJobColumn.jobID, alignment: .leading)

            Text(entry.job.name)
                .font(AppFont.bodyEmphasised)
                .lineLimit(1)
                .frame(
                    minWidth: OverviewJobColumn.flexibleMinimum,
                    idealWidth: OverviewJobColumn.flexibleIdeal,
                    maxWidth: .infinity,
                    alignment: .leading
                )

            StatePill(job: entry.job)
                .frame(width: OverviewJobColumn.state, alignment: .leading)

            Label(entry.job.partition, systemImage: entry.partitionIcon)
                .font(AppFont.caption)
                .foregroundStyle(entry.partitionColor.legibleText(in: colorScheme))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: OverviewJobColumn.partition, alignment: .leading)

            Text(entry.timeText)
                .font(AppFont.caption.monospacedDigit())
                .lineLimit(1)
                .frame(width: OverviewJobColumn.time, alignment: .leading)

            Text(entry.placementText)
                .font(AppFont.caption)
                .foregroundStyle(AppColor.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(
                    minWidth: OverviewJobColumn.flexibleMinimum,
                    idealWidth: OverviewJobColumn.flexibleIdeal,
                    maxWidth: .infinity,
                    alignment: .leading
                )
        }
        .padding(.horizontal, Spacing.group)
        .padding(.vertical, Spacing.iconToLabel)
    }
}

private struct OverviewJobsCompactList: View {
    let entries: [OverviewJobEntry]
    let onOpen: @MainActor (OverviewJobEntry) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ForEach(entries) { entry in
                OverviewJobRowButton(entry: entry, onOpen: onOpen) {
                    OverviewJobCompactRow(entry: entry)
                }
                if entry.id != entries.last?.id {
                    Divider()
                        .opacity(Opacity.partial)
                }
            }
        }
    }
}

private struct OverviewJobCompactRow: View {
    let entry: OverviewJobEntry

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.tight) {
            HStack(spacing: Spacing.item) {
                ClusterBadge(profile: entry.profile, size: 18)
                Text(entry.profile.displayName)
                    .font(AppFont.caption.weight(.semibold))
                Text(entry.job.displayJobID)
                    .font(AppFont.caption.monospacedDigit())
                    .foregroundStyle(AppColor.textSecondary)
                    .lineLimit(1)
                Text(entry.job.name)
                    .font(AppFont.bodyEmphasised)
                    .lineLimit(1)
                Spacer(minLength: Spacing.item)
                StatePill(job: entry.job)
            }
            HStack(spacing: Spacing.group) {
                Label(entry.job.partition, systemImage: entry.partitionIcon)
                    .foregroundStyle(entry.partitionColor.legibleText(in: colorScheme))
                Label(entry.timeText, systemImage: "clock")
                    .monospacedDigit()
                Text(entry.placementText)
                    .foregroundStyle(AppColor.textSecondary)
                    .truncationMode(.tail)
            }
            .font(AppFont.caption)
            .foregroundStyle(AppColor.textSecondary)
            .lineLimit(1)
            .padding(.leading, Spacing.section)
        }
        .padding(.horizontal, Spacing.group)
        .padding(.vertical, Spacing.iconToLabel)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Clickable wrapper shared by both row layouts: the hover fill, a context
/// menu, and one combined accessibility element.
private struct OverviewJobRowButton<Content: View>: View {
    let entry: OverviewJobEntry
    let onOpen: @MainActor (OverviewJobEntry) -> Void
    @ViewBuilder let content: Content

    @State private var isHovered = false

    var body: some View {
        Button {
            onOpen(entry)
        } label: {
            content
                .background(
                    RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                        .fill(isHovered ? AppColor.hoverFill : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            // Visual state only — see JobCard for why no NSCursor push.
            isHovered = hovering
        }
        .animation(AppTheme.smoothEase, value: isHovered)
        .contextMenu {
            Button("Open in \(entry.profile.displayName) dashboard") {
                onOpen(entry)
            }
            Button("Copy job ID") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(entry.job.jobId, forType: .string)
            }
        }
        .help("Open \(entry.profile.displayName) job \(entry.job.displayJobID) in its dashboard")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(entry.profile.displayName) job \(entry.job.displayJobID), \(entry.job.name)")
        .accessibilityValue(
            "\(entry.stateLabel), partition \(entry.job.partition), \(entry.timeText)"
                + (entry.isFromLiveSession ? "" : ", from cached data")
        )
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Opens the job in the \(entry.profile.displayName) dashboard")
    }
}

// MARK: - Layouts

/// Adaptive grid whose cells in a row share the row's height. `LazyVGrid`
/// sizes each cell to its own content, which leaves side-by-side cluster
/// cards ragged; this proposes the tallest height in the row to every
/// cell, so cards with flexible frames line up, and still stacks into one
/// column when the window is narrow.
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

/// Left-aligned wrapping row for chips, so a narrow card wraps its chips
/// onto a second line instead of clipping them.
private struct OverviewFlowLayout: Layout {
    var spacing: CGFloat
    var lineSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? .infinity
        let frames = arrange(maxWidth: maxWidth, subviews: subviews)
        let width = frames.map(\.maxX).max() ?? 0
        let height = frames.map(\.maxY).max() ?? 0
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = arrange(maxWidth: bounds.width, subviews: subviews)
        for (index, frame) in frames.enumerated() {
            subviews[index].place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(frame.size)
            )
        }
    }

    private func arrange(maxWidth: CGFloat, subviews: Subviews) -> [CGRect] {
        var frames: [CGRect] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
        return frames
    }
}
