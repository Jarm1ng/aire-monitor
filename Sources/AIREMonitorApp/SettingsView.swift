import HPCCore
import SwiftUI

/// The Settings window (⌘,): the account, how sessions are kept and
/// shared, notifications and the app's general preferences. Every control
/// binds to an AppModel property and follows its rules.
struct SettingsView: View {
    @ObservedObject var model: AppModel
    /// Remembered, and set by the session bar to open a given tab.
    @AppStorage(SettingsTab.storageKey) private var tab: SettingsTab = .account

    var body: some View {
        TabView(selection: $tab) {
            AccountSettings(model: model)
                .tabItem { Label("Account", systemImage: "person.crop.circle") }
                .tag(SettingsTab.account)
            SessionsSettings(model: model)
                .tabItem { Label("Sessions", systemImage: "point.3.connected.trianglepath.dotted") }
                .tag(SettingsTab.sessions)
            NotificationsSettings(model: model)
                .tabItem { Label("Notifications", systemImage: "bell.badge") }
                .tag(SettingsTab.notifications)
            GeneralSettings(model: model)
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(SettingsTab.general)
        }
        .frame(width: SettingsView.width)
        .pageRoot()
    }

    /// The window's width; its height follows the selected tab.
    static let width: CGFloat = 540
}

/// The Settings window's tabs.
enum SettingsTab: String, CaseIterable {
    case account
    case sessions
    case notifications
    case general

    static let storageKey = "settingsTab"
    /// Whether Account's and General's Advanced rows are open: remembered,
    /// and opened by whatever sends the user there to fix something.
    static let accountAdvancedKey = "settingsAccountAdvanced"
    static let generalAdvancedKey = "settingsGeneralAdvanced"

    /// The key of this tab's Advanced disclosure, if it has one.
    var advancedKey: String? {
        switch self {
        case .account:
            return Self.accountAdvancedKey
        case .general:
            return Self.generalAdvancedKey
        case .sessions, .notifications:
            return nil
        }
    }

    /// Opens the Settings window on this tab, with its Advanced rows open
    /// when that is where the fix is.
    @MainActor
    func open(with openSettings: OpenSettingsAction, showingAdvanced: Bool = false, defaults: UserDefaults = .standard) {
        prepare(showingAdvanced: showingAdvanced, defaults: defaults)
        openSettings()
    }

    /// The tab (and its Advanced rows) the Settings window opens on, for an
    /// opener outside SwiftUI (the menu bar).
    func prepare(showingAdvanced: Bool = false, defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.storageKey)
        if showingAdvanced, let key = advancedKey {
            defaults.set(true, forKey: key)
        }
    }
}

// MARK: - Account

/// Username, route, Duo option and the saved password; under Advanced,
/// each cluster's login host and the jump host.
struct AccountSettings: View {
    @ObservedObject var model: AppModel
    @State private var confirmation: SessionActionConfirmation?
    @AppStorage(SettingsTab.accountAdvancedKey) private var showsAdvanced = false

