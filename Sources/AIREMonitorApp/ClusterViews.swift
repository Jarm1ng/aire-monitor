import AppKit
import HPCCore
import SwiftUI

/// Monogram disc in the cluster's identity color. Used wherever data from
/// several clusters could otherwise be confused.
struct ClusterBadge: View {
    let profile: ClusterProfile
    var size: CGFloat = 22

    var body: some View {
        // The desktop widget draws the same badge (HPCDesign).
        MonogramBadge(monogram: profile.monogram, color: profile.accent.color, size: size)
    }
}

/// Compact "● Live" label for a cluster's connection state, in the shared
/// `ClusterPresentation` wording ("Checking", "Loading"), so the pill
/// agrees with the empty states, the sidebar row and the overview card.
struct ConnectionStatePill: View {
    private let label: String
    private let tint: Color
    private let isBusy: Bool

    init(presentation: ClusterPresentation) {
        label = presentation.title
        tint = presentation.tint
        isBusy = presentation.showsProgress
    }

    var body: some View {
        StatusDotLabel(text: label, color: tint, showsProgress: isBusy)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Connection: \(label)")
    }
}

/// "Calder" label with badge, for section headers that need cluster context.
struct ClusterTitle: View {
    let profile: ClusterProfile
    var font: Font = AppFont.bodyEmphasised

