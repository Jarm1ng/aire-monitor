import HPCCore
import SwiftUI

// MARK: - What the bar shows

/// The session bar at the bottom of the sidebar: the account and route,
/// one line per session, automatic sign-in, and Connect or the running
/// sign-in. A pure function of the model's state (`Input`), so every state
/// the old Sessions card showed is covered by a unit test.
struct SessionBarPresentation: Equatable {
    struct Line: Equatable, Identifiable {
        enum Tone: Equatable {
            case live
            /// Up long enough that a renewal is worth it.
            case aging
            case dropped
            case idle
        }

        let id: String
        let name: String
        /// "up 10 h 49 min", "dropped 14:05 · sign in to continue".
        let detail: String
        let tone: Tone
        /// The whole story, for the tooltip: the line truncates.
        let help: String
    }

    enum AutoConnectAction: Equatable {
        case signInNow
        case allowNow

        var title: String {
            switch self {
            case .signInNow: return "Sign In Now"
            case .allowNow: return "Allow now"
            }
        }

        var help: String {
            switch self {
            case .signInNow:
                return "Sign every dropped cluster in again with the saved password: one Duo push each, to approve on your phone."
            case .allowNow:
                return SessionsSettingsText.allowNowHelp
            }
        }
    }

    struct AutoConnect: Equatable {
        let text: String
        let isWarning: Bool
        /// The one action that applies, if any.
        let action: AutoConnectAction?
    }

    struct SigningIn: Equatable {
        /// What to do now: "Approve the Duo push on your phone when it
        /// arrives."
        let step: String
        /// "AIRE", or "AIRE, then Calder" while another waits.
        let clusters: String
    }

    /// "user1", or "No account yet".
    let account: String
    /// "Direct (VPN)", "rash jump".
    let route: String
    let lines: [Line]
    let autoConnect: AutoConnect
    /// Connect, when an enabled cluster needs a sign-in and none is running.
    let showsConnect: Bool
    let signingIn: SigningIn?
    /// An app-level problem (a project root, the widget build, a cache that
    /// cannot be written), until it is fixed or dismissed.
    let appError: String?

    struct Input {
        struct Cluster {
            let id: String
            let name: String
            let isLive: Bool
            /// When its shared session was signed in; nil when unknown.
            let since: Date?
            let isSigningIn: Bool
            /// Why it is not live, when it dropped on its own.
            let drop: SessionDropNote?
        }

        struct Jump {
            let name: String
            let since: Date?
        }

        var username: String
        var route: ConnectionRoute
        /// The shared rash jump session, while it is live.
        var jump: Jump?
        /// The enabled clusters, in order.
        var clusters: [Cluster]
        var signingIn: SigningIn?
        var needsConnect: Bool
        var reconnectAutomatically: Bool
        /// While away mode is on: what it says (`MenuBarAwaySignIn`).
        var away: MenuBarAwaySignIn?
        /// Automatic sign-in waits for the user; why.
        var stopPhrase: String?
        var offersSignInNow: Bool
        var offersKeychainAllow: Bool
        var appError: String?
        var now: Date
    }

    init(_ input: Input) {
        let user = input.username.trimmingCharacters(in: .whitespacesAndNewlines)
        account = user.isEmpty ? "No account yet" : user
        route = input.route.shortTitle

        var lines: [Line] = []
        if let jump = input.jump {
            lines.append(Self.liveLine(id: "jump", name: jump.name, since: jump.since, now: input.now, isJump: true))
        }
        for cluster in input.clusters {
            if cluster.isLive {
                lines.append(Self.liveLine(id: cluster.id, name: cluster.name, since: cluster.since, now: input.now, isJump: false))
            } else if cluster.isSigningIn {
                lines.append(Line(id: cluster.id, name: cluster.name, detail: "signing in…", tone: .idle, help: "Signing in to \(cluster.name)."))
            } else if let drop = cluster.drop {
                let lasted = drop.lasted.map { " after \($0)" } ?? ""
                let ended = drop.whileAppClosed
                    ? "The \(cluster.name) session ended \(drop.atText), while the app was not running."
                    : "The \(cluster.name) session ended on its own at \(drop.when)\(lasted) (sleep, a network change or the VPN ending)."
                lines.append(Line(
                    id: cluster.id,
                    name: cluster.name,
                    detail: drop.barText,
                    tone: .dropped,
                    help: "\(ended) Next: \(drop.next)."
                ))
            } else {
                lines.append(Line(id: cluster.id, name: cluster.name, detail: "not signed in", tone: .idle, help: "\(cluster.name) is not signed in."))
            }
        }
        self.lines = lines

        autoConnect = Self.autoConnect(input)
        signingIn = input.signingIn
        showsConnect = input.signingIn == nil && input.needsConnect
        let error = input.appError?.trimmingCharacters(in: .whitespacesAndNewlines)
        appError = error?.isEmpty == false ? error : nil
    }