    var body: some View {
        Form {
            Section {
                TextField("Username", text: $model.username)
                    .accessibilityLabel("University username")
                    // Queued sign-ins send the password resolved for this
                    // account; editing it mid-chain must not be possible.
                    .disabled(model.isAnyLoginActive)
                Picker("Route", selection: routeSelection) {
                    ForEach(ConnectionRoute.allCases) { route in
                        Text(route.title).tag(route)
                    }
                }
                // Locked while any sign-in runs (so a route flip can't
                // repoint an in-flight ControlMaster). Otherwise each route
                // has its own masters: a switch closes the current ones and
                // re-probes, so it asks first whenever that would end a live
                // session, a terminal or a transfer.
                .disabled(model.isAnyLoginActive)
                TextField("Duo option", text: $model.duoOption, prompt: Text("1"))
                    .accessibilityLabel("Duo option number")
                    .disabled(model.isAnyLoginActive)
            } footer: {
                VStack(alignment: .leading, spacing: Spacing.tight) {
                    Text(model.connectionRoute.detail)
                    Text(AccountSettings.duoRouteHint(
                        route: model.connectionRoute,
                        jumpHostname: model.jumpHostname,
                        clusters: model.enabledSessions.map(\.displayName)
                    ))
                    if let pending = AccountSettings.pendingSignInChangesText(model.sessions) {
                        Text(pending)
                    }
                }
                .settingsFootnote()
            }

            Section("Password") {
                Toggle("Remember in Keychain", isOn: $model.rememberPassword)
                if model.offerToForgetSavedPassword {
                    HStack(spacing: Spacing.item) {
                        Text("Also remove the saved password from the Keychain?")
                        Spacer(minLength: Spacing.item)
                        Button("Remove", role: .destructive) {
                            model.forgetSavedPassword()
                        }
                        Button("Keep") {
                            model.dismissForgetSavedPasswordOffer()
                        }
                    }
                }
                if model.hasSavedPassword {
                    HStack(spacing: Spacing.item) {
                        SavedPasswordStatus(model: model)
                        Spacer(minLength: Spacing.item)
                        Button("Forget saved password", role: .destructive) {
                            model.forgetSavedPassword()
                        }
                        .help("Remove the saved university password from the macOS Keychain")
                    }
                }
                if let warning = model.keychainWarning, !warning.isEmpty {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .legibleForeground(StatusTone.warning.color)
                }
            }

            Section {
                DisclosureGroup("Advanced", isExpanded: $showsAdvanced) {
                    ForEach(model.sessions) { session in
                        ClusterHostField(session: session, isLocked: model.isAnyLoginActive)
                    }
                    TextField("Jump host", text: $model.jumpHostname, prompt: Text(HPCDefaults.jumpHostname))
                        // Queued sign-ins use the hosts they were queued
                        // with; editing them mid-chain must not be possible.
                        .disabled(model.connectionRoute != .rashJump || model.isAnyLoginActive)
                }
            } footer: {
                if showsAdvanced {
                    Text("Host names rarely need changing. A blank field uses the default shown in it; a live session keeps its host until it signs in again.")
                        .settingsFootnote()
                }
            }
        }
        .formStyle(.grouped)
        .sessionActionConfirmation($confirmation, model: model)
    }

    /// The picker never writes the route straight to the model: switching
    /// closes every current master, so `changeRouteOrConfirm` either
    /// switches at once (nothing would end) or hands back the dialog. Until
    /// it is confirmed the picker keeps showing the current route.
    private var routeSelection: Binding<ConnectionRoute> {
        Binding(
            get: { model.connectionRoute },
            set: { route in
                confirmation = model.changeRouteOrConfirm(to: route)
            }
        )
    }

    /// Edits to the account, jump host or a host never re-target a live
    /// session; say so instead of letting them look ignored. (A route
    /// change is different: it closes the current masters, after asking.)
    @MainActor
    static func pendingSignInChangesText(_ sessions: [ClusterSession]) -> String? {
        let pending = sessions.filter { $0.isEnabled && $0.signInChangesPending }
        guard !pending.isEmpty else {
            return nil
        }
        let names = SessionActionConfirmation.join(pending.map(\.displayName))
        return "Changes apply at the next sign-in to \(names); the live session keeps its current settings until then (Reconnect… to apply now)."
    }

    static func duoRouteHint(route: ConnectionRoute, jumpHostname: String, clusters: [String]) -> String {
        let list = clusters.isEmpty ? "each cluster" : clusters.joined(separator: " and ")
        if route == .rashJump {
            let jump = jumpHostname.trimmingCharacters(in: .whitespacesAndNewlines)
            return "Duo approvals: one for \(jump.isEmpty ? "the jump host" : jump) (reused while it stays open), then one each for \(list)."
        }
        return "Duo approvals: one each for \(list), sent one at a time."
    }
}

/// What an empty password field will do: use the saved password, or not,
/// because the cluster rejected it last time.
struct SavedPasswordStatus: View {
    @ObservedObject var model: AppModel

    var body: some View {
        if model.savedPasswordRejected {
            Label("The saved password was rejected", systemImage: "exclamationmark.triangle.fill")
                .legibleForeground(StatusTone.warning.color)
                .help("The cluster refused the saved password last time, so it is not sent again until a typed password works or you forget it.")
        } else {
            Label(
                model.savedPasswordWillBeUsed ? "Saved password is used when you connect" : "Saved password available",
                systemImage: "key.fill"
            )
            .foregroundStyle(AppColor.textSecondary)
        }
    }
}

// MARK: - Sessions