    var body: some View {
        HStack(spacing: Spacing.iconToLabel) {
            ClusterBadge(profile: profile, size: 18)
            Text(profile.displayName)
                .font(font)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Confirmed session actions

/// What closing one cluster's ControlMaster would end right now: the
/// session itself (signing in again costs a Duo push) and everything
/// multiplexed over it — running terminal tabs and file transfers.
struct SessionWork: Equatable {
    let clusterID: ClusterID
    let clusterName: String
    var isLive = false
    var runningTerminals = 0
    /// Transfers waiting or running (`TransferItem.isActive`): every scp
    /// rides the same master, and a waiting one would start over a closed
    /// one and fail.
    var activeTransfers = 0

    /// Something besides the bare session would end with the master.
    var hasRunningWork: Bool { runningTerminals > 0 || activeTransfers > 0 }
}

/// A session action that would end live SSH work and so must be confirmed:
/// a reconnect (forced sign-in) replaces the cluster's ControlMaster, and
/// every shell, job-log tail, editor, `srun --pty` and file transfer
/// multiplexed over it dies with it; a disconnect closes it outright; a
/// route change closes every current master, since each route has its own.
///
/// A plain Connect never needs one: `AppModel.signIn(_:)` reuses a healthy
/// master (no teardown, no Duo push), so nothing running can close.
struct SessionActionConfirmation: Identifiable {
    enum Kind: Equatable {
        case reconnect
        /// "Renew all": every cluster, and on the rash route the shared
        /// jump master first, signed in again from scratch.
        case renew
        case disconnect
        /// Switch the connection route to this one.
        case changeRoute(ConnectionRoute)
    }

    let id = UUID()
    let kind: Kind
    /// The clusters whose sessions the action ends, with what runs there.
    let work: [SessionWork]
    /// The route the clusters sign in over afterwards uses the rash jump
    /// host (one more Duo push if its session has closed).
    let usesJumpHost: Bool
    /// A disconnect that also closes the shared rash jump master, because
    /// no other cluster is live, signing in or queued through it
    /// (`AppModel.disconnectLeavesJumpHostUnused`): signing back in then
    /// needs a rash approval as well.
    var closesJumpHost = false

    var clusterIDs: [ClusterID] { work.map(\.clusterID) }
    var clusterNames: [String] { work.map(\.clusterName) }
    var runningTerminals: Int { work.reduce(0) { $0 + $1.runningTerminals } }
    var activeTransfers: Int { work.reduce(0) { $0 + $1.activeTransfers } }

    private var nameList: String {
        Self.join(clusterNames)
    }

    var title: String {
        switch kind {
        case .reconnect: return "Reconnect \(nameList)?"
        case .renew: return "Renew every session?"
        case .disconnect: return "Disconnect \(nameList)?"
        case .changeRoute(let route): return "Switch to the \(route.shortTitle) route?"
        }
    }

    var confirmTitle: String {
        switch kind {
        case .reconnect: return clusterNames.count > 1 ? "Reconnect \(clusterNames.count) clusters" : "Reconnect"
        case .renew: return "Renew"
        case .disconnect: return "Disconnect"
        case .changeRoute: return "Switch route"
        }
    }

    /// Says exactly what the action costs: which sessions end (and the Duo
    /// pushes to get them back), then the terminals that close and the
    /// transfers that stop — named per cluster when several are involved.
    var message: String {
        var lines: [String] = []
        let many = clusterNames.count > 1
        switch kind {
        case .reconnect:
            var duo = many
                ? "Reconnecting replaces the SSH sessions to \(nameList) with fresh sign-ins: one Duo push each, sent one at a time"
                : "Reconnecting replaces the \(nameList) SSH session with a fresh sign-in: one Duo push"
            if usesJumpHost {
                duo += ", plus one for the rash jump host if its session has closed"
            }
            duo += "."
            // A forced sign-in tears the old master down BEFORE it
            // authenticates (hpc_start_target_master.zsh), so "replaces" is
            // not an atomic swap: a missed push loses the session. Said only
            // where there is a session (or work over its master) to lose.
            if work.contains(where: { $0.isLive || $0.hasRunningWork }) {
                duo += many
                    ? " Each old session closes first: a cluster whose push is missed or declined stays signed out."
                    : " The old session closes first: if the push is missed or declined, \(nameList) stays signed out."
            }
            lines.append(duo)
        case .renew:
            let legs = (usesJumpHost ? ["the rash jump host"] : []) + clusterNames
            lines.append(
                "Renewing signs in to \(Self.join(legs)) again from scratch, so every session starts a fresh clock: "
                    + "\(legs.count) Duo push\(legs.count == 1 ? "" : "es"), sent one at a time\(usesJumpHost ? ", rash first" : "")."
            )
            lines.append(
                "Each old session closes first, and with it everything riding on it — terminals here, and `ssh` commands "
                    + "that Terminal or Claude sessions run over the shared sessions (they can simply run again afterwards). "
                    + "A cluster whose push is missed or declined stays signed out."
            )
        case .disconnect:
            if closesJumpHost {
                lines.append(
                    "This ends the SSH session to \(nameList) and the rash jump host session, which no other cluster uses now. "
                        + "Signing in again needs two Duo approvals: one for rash, then one for \(nameList)."
                )
            } else {
                lines.append("This ends the SSH session to \(nameList). Signing in again needs a new Duo approval.")
            }
        case .changeRoute:
            var text = many
                ? "Each route has its own SSH sessions, so switching closes the sessions to \(nameList) now. Signing in again over the new route costs one Duo push each"
                : "Each route has its own SSH sessions, so switching closes the \(nameList) session now. Signing in again over the new route costs one Duo push"
            if usesJumpHost {
                text += ", plus one for the rash jump host if its session has closed"
            }
            lines.append(text + ".")
        }
        let terminals = runningTerminals
        if terminals > 0 {
            lines.append(
                "Open terminals there close: \(terminals) running session\(terminals == 1 ? "" : "s")\(breakdown(\.runningTerminals)), "
                    + "including whatever runs in \(terminals == 1 ? "it" : "them"), such as a shell, a job-log tail, "
                    + "unsaved edits or an srun allocation."
            )
        } else {
            lines.append("Open terminals there would close; none are running now.")
        }
        let transfers = activeTransfers
        if transfers > 0 {
            lines.append(
                "\(transfers == 1 ? "A file transfer" : "\(transfers) file transfers") there stop\(transfers == 1 ? "s" : "") unfinished\(breakdown(\.activeTransfers)); "
                    + "start \(transfers == 1 ? "it" : "them") again after signing in."
            )
        }
        return lines.joined(separator: "\n\n")
    }

    /// " (2 on AIRE, 1 on Calder)" when several clusters are named, so a
    /// total never stands without its parts; empty for a single cluster.
    private func breakdown(_ count: KeyPath<SessionWork, Int>) -> String {
        guard work.count > 1 else {
            return ""
        }
        let parts = work.filter { $0[keyPath: count] > 0 }.map { "\($0[keyPath: count]) on \($0.clusterName)" }
        return parts.isEmpty ? "" : " (\(parts.joined(separator: ", ")))"
    }

    static func join(_ names: [String]) -> String {
        switch names.count {
        case 0: return "no clusters"
        case 1: return names[0]
        case 2: return "\(names[0]) and \(names[1])"
        default: return names.dropLast().joined(separator: ", ") + " and " + (names.last ?? "")
        }
    }

    /// The sessions a route change would end without asking: enabled
    /// clusters that are live, or have a terminal or transfer running over
    /// their master (`ClusterSession.connectionSettingsDidChange` closes
    /// the previous route's master of every enabled cluster).
    static func endedByRouteChange(_ work: [SessionWork]) -> [SessionWork] {
        work.filter { $0.isLive || $0.hasRunningWork }
    }
}

@MainActor
extension AppModel {
    /// What closing each cluster's master would end now, in `ids` order.
    func sessionWork(on ids: [ClusterID]) -> [SessionWork] {
        ids.compactMap { session(for: $0) }.map { session in
            SessionWork(
                clusterID: session.id,
                clusterName: session.displayName,
                isLive: session.isLoggedIn,
                runningTerminals: runningTerminalCount(on: [session.id]),
                activeTransfers: session.files.activity.transfers.filter(\.isActive).count
            )
        }
    }

    /// The Connect buttons' action: a PLAIN sign-in (`signIn(_:)`) to every
    /// target that is not live yet, straight away and without a dialog — a
    /// plain sign-in reuses a healthy master, so even a cached cluster that
    /// still has terminals running over its master loses nothing.
    ///
    /// Returns a reconnect confirmation only when every target is already
    /// live: signing in to a live cluster can only mean replacing its
    /// session, which is never done without asking.
    func signInOrConfirm(_ ids: [ClusterID]) -> SessionActionConfirmation? {
        let targets = Self.signInTargets(ids.compactMap { session(for: $0) })
        guard !targets.isEmpty else {
            return nil
        }
        let notLive = targets.filter { !$0.isLoggedIn }
        guard notLive.isEmpty else {
            signIn(notLive.map(\.id))
            return nil
        }
        return reconnectConfirmation(targets.map(\.id))
    }

    /// The confirmation for a deliberate reconnect ("Reconnect…"): always
    /// asked, live or not, because a reconnect is a forced sign-in that
    /// replaces the master — one Duo push each, open terminals close and
    /// transfers stop. nil when no target can be reconnected (off, or
    /// already signing in).
    func reconnectConfirmation(_ ids: [ClusterID]) -> SessionActionConfirmation? {
        let targets = Self.signInTargets(ids.compactMap { session(for: $0) })
        guard !targets.isEmpty else {
            return nil
        }
        return SessionActionConfirmation(
            kind: .reconnect,
            work: sessionWork(on: targets.map(\.id)),
            usesJumpHost: connectionRoute == .rashJump
        )
    }

    /// The confirmation for "Renew all": every enabled cluster (live or
    /// not) is signed in again from scratch. nil while sign-ins run.
    func renewConfirmation() -> SessionActionConfirmation? {
        guard !isAnyLoginActive else {
            return nil
        }
        let targets = Self.signInTargets(enabledSessions)
        guard !targets.isEmpty else {
            return nil
        }
        return SessionActionConfirmation(
            kind: .renew,
            work: sessionWork(on: targets.map(\.id)),
            usesJumpHost: connectionRoute == .rashJump
        )
    }

    /// Enabled clusters with no sign-in already running or queued.
    private static func signInTargets(_ sessions: [ClusterSession]) -> [ClusterSession] {
        sessions.filter { $0.isEnabled && !$0.isLoggingIn && !$0.isLoginQueued }
    }

    /// Disconnects straight away when only the session itself would end
    /// (the user asked for exactly that), otherwise returns the
    /// confirmation naming the terminals and transfers that would close.
    func disconnectOrConfirm(_ id: ClusterID) -> SessionActionConfirmation? {
        guard let confirmation = disconnectConfirmation(id) else {
            return nil
        }
        guard confirmation.work.contains(where: \.hasRunningWork) else {
            disconnect(id)
            return nil
        }
        return confirmation
    }

    /// What a disconnect of `id` would end now, worded for the dialog —
    /// including whether it closes the shared rash jump master too (the
    /// same rule `disconnect(_:)` applies). nil for an unknown cluster.
    func disconnectConfirmation(_ id: ClusterID) -> SessionActionConfirmation? {
        guard let session = session(for: id), let work = sessionWork(on: [id]).first else {
            return nil
        }
        return SessionActionConfirmation(
            kind: .disconnect,
            work: [work],
            usesJumpHost: connectionRoute == .rashJump,
            closesJumpHost: Self.disconnectLeavesJumpHostUnused(session, among: sessions)
        )
    }

    /// The route picker's setter. Each route has its own ControlMasters, so
    /// switching closes the current one of every enabled cluster: the
    /// switch happens at once only when that ends nothing — no live
    /// session, running terminal or transfer — and otherwise returns the
    /// confirmation naming what closes. Ignored while a sign-in runs (the
    /// picker is locked then, so a flip cannot repoint an in-flight
    /// master).
    func changeRouteOrConfirm(to route: ConnectionRoute) -> SessionActionConfirmation? {
        guard route != connectionRoute, !isAnyLoginActive else {
            return nil
        }
        let ended = SessionActionConfirmation.endedByRouteChange(sessionWork(on: enabledSessions.map(\.id)))
        guard !ended.isEmpty else {
            connectionRoute = route
            return nil
        }
        return SessionActionConfirmation(
            kind: .changeRoute(route),
            work: ended,
            usesJumpHost: route == .rashJump
        )
    }

    /// Runs a confirmed action. The only caller of the forced
    /// `reconnect(_:)` in the views: a replace always goes through a dialog.
    func perform(_ confirmation: SessionActionConfirmation) {
        switch confirmation.kind {
        case .reconnect:
            reconnect(confirmation.clusterIDs)
        case .renew:
            renew(confirmation.clusterIDs)
        case .disconnect:
            for id in confirmation.clusterIDs {
                disconnect(id)
            }
        case .changeRoute(let route):
            // A sign-in that started while the dialog was open keeps the
            // route it was queued with; the picker is locked meanwhile.
            guard !isAnyLoginActive else {
                return
            }
            connectionRoute = route
        }
    }
}

extension View {
    /// Presents a pending `SessionActionConfirmation` and runs it on
    /// confirmation. Every Connect/Reconnect/Disconnect entry point and the
    /// route picker route through this, so none of them can end a live
    /// session, a terminal or a transfer silently.
    func sessionActionConfirmation(_ pending: Binding<SessionActionConfirmation?>, model: AppModel) -> some View {
        sessionActionConfirmation(pending, perform: { model.perform($0) })
    }

    /// The same dialog with the confirm and cancel actions given: the main
    /// window's `SignInFlow`, which asks for a password first when a
    /// confirmed Reconnect or Renew has none to send.
    func sessionActionConfirmation(
        _ pending: Binding<SessionActionConfirmation?>,
        perform: @escaping (SessionActionConfirmation) -> Void,
        cancel: @escaping () -> Void = {}
    ) -> some View {
        confirmationDialog(
            pending.wrappedValue?.title ?? "",
            isPresented: Binding(
                get: { pending.wrappedValue != nil },
                set: { if !$0 { pending.wrappedValue = nil } }
            ),
            titleVisibility: .visible,
            presenting: pending.wrappedValue
        ) { confirmation in
            Button(confirmation.confirmTitle, role: .destructive) {
                pending.wrappedValue = nil
                perform(confirmation)
            }
            Button("Cancel", role: .cancel) {
                pending.wrappedValue = nil
                cancel()
            }
        } message: { confirmation in
            Text(confirmation.message)
        }
    }
}

/// One of a cluster's session actions. The sidebar row's context menu and
/// the toolbar's status popover offer the same list, enabled alike, each
/// calling the same model method through the same confirmation: Connect
/// or Turn On first when they apply (the context menu only), then Pause or
/// Resume, Reconnect…, Disconnect… and Turn Off. Reconnect… always asks
/// (`reconnectConfirmation`); Disconnect… asks when terminals or transfers
/// would close (`disconnectOrConfirm`), both through the window's
/// `SignInFlow`.
struct ClusterSessionCommand: Identifiable {
    enum Kind: Hashable, CaseIterable {
        case connect
        case turnOn
        case pauseOrResume
        case reconnect
        case disconnect
        case turnOff
    }

    let kind: Kind
    /// Title case with the cluster's name, for a menu ("Reconnect Calder…").
    let menuTitle: String
    /// Sentence case, for a button about this cluster ("Reconnect…").
    let buttonTitle: String
    let systemImage: String?
    let help: String?
    let isEnabled: Bool
    /// A divider goes before it in a menu.
    let startsGroup: Bool
    let perform: @MainActor () -> Void

    var id: Kind { kind }

    /// Which actions a cluster offers now, and whether each is enabled: the
    /// rule both lists share, apart from the closures.
    struct Availability: Equatable {
        let kind: Kind
        let isEnabled: Bool
    }

    static func availability(
        primary: ClusterPresentation.Action?,
        includesPrimary: Bool,
        isEnabled: Bool,
        isSigningIn: Bool,
        isAnyLoginActive: Bool
    ) -> [Availability] {
        var list: [Availability] = []
        if includesPrimary {
            switch primary {
            case .connect?:
                list.append(Availability(kind: .connect, isEnabled: true))
            case .turnOn?:
                list.append(Availability(kind: .turnOn, isEnabled: !isAnyLoginActive))
            case .resume?, nil:
                break
            }
        }
        let canAct = !isSigningIn && isEnabled
        list.append(Availability(kind: .pauseOrResume, isEnabled: canAct))
        list.append(Availability(kind: .reconnect, isEnabled: canAct))
        list.append(Availability(kind: .disconnect, isEnabled: canAct))
        list.append(Availability(kind: .turnOff, isEnabled: canAct))
        return list
    }

    @MainActor
    static func commands(
        model: AppModel,
        session: ClusterSession,
        signInFlow: SignInFlow?,
        includesPrimary: Bool
    ) -> [ClusterSessionCommand] {
        let name = session.displayName
        let availability = availability(
            primary: session.presentation.primaryAction,
            includesPrimary: includesPrimary,
            isEnabled: session.isEnabled,
            isSigningIn: session.isLoggingIn || session.isLoginQueued,
            isAnyLoginActive: model.isAnyLoginActive
        )
        let id = session.id
        return availability.map { item in
            switch item.kind {
            case .connect:
                return ClusterSessionCommand(
                    kind: .connect, menuTitle: "Connect to \(name)", buttonTitle: "Connect",
                    systemImage: nil, help: nil, isEnabled: item.isEnabled, startsGroup: false,
                    perform: { signInFlow?.connect([id]) }
                )
            case .turnOn:
                return ClusterSessionCommand(
                    kind: .turnOn, menuTitle: "Turn On \(name) Monitoring", buttonTitle: "Turn on monitoring",
                    systemImage: nil, help: nil, isEnabled: item.isEnabled, startsGroup: false,
                    perform: { session.isEnabled = true }
                )
            case .pauseOrResume:
                let paused = session.isPaused
                return ClusterSessionCommand(
                    kind: .pauseOrResume,
                    menuTitle: paused ? "Resume Monitoring" : "Pause Monitoring",
                    buttonTitle: paused ? "Resume monitoring" : "Pause monitoring",
                    systemImage: paused ? "play.fill" : "pause.fill",
                    help: nil, isEnabled: item.isEnabled, startsGroup: includesPrimary && availability.first?.kind != .pauseOrResume,
                    perform: { session.togglePause() }
                )
            case .reconnect:
                return ClusterSessionCommand(
                    kind: .reconnect, menuTitle: "Reconnect \(name)…", buttonTitle: "Reconnect…",
                    systemImage: "arrow.triangle.2.circlepath",
                    help: "Replace the \(name) SSH session with a fresh sign-in (asks first: one Duo push; open terminals close and file transfers stop)",
                    isEnabled: item.isEnabled, startsGroup: true,
                    perform: { signInFlow?.confirm(model.reconnectConfirmation([id])) }
                )
            case .disconnect:
                return ClusterSessionCommand(
                    kind: .disconnect, menuTitle: "Disconnect \(name)…", buttonTitle: "Disconnect…",
                    systemImage: "bolt.horizontal.circle",
                    help: "End the \(name) SSH session (asks first when terminals or file transfers would close)",
                    isEnabled: item.isEnabled, startsGroup: false,
                    perform: { signInFlow?.confirm(model.disconnectOrConfirm(id)) }
                )
            case .turnOff:
                return ClusterSessionCommand(
                    kind: .turnOff, menuTitle: "Turn Off \(name) Monitoring", buttonTitle: "Turn off monitoring",
                    systemImage: "power", help: nil, isEnabled: item.isEnabled, startsGroup: true,
                    perform: { session.isEnabled = false }
                )
            }
        }
    }
}

/// A cluster's session actions as menu items (the sidebar row's context
/// menu): `ClusterSessionCommand`'s list.
struct ClusterSessionActions: View {
    let model: AppModel
    @ObservedObject var session: ClusterSession
    var includesPrimary = false

    @Environment(\.signInFlow) private var signInFlow

    var body: some View {
        let commands = ClusterSessionCommand.commands(model: model, session: session, signInFlow: signInFlow, includesPrimary: includesPrimary)
        ForEach(commands) { command in
            if command.startsGroup {
                Divider()
            }
            Button {
                command.perform()
            } label: {
                if let image = command.systemImage {
                    Label(command.menuTitle, systemImage: image)
                } else {
                    Text(command.menuTitle)
                }
            }
            .disabled(!command.isEnabled)
            .optionalHelp(command.help)
        }
    }
}

extension View {
    /// A tooltip when there is one; none at all otherwise.
    @ViewBuilder
    func optionalHelp(_ text: String?) -> some View {
        if let text {
            help(text)
        } else {
            self
        }
    }
}

// MARK: - Opening things from outside the dashboard

@MainActor
extension AppModel {
    /// Selects `jobId` on `id`'s Jobs tab and shows it in the inspector
    /// (the notifications' and the menu bar's job rows). A job that left
    /// the queue opens the tab with nothing selected.
    func selectJob(_ jobId: String, on id: ClusterID) {
        guard let session = session(for: id) else {
            return
        }
        session.dashboard.selectedTab = .jobs
        let jobs = session.snapshot?.jobs ?? []
        if jobs.contains(where: { $0.jobId == jobId }) {
            session.dashboard.selectJob(jobId, in: jobs)
            inspector.isPresented = true
        }
        selection = .cluster(id)
    }

    /// The job's cluster on its Terminal tab, tailing the job's stdout
    /// over that cluster's session (the overview's job actions).
    func tailOutput(of job: Job, on id: ClusterID) {
        guard let session = session(for: id) else {
            return
        }
        selectCluster(id, tab: .terminal)
        session.terminals.openTail(job: job, settings: session.settings)
    }

    /// The job's cluster on its Files tab, at the job's working directory.
    func browseWorkDir(of job: Job, on id: ClusterID) {
        guard let session = session(for: id), let workDir = job.workDir, !workDir.isEmpty else {
            return
        }
        selectCluster(id, tab: .files)
        session.files.navigate(to: workDir)
    }

    /// Selects `id`, on `tab` when given.
    func selectCluster(_ id: ClusterID, tab: DashboardTab? = nil) {
        if let tab, let session = session(for: id) {
            session.dashboard.selectedTab = tab
        }
        selection = .cluster(id)
    }

    /// `selectJob` and bring the dashboard forward (the menu bar's job rows).
    /// The window comes first and the job a moment later: an inspector that
    /// opens on a laid-out window grows a narrow window to fit, one that
    /// is open from the first layout would squeeze the page instead.
    func showJob(_ jobId: String, on id: ClusterID) {
        DashboardWindowPresenter.shared.show()
        DispatchQueue.main.async {
            self.selectJob(jobId, on: id)
        }
    }

    func showCluster(_ id: ClusterID, tab: DashboardTab? = nil) {
        selectCluster(id, tab: tab)
        DashboardWindowPresenter.shared.show()
    }
}

/// A `SessionActionConfirmation` asked with an NSAlert, for places that
/// cannot host SwiftUI's confirmationDialog (the menu bar's menu). Return
/// never confirms: the action ends live sessions and costs Duo pushes.
enum SessionActionAlert {
    @MainActor
    static func run(_ confirmation: SessionActionConfirmation, model: AppModel) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = confirmation.title
        alert.informativeText = confirmation.message
        let confirm = alert.addButton(withTitle: confirmation.confirmTitle)
        confirm.keyEquivalent = ""
        confirm.hasDestructiveAction = true
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\u{1b}"
        guard alert.runModal() == .alertFirstButtonReturn else {
            return
        }
        // A sign-in may have started while the alert was open; ask the
        // model again rather than acting on the stale confirmation.
        guard !model.isAnyLoginActive else {
            return
        }
        switch confirmation.kind {
        case .renew:
            if let fresh = model.renewConfirmation() {
                model.perform(fresh)
            }
        default:
            model.perform(confirmation)
        }
    }
}