    private static func liveLine(id: String, name: String, since: Date?, now: Date, isJump: Bool) -> Line {
        guard let since else {
            return Line(id: id, name: name, detail: "live", tone: .live, help: "\(name) is live; its start time is unknown.")
        }
        let age = now.timeIntervalSince(since)
        let aging = age >= SessionAge.renewSuggestedAfter
        let started = since.formatted(date: .omitted, time: .shortened)
        let what = isJump ? "The shared rash jump session was signed in at \(started)." : "\(name) was signed in at \(started)."
        return Line(
            id: id,
            name: name,
            detail: "up \(SessionAge.text(age))",
            tone: aging ? .aging : .live,
            help: what + (aging ? " Renew soon: sessions have ended about 12 h after the VPN session began; Renew All Sessions starts every clock over." : "")
        )
    }

    /// Off, on, or what it waits for, with the one action that applies:
    /// Allow Now while the Keychain would ask, Sign In Now while automatic
    /// sign-in waits for the user and the saved password can be sent.
    private static func autoConnect(_ input: Input) -> AutoConnect {
        guard input.reconnectAutomatically else {
            return AutoConnect(text: "Automatic sign-in off", isWarning: false, action: nil)
        }
        let action: AutoConnectAction? = input.offersKeychainAllow ? .allowNow : (input.offersSignInNow ? .signInNow : nil)
        if let away = input.away {
            return AutoConnect(text: away.text, isWarning: away.tone == .warning, action: action)
        }
        if let stop = input.stopPhrase {
            return AutoConnect(text: "Automatic sign-in waits for you: \(stop)", isWarning: true, action: action)
        }
        return AutoConnect(text: "Automatic sign-in on, while you're at the Mac", isWarning: false, action: action)
    }
}

extension SessionBarPresentation {
    @MainActor
    init(model: AppModel, now: Date) {
        self.init(Self.input(model: model, now: now))
    }

    @MainActor
    static func input(model: AppModel, now: Date) -> Input {
        let report = model.sharingReport
        let clusterNames = Set(model.sessions.map(\.id.rawValue))
        let jump = report.sessions.first { !clusterNames.contains($0.name) }
        let clusters = model.enabledSessions.map { session in
            Input.Cluster(
                id: session.id.rawValue,
                name: session.displayName,
                isLive: session.isLoggedIn,
                since: report.session(named: session.id.rawValue)?.since,
                isSigningIn: session.isLoggingIn || session.isLoginQueued,
                drop: model.lastDrops[session.id].map {
                    SessionDropNote.make(drop: $0, next: model.reconnectNext(for: session.id, now: now), now: now, calendar: model.wallCalendar)
                }
            )
        }
        let budget = model.autoReconnect.budget
        return Input(
            username: model.username,
            route: model.connectionRoute,
            jump: jump.map { Input.Jump(name: $0.displayName, since: $0.since) },
            clusters: clusters,
            signingIn: signingIn(model.sessions),
            needsConnect: model.sessionsNeedingSignIn.contains { $0.presentation.primaryAction == .connect },
            reconnectAutomatically: model.reconnectAutomatically,
            away: MenuBarAwaySignIn(model: model),
            stopPhrase: budget.stop.map { AutoReconnectPolicy.reason(for: $0, budget: budget).phrase },
            offersSignInNow: budget.stop != nil && model.savedPasswordWillBeUsed && !model.clustersToSignInNow.isEmpty,
            offersKeychainAllow: model.autoConnectReadiness.missing.contains(.keychainAccess),
            appError: model.errorMessage,
            now: now
        )
    }

    /// The running sign-in's step, and who follows it.
    @MainActor
    static func signingIn(_ sessions: [ClusterSession]) -> SigningIn? {
        let running = sessions.filter(\.isLoggingIn)
        let queued = sessions.filter(\.isLoginQueued)
        guard let first = running.first ?? queued.first else {
            return nil
        }
        let names = (running + queued).map(\.displayName)
        return SigningIn(
            step: first.presentation.detail,
            clusters: names.count > 1 ? "\(names[0]), then \(names.dropFirst().joined(separator: ", "))" : names[0]
        )
    }
}