/// How the sessions are shared and kept (sharing locked on in away mode).
struct SessionsSettings: View {
    @ObservedObject var model: AppModel
    @State private var showsSharingDetails = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Form {
            Section {
                Toggle("Share with Terminal and Claude sessions", isOn: $model.shareSessions)
                    .disabled(model.isAwayModeOn)
                    .help(model.isAwayModeOn ? SessionsSettingsText.sharingLockedHelp : SessionsSettingsText.sharingHelp)
                if model.shareSessions {
                    SharingSummary(report: model.sharingReport, showsDetails: $showsSharingDetails)
                }
            } footer: {
                Text(model.isAwayModeOn ? SessionsSettingsText.sharingLockedNote : SessionsSettingsText.sharingHelp)
                    .settingsFootnote()
            }

            Section {
                Toggle("Sign in again after a drop", isOn: $model.reconnectAutomatically)
                    .help(SessionsSettingsText.reconnectHelp)
                Toggle("Also while I'm away", isOn: $model.reconnectWhileAway)
                    .disabled(!model.reconnectAutomatically)
                    .help(SessionsSettingsText.awayHelp)
                if model.isAwayModeOn {
                    QuietHoursControls(quietHours: $model.quietHours)
                    RetryWaitControl(minutes: $model.retryWaitMinutes)
                }
                if let readiness = readinessNote {
                    VStack(alignment: .leading, spacing: Spacing.tight) {
                        HStack(alignment: .firstTextBaseline, spacing: Spacing.item) {
                            Text(readiness)
                                .foregroundStyle(StatusTone.warning.color.legibleText(in: colorScheme))
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: Spacing.item)
                            if model.autoConnectReadiness.missing.contains(.keychainAccess) {
                                Button("Allow now") {
                                    model.allowKeychainAccessNow()
                                }
                                .help(SessionsSettingsText.allowNowHelp)
                            }
                        }
                        if let hint = model.keychainAllowHint {
                            Text(hint)
                                .settingsFootnote()
                        }
                    }
                }
                if let budgetNote {
                    Text(budgetNote)
                        .foregroundStyle(StatusTone.warning.color.legibleText(in: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text("Automatic sign-in")
            } footer: {
                Text(SessionsSettingsText.reconnectFootnote(
                    reconnectAutomatically: model.reconnectAutomatically,
                    awayModeOn: model.isAwayModeOn,
                    passwordUsable: model.rememberPassword && model.hasSavedPassword && !model.savedPasswordRejected,
                    route: model.connectionRoute
                ))
                .settingsFootnote()
            }
        }
        .formStyle(.grouped)
    }

    /// While away and not armed: what it waits for.
    private var readinessNote: String? {
        guard case .notReady(let missing) = model.autoConnectReadiness else {
            return nil
        }
        return SessionsSettingsText.readinessNote(missing)
    }

    /// While away: the push budget, once it holds anything back.
    private var budgetNote: String? {
        guard model.isAwayModeOn else {
            return nil
        }
        return SessionsSettingsText.budgetNote(
            model.autoReconnect.budget,
            retryWait: TimeInterval(model.retryWaitMinutes * 60),
            now: model.currentTime,
            calendar: model.wallCalendar
        )
    }
}

/// Which `ssh` aliases ride the app's sessions, and the details behind.
private struct SharingSummary: View {
    let report: SessionSharingReport
    @Binding var showsDetails: Bool

    var body: some View {
        let linked = report.aliases.filter { $0.state == .linked }.map(\.alias)
        let held = report.aliases.filter {
            if case .heldByOtherSession = $0.state { return true }
            return false
        }
        VStack(alignment: .leading, spacing: Spacing.tight) {
            if report.sessions.isEmpty {
                Text("Nothing to share until a session is live.")
            } else if linked.isEmpty {
                Text("No ~/.ssh/config alias matches yet; use `hpc-session run <name> -- <command>` or `ssh -S ~/.ssh/ctl/<name>.sock <host>`.")
            } else {
                Text(linked.map { "ssh \($0)" }.joined(separator: " · "))
                    .font(AppFont.identifier)
                    .textSelection(.enabled)
            }
            if !held.isEmpty {
                Text("\(held.map(\.alias).joined(separator: ", ")): your own session holds \(held.count == 1 ? "it" : "them") — linked once \(held.count == 1 ? "it ends" : "they end").")
            }
            DisclosureGroup("Details", isExpanded: $showsDetails) {
                VStack(alignment: .leading, spacing: Spacing.tight) {
                    ForEach(report.sessions) { status in
                        if let link = status.stableLinkPath {
                            Text("\(status.displayName): \((link as NSString).abbreviatingWithTildeInPath)")
                                .textSelection(.enabled)
                        }
                    }
                    ForEach(report.aliases) { alias in
                        Text("ssh \(alias.alias): \(SessionsSettingsText.describe(alias.state))")
                    }
                    Text("Claude sessions: `scripts/hpc-session status`, `wait <name>`, `run <name> -- <command>` never prompt, and `run --wait S` waits for a down session to come back. `ssh -O exit <alias>` would close the app's session too.")
                }
                .padding(.top, Spacing.tight)
            }
        }
        .settingsFootnote()
    }
}

/// The wording of the session settings, apart from the views so it is
/// unit-testable.
enum SessionsSettingsText {
    static let sharingHelp = "Link the live sessions into ~/.ssh so `ssh aire`, `ssh calder`, `ssh rash`, scp and rsync — in Terminal or a Claude session — ride the app's sign-in with no password or Duo."
    static let sharingLockedHelp = "Always on while “Also while I'm away” is on: signing in again while you are away is there so Terminal and Claude sessions keep working. Switch that off to turn sharing off."
    static let sharingLockedNote = "Always on while signing in again while you're away: Terminal and Claude sessions rely on it."
    static let reconnectHelp = "When sleep, a network change or the VPN ends a session, sign in again with the saved password; you approve the Duo push on your phone. On its own: only while you are at the Mac, at most three tries, and never again after a Duo push is declined or missed."
    static let awayHelp = "Also sign in again while nobody is at the Mac, so Terminal and Claude sessions on the shared sessions keep working; approve the push on your phone. Never in quiet hours. A declined push stops it; an unanswered one waits the retry wait (15 minutes unless you change it), a second three times as long, and a third stops it until you sign in yourself. Coming back to the Mac during a wait tries at once. The direct route cannot sign in again once the VPN has expired; the rash route can."
    static let allowNowHelp = "Reads the saved password once, with macOS asking. Choose Always Allow so it can be read again while you're away."

    static func readinessNote(_ missing: [AutoConnectReadiness.Missing]) -> String {
        if missing == [.checkingKeychain] {
            return "Checking that the saved password can be read while you're away…"
        }
        let what = missing.filter { $0 != .checkingKeychain }.map(\.text).joined(separator: "; ")
        return "Not ready while you're away: \(what)."
    }

    static func describe(_ state: SharedAliasStatus.State) -> String {
        switch state {
        case .linked:
            return "rides the app's session"
        case .heldByOtherSession(let since):
            let age = since.map { ", up \(SessionAge.text(Date().timeIntervalSince($0)))" } ?? ""
            return "your own session\(age); left alone"
        case .noControlPath:
            return "no ControlPath in ~/.ssh/config, so it cannot share"
        case .failed(let reason):
            return reason
        }
    }

    static func reconnectFootnote(reconnectAutomatically: Bool, awayModeOn: Bool, passwordUsable: Bool, route: ConnectionRoute) -> String {
        guard reconnectAutomatically else {
            return "A dropped session waits for you to press Connect."
        }
        guard passwordUsable else {
            return "Needs a password saved in Keychain; until then a dropped session waits for Connect."
        }
        guard awayModeOn else {
            return "Uses the saved password while you're at the Mac; approve the Duo push on your phone."
        }
        let vpn = route == .directVPN
            ? " On the direct route it cannot sign in again once the VPN has expired; the rash route can."
            : ""
        return "Uses the saved password even while you're away; approve the Duo push on your phone." + vpn
    }