// MARK: - The bar

/// Pinned at the bottom of the sidebar. Its actions call the same model
/// methods as the old sidebar did; Connect goes through `SignInFlow`.
struct SessionBar: View {
    @ObservedObject var model: AppModel

    @Environment(\.signInFlow) private var signInFlow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(SettingsTab.storageKey) private var settingsTab: SettingsTab = .account
    @State private var showsErrorDetails = false

    var body: some View {
        // Ages tick by themselves; model changes redraw it at once.
        TimelineView(.periodic(from: .now, by: 30)) { context in
            content(SessionBarPresentation(model: model, now: context.date))
        }
        .padding(.horizontal, Spacing.group)
        .padding(.vertical, Spacing.group)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(AppColor.hairline)
                .frame(height: 1)
        }
        .animation(AppMotion.ease, value: model.isAnyLoginActive)
    }

    private func content(_ bar: SessionBarPresentation) -> some View {
        VStack(alignment: .leading, spacing: Spacing.item) {
            HStack(alignment: .top, spacing: Spacing.iconToLabel) {
                Button {
                    open(.account)
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.iconToLabel) {
                        Image(systemName: "person.crop.circle")
                            .foregroundStyle(AppColor.textSecondary)
                        VStack(alignment: .leading, spacing: Spacing.hairline) {
                            Text(bar.account)
                                .font(AppFont.bodyEmphasised)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(bar.route)
                                .font(AppFont.caption)
                                .foregroundStyle(AppColor.textSecondary)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("\(bar.account) · \(bar.route). Account, route and password: Settings > Account")
                .accessibilityLabel("Account \(bar.account), \(bar.route)")
                actionsMenu
            }

            if !bar.lines.isEmpty {
                Grid(alignment: .leading, horizontalSpacing: Spacing.iconToLabel, verticalSpacing: Spacing.tight) {
                    ForEach(bar.lines) { line in
                        SessionBarLineRow(line: line)
                    }
                }
            }

            autoConnectRow(bar.autoConnect)

            if let error = bar.appError {
                appErrorRow(error)
            }

            if let signingIn = bar.signingIn {
                signingInRow(signingIn)
                    .transition(AppMotion.appear)
            } else if bar.showsConnect {
                Button {
                    signInFlow?.connect()
                } label: {
                    Text("Connect")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                // No Return shortcut: a stray Return (focus on a table, or
                // on nothing after switching tabs) must never send a Duo
                // push.
                .help("Sign in to every cluster that is not live, one Duo approval at a time; a session that is still open is reused without one. Live clusters are never touched.")
                .transition(AppMotion.appear)
            }
        }
    }

    // MARK: Rows

    private func autoConnectRow(_ auto: SessionBarPresentation.AutoConnect) -> some View {
        VStack(alignment: .leading, spacing: Spacing.iconToLabel) {
            Button {
                open(.sessions)
            } label: {
                Text(auto.text)
                    .font(AppFont.caption)
                    .foregroundStyle(auto.isWarning ? StatusTone.warning.color.legibleText(in: colorScheme) : AppColor.textSecondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .help("\(auto.text). Settings > Sessions")
            if let action = auto.action {
                Button(action.title) {
                    switch action {
                    case .signInNow:
                        model.signInNow()
                    case .allowNow:
                        model.allowKeychainAccessNow()
                    }
                }
                .controlSize(.small)
                .help(action.help)
            }
        }
    }

    private func appErrorRow(_ error: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.iconToLabel) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(StatusTone.critical.color)
                .accessibilityHidden(true)
            Button {
                showsErrorDetails = true
            } label: {
                Text(error)
                    .font(AppFont.caption)
                    .foregroundStyle(StatusTone.critical.color.legibleText(in: colorScheme))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .help("Show the whole message")
            .popover(isPresented: $showsErrorDetails, arrowEdge: .trailing) {
                ScrollView {
                    Text(error)
                        .font(AppFont.identifier)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Spacing.group)
                }
                .frame(width: 420)
                .frame(maxHeight: 280)
            }
            Button {
                model.dismissError()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(AppColor.textSecondary)
            }
            .buttonStyle(.plain)
            .help("Dismiss")
            .accessibilityLabel("Dismiss the message")
        }
    }

    private func signingInRow(_ signingIn: SessionBarPresentation.SigningIn) -> some View {
        HStack(alignment: .center, spacing: Spacing.item) {
            ProgressView()
                .controlSize(.small)
            VStack(alignment: .leading, spacing: Spacing.hairline) {
                Text(signingIn.step)
                    .font(AppFont.supporting)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Text(signingIn.clusters)
                    .font(AppFont.caption)
                    .foregroundStyle(AppColor.textSecondary)
                    .lineLimit(1)
            }
            .help("\(signingIn.clusters): \(signingIn.step)")
            Spacer(minLength: Spacing.tight)
            Button("Cancel", role: .cancel) {
                model.cancelLogins()
            }
            .controlSize(.small)
            .help("Stop the running sign-in and every queued one")
        }
        .accessibilityElement(children: .contain)
    }

    // MARK: Menu

    /// Reconnect…, Renew All Sessions…, Disconnect…, another account, the
    /// widget and Settings. Each destructive one asks first, as before.
    private var actionsMenu: some View {
        let live = model.enabledSessions.filter {
            !$0.isLoggingIn && !$0.isLoginQueued && ($0.isLoggedIn || !$0.terminals.sessions.isEmpty)
        }
        let busy = model.isAnyLoginActive
        return Menu {
            Button("Sign In with Another Account or Password…") {
                signInFlow?.signInWithAnotherAccount()
            }
            .disabled(busy)

            Divider()

            if live.count > 1 {
                Menu("Reconnect") {
                    ForEach(live) { session in
                        Button("\(session.displayName)…") {
                            signInFlow?.confirm(model.reconnectConfirmation([session.id]))
                        }
                    }
                    Divider()
                    Button("All Clusters…") {
                        signInFlow?.confirm(model.reconnectConfirmation(live.map(\.id)))
                    }
                }
                .disabled(busy)
            } else {
                Button(live.first.map { "Reconnect \($0.displayName)…" } ?? "Reconnect…") {
                    signInFlow?.confirm(model.reconnectConfirmation(live.map(\.id)))
                }
                .disabled(busy || live.isEmpty)
            }
            Button("Renew All Sessions…") {
                signInFlow?.confirm(model.renewConfirmation())
            }
            .disabled(busy || model.enabledSessions.isEmpty)
            .help("Sign in to every session again from scratch, so each starts a fresh clock — e.g. before leaving jobs running overnight. One Duo push per session; asks first.")
            if live.count > 1 {
                Menu("Disconnect") {
                    ForEach(live) { session in
                        Button("\(session.displayName)…") {
                            signInFlow?.confirm(model.disconnectOrConfirm(session.id))
                        }
                    }
                }
                .disabled(busy)
            } else {
                Button(live.first.map { "Disconnect \($0.displayName)…" } ?? "Disconnect…") {
                    if let session = live.first {
                        signInFlow?.confirm(model.disconnectOrConfirm(session.id))
                    }
                }
                .disabled(busy || live.isEmpty)
            }

            Divider()

            Button(model.isPreparingDesktopWidget ? "Opening Desktop Widget…" : "Open Desktop Widget") {
                model.openDesktopWidget()
            }
            .disabled(model.isPreparingDesktopWidget)
            Button("Settings…") {
                openSettings()
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .accessibilityLabel("Session actions")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Session actions: reconnect, renew, disconnect, another account, the desktop widget, Settings")
    }

    private func open(_ tab: SettingsTab) {
        settingsTab = tab
        openSettings()
    }
}

/// One session: a status dot, the name and its age, in the identifier
/// style (orange once a renewal is due); a drop's reason and next step in
/// its status colour, truncated (the tooltip has it all).
private struct SessionBarLineRow: View {
    let line: SessionBarPresentation.Line
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GridRow {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text(line.name)
                .font(AppFont.identifier)
                .lineLimit(1)
            Text(line.detail)
                // A drop's reason and next step are a sentence: the narrower
                // text face shows more of it before it truncates.
                .font(line.tone == .dropped ? AppFont.caption : AppFont.identifier)
                .foregroundStyle(line.tone == .dropped || line.tone == .aging ? color.legibleText(in: colorScheme) : AppColor.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .help(line.help)
        .accessibilityElement(children: .combine)
    }

    private var color: Color {
        switch line.tone {
        case .live: return StatusTone.normal.color
        case .aging: return StatusTone.warning.color
        case .dropped: return StatusTone.critical.color
        case .idle: return StatusTone.unavailable.color
        }
    }
}