    static func budgetNote(_ budget: PushBudget, retryWait: TimeInterval = PushBudget.defaultRetryWait, now: Date, calendar: Calendar = .current) -> String? {
        if let stop = budget.stop {
            let why: String
            switch stop {
            case .declined:
                why = "a Duo push was declined"
            case .unanswered where budget.approvedButFailed > 0:
                why = budget.unansweredInARow == 1
                    ? "a Duo push did not end in a session"
                    : "\(budget.unansweredInARow) Duo pushes in a row did not end in a session"
            case .unanswered:
                why = budget.unansweredInARow == 1
                    ? "a Duo push went unanswered"
                    : "\(budget.unansweredInARow) Duo pushes in a row went unanswered"
            case .cancelled:
                why = "a sign-in was cancelled"
            case .stateUnreadable:
                why = "the record of earlier Duo pushes could not be read"
            }
            return "Automatic sign-in waits for you: \(why). Signing in yourself starts it again."
        }
        guard budget.unansweredInARow > 0, let next = budget.nextPushNotBefore(retryWait: retryWait), next > now else {
            return nil
        }
        let pushes = budget.unansweredInARow == 1 ? "1 Duo push" : "\(budget.unansweredInARow) Duo pushes in a row"
        let what = budget.approvedButFailed > 0 ? "did not end in a session" : "went unanswered"
        return "\(pushes) \(what): no automatic push before \(ReconnectNext.clock(next, now: now, calendar: calendar))."
    }
}

// MARK: - Automatic sign-in controls

/// "Try again after [15 min]": R, the wait after a first unanswered push
/// while away (3R after a second; a third stops automatic sign-in).
struct RetryWaitControl: View {
    @Binding var minutes: Int

    var body: some View {
        // A labelled picker: the form puts the label at the leading edge
        // and the menu at the trailing one, like its neighbours.
        Picker("Try again after", selection: $minutes) {
            ForEach(PushBudget.retryWaitChoices, id: \.self) { choice in
                Text("\(choice) min").tag(choice)
            }
        }
        .help(Self.help)
    }

    static let help = "After a Duo push nobody answers, the next automatic push waits this long, the one after three times as long, and a third unanswered push stops automatic sign-in until you sign in. Coming back to the Mac during a wait tries at once."
}

/// "Quiet hours": a switch row like its neighbours, then, as a dependent
/// setting on the row under it, "From [00:00] to [08:00]" and what that
/// means. No automatic sign-in in between. Times are the Mac's wall
/// clock, so a window may cross midnight.
struct QuietHoursControls: View {
    @Binding var quietHours: QuietHours

    var body: some View {
        Toggle("Quiet hours", isOn: $quietHours.isEnabled)
            .help("No automatic sign-in between these times (your Mac's local time), even if the Mac seems in use; a session that drops then signs in again when they end.")
        VStack(alignment: .leading, spacing: Spacing.tight) {
            HStack(spacing: Spacing.iconToLabel) {
                Text("From")
                DatePicker("Quiet hours start", selection: time(\.start), displayedComponents: .hourAndMinute)
                    .labelsHidden()
                    .datePickerStyle(.field)
                    .fixedSize()
                Text("to")
                DatePicker("Quiet hours end", selection: time(\.end), displayedComponents: .hourAndMinute)
                    .labelsHidden()
                    .datePickerStyle(.field)
                    .fixedSize()
                Spacer(minLength: 0)
            }
            .foregroundStyle(quietHours.isEnabled ? AppColor.textPrimary : AppColor.textSecondary)
            .disabled(!quietHours.isEnabled)
            Text(Self.caption(quietHours))
                .font(AppFont.caption)
                .foregroundStyle(AppColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        // Indented under its switch: it depends on it.
        .padding(.leading, Spacing.groupLarge)
    }

    nonisolated static func caption(_ quietHours: QuietHours) -> String {
        guard quietHours.isEnabled else {
            return "No quiet hours: a Duo push may come at any time of day or night."
        }
        guard quietHours.isEffective else {
            return "Start and end are the same, so there are no quiet hours."
        }
        return "No automatic sign-in from \(clock(quietHours.start)) to \(clock(quietHours.end)); a drop then waits until \(clock(quietHours.end))."
    }

    /// A minute of the day in the user's time format ("08:00", "8:00 AM").
    nonisolated static func clock(_ minute: Int) -> String {
        QuietHours.localClock(minute, calendar: .autoupdatingCurrent)
    }

    private func time(_ keyPath: WritableKeyPath<QuietHours, Int>) -> Binding<Date> {
        Binding(
            get: { QuietHours.date(forMinute: quietHours[keyPath: keyPath], calendar: .current) },
            set: { quietHours[keyPath: keyPath] = QuietHours.minuteOfDay($0, calendar: .current) }
        )
    }
}

// MARK: - Notifications

/// Job and GPU alerts, and macOS's permission for them.
struct NotificationsSettings: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Form {
            Section {
                Toggle("Notify when a GPU frees up", isOn: $model.notifyWhenGPUFrees)
            } footer: {
                Text("Alerts once when a cluster goes from zero idle GPUs to at least one.")
                    .settingsFootnote()
            }
            Section {
                LabeledContent("Permission") {
                    Text(model.notificationAuthorizationSummary)
                        .multilineTextAlignment(.trailing)
                }
                .help("Job and GPU alerts use macOS notifications; manage access in System Settings > Notifications.")
                // Without permission every alert is dropped silently; offer
                // the one step that fixes it (ask, or open System Settings).
                if let action = model.notificationPermissionAction {
                    Button(action.title) {
                        model.performNotificationPermissionAction()
                    }
                    .help(action == .request
                        ? "Ask macOS for permission to show job and GPU alerts"
                        : "Notifications are turned off for this app; allow them in System Settings > Notifications")
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - General

/// The menu bar item, job usage sampling, which clusters are monitored and
/// the desktop widget.
struct GeneralSettings: View {
    @ObservedObject var model: AppModel
    @AppStorage(SettingsTab.generalAdvancedKey) private var showsAdvanced = false

    var body: some View {
        Form {
            Section {
                Picker("Show in menu bar", selection: $model.menuBarTitleMode) {
                    ForEach(StatusTitleMode.allCases, id: \.self) { mode in
                        Text(mode.menuTitle).tag(mode)
                    }
                }
                Toggle("Sample what running jobs use", isOn: $model.sampleJobUsage)
            } footer: {
                Text("Samples GPU, CPU and memory use on the compute nodes about once a minute, for the Jobs tab and the job details.")
                    .settingsFootnote()
            }

            Section {
                Toggle("Scheduling details", isOn: $model.schedulingDetails)
            } footer: {
                Text("Every 5 minutes, and when you refresh, four read-only Slurm queries on each login node: coming reservations and maintenance, your jobs that ended in the last 24 hours, your fair share, and why your queued jobs wait.")
                    .settingsFootnote()
            }

            Section("Monitored clusters") {
                ForEach(model.sessions) { session in
                    MonitoredClusterToggle(session: session, isLocked: model.isAnyLoginActive)
                }
            }

            Section {
                HStack {
                    Button("Open desktop widget") {
                        model.openDesktopWidget()
                    }
                    .disabled(model.isPreparingDesktopWidget)
                    if model.isPreparingDesktopWidget {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
            }

            Section {
                DisclosureGroup("Advanced", isExpanded: $showsAdvanced) {
                    TextField("Project root", text: $model.projectRoot, prompt: Text("Path to this project"))
                        // Return applies at once; otherwise the model
                        // applies it after a pause in typing, never
                        // half-typed.
                        .onSubmit { model.commitProjectRoot(model.projectRoot) }
                        // Queued sign-ins run the scripts under this root.
                        .disabled(model.isAnyLoginActive)
                        .help("The checkout of this app (it holds the scripts). Press Return to apply.")
                }
            } footer: {
                if showsAdvanced {
                    Text("Your checkout of this app: it holds the helper scripts and the collector. A change applies after a pause in typing, or at once on Return.")
                        .settingsFootnote()
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// A cluster's login host; a blank field uses the profile's default.
private struct ClusterHostField: View {
    @ObservedObject var session: ClusterSession
    let isLocked: Bool

    var body: some View {
        TextField("\(session.displayName) host", text: $session.hostname, prompt: Text(session.profile.defaultHostname))
            .disabled(!session.isEnabled || isLocked)
    }
}

private struct MonitoredClusterToggle: View {
    @ObservedObject var session: ClusterSession
    let isLocked: Bool

    var body: some View {
        Toggle(isOn: $session.isEnabled) {
            ClusterTitle(profile: session.profile, font: AppFont.body)
        }
        .disabled(isLocked)
    }
}

// MARK: - Style

private extension View {
    /// A form's explanatory text: caption size, secondary colour, wrapping.
    func settingsFootnote() -> some View {
        font(AppFont.caption)
            .foregroundStyle(AppColor.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
