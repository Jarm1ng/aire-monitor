import HPCCore
import AppKit
import Combine
import Foundation

/// What the dashboard window shows: the cross-cluster overview, or one
/// cluster's tabbed dashboard.
enum SidebarSelection: Hashable {
    case overview
    case cluster(ClusterID)

    var storageKey: String {
        switch self {
        case .overview: return "overview"
        case .cluster(let id): return "cluster:\(id.rawValue)"
        }
    }

    init?(storageKey: String?) {
        guard let storageKey else {
            return nil
        }
        if storageKey == "overview" {
            self = .overview
        } else if storageKey.hasPrefix("cluster:") {
            self = .cluster(ClusterID(String(storageKey.dropFirst("cluster:".count))))
        } else {
            return nil
        }
    }
}

/// A credential store with nothing in it (previews).
struct EmptyCredentialStore: CredentialStore {
    func password(for account: String) -> Result<String?, KeychainError> { .success(nil) }
    func password(for account: String, allowingUI: Bool) -> Result<String?, KeychainError> { .success(nil) }
    func save(_ password: String, for account: String) throws {}
    func delete(account: String) throws {}
    func exists(account: String) -> Bool { false }
}

/// A Connect chosen in the menu bar while the dashboard window did not
/// exist. The window takes it as it appears. It lasts only as long as
/// showing a window takes: a sign-in, and the Duo push it may send, has to
/// follow the click that asked for it, never arrive later out of nowhere.
struct PendingConnect: Equatable, Sendable {
    let ids: [ClusterID]
    let askedAt: Date

    static let lifetime: TimeInterval = 10

    /// The clusters to connect, or nil once the request is stale (or the
    /// clock went backwards).
    func ids(at now: Date) -> [ClusterID]? {
        let age = now.timeIntervalSince(askedAt)
        return age >= 0 && age <= Self.lifetime ? ids : nil
    }
}

/// App-wide coordinator. Owns the shared sign-in state (one university
/// account, one route, one Keychain item), the per-cluster sessions, the
/// serialized login chain and persistence. Everything cluster-specific
/// lives in `ClusterSession`.
///
/// Construction has no side effects (no Keychain, notification, SSH or
/// timer activity), so tests and previews can build one freely;
/// `start()`, called from applicationDidFinishLaunching, begins monitoring.
@MainActor
final class AppModel: ObservableObject, ClusterSessionHost {
    @Published var username: String
    /// Transient: never persisted, cleared after a successful sign-in.
    @Published var password: String = ""
    @Published var connectionRoute: ConnectionRoute
    @Published var jumpHostname: String
    @Published var duoOption: String
    /// "Remember in Keychain". Persisted with the other preferences, so an
    /// opt-out survives relaunch.
    @Published var rememberPassword: Bool {
        didSet {
            guard rememberPassword != oldValue else {
                return
            }
            // Unticking does not delete anything by itself; the UI asks
            // whether the item that is already saved should go too.
            set(\.offerToForgetSavedPassword, !rememberPassword && hasSavedPassword)
        }
    }
    /// Set when Remember was just switched off while a password is saved:
    /// the UI should ask "Also remove the saved password from
    /// Keychain?" and call `forgetSavedPassword()` or
    /// `dismissForgetSavedPasswordOffer()`.
    @Published private(set) var offerToForgetSavedPassword = false
    @Published private(set) var hasSavedPassword = false
    /// The server rejected the saved password (or demanded a change) the
    /// last time it was sent; it is not sent again until the user types a
    /// password that works, or forgets the saved one. Persisted per account.
    @Published private(set) var savedPasswordRejected = false
    @Published var keychainWarning: String?
    /// Settings > General's Project root field (under Advanced). Edits are validated and applied
    /// after a short pause in typing (or at once via `commitProjectRoot`);
    /// sessions only ever see `appliedProjectRoot`, never a half-typed path.
    @Published var projectRoot: String
    @Published var selection: SidebarSelection
    /// The window's inspector: shown or hidden, and the job the overview
    /// shows in it. Its own object, so toggling it re-renders only the
    /// pages that host it.
    let inspector = InspectorPresentation()
    /// Go to… (⌘K): open or not, wherever it was asked for.
    let goTo = GoToPresentation()

    /// The dashboard window's sign-in flow while that window exists: the
    /// menu bar's Connect takes the same path, never a second one.
    weak var windowSignInFlow: SignInFlow?
    /// A Connect asked for before the window's flow existed; the window
    /// takes it when it appears (`takePendingConnect`).
    private(set) var pendingConnect: PendingConnect?

    /// Connect through the window's own flow (`SignInFlow`). true when the
    /// window has to be shown: its sign-in sheet or a question waits there,
    /// or the window has not been made yet.
    @discardableResult
    func connectThroughWindow(_ ids: [ClusterID], now: Date = Date()) -> Bool {
        guard let flow = windowSignInFlow else {
            pendingConnect = PendingConnect(ids: ids, askedAt: now)
            return true
        }
        pendingConnect = nil
        flow.connect(ids)
        return flow.sheet != nil || flow.confirmation != nil
    }

    /// The Connect that waited for the window, once, and only while it is
    /// fresh: a request the window never took is dropped, not kept for the
    /// next time the window happens to open.
    func takePendingConnect(now: Date = Date()) -> [ClusterID]? {
        defer { pendingConnect = nil }
        return pendingConnect?.ids(at: now)
    }
    /// App-level problems (bad project root, widget build failure, a cache
    /// that cannot be written, sign-in input errors). Cluster problems live
    /// on each session's own `errorMessage`. Dismiss with `dismissError()`.
    @Published var errorMessage: String?
    /// The last sign-in the user started (Connect, Sign In Now) that a
    /// cluster refused for its password, rejected or expired: the sign-in
    /// sheet opens again with this message. A plain record for the UI; it
    /// changes nothing about how sign-ins run. Cleared by
    /// `dismissPasswordRefusal()` and by the next successful sign-in.
    @Published private(set) var passwordRefusal: PasswordRefusal?

    struct PasswordRefusal: Equatable {
        let message: String
        let at: Date
    }

    func dismissPasswordRefusal() {
        set(\.passwordRefusal, nil)
    }

    /// Human-readable notification permission state for Settings
    /// ("Allowed", "Denied — …", "Request failed: …").
    @Published private(set) var notificationAuthorizationSummary = "Checking…"
    /// What a button next to the summary should offer ("Request permission"
    /// while undetermined or failed, "Open System Settings" when denied).
    @Published private(set) var notificationPermissionAction: NotificationPermissionAction?

    /// User preference: alert when a cluster goes from zero idle GPUs to at
    /// least one. Persisted in UserDefaults; default off.
    @Published var notifyWhenGPUFrees: Bool {
        didSet {
            defaults.set(notifyWhenGPUFrees, forKey: Self.notifyWhenGPUFreesKey)
        }
    }

    /// The desktop widget is being built and launched (a few seconds).
    @Published private(set) var isPreparingDesktopWidget = false

    /// "Show what running jobs use": sample GPU, CPU and memory on the
    /// compute nodes about once a minute (see ClusterSession.wantsJobUsage).
    @Published var sampleJobUsage: Bool {
        didSet {
            guard sampleJobUsage != oldValue else {
                return
            }
            for session in sessions {
                session.jobUsageSamplingChanged(isOn: sampleJobUsage)
            }
        }
    }

    /// "Scheduling details": every 5 minutes, four read-only Slurm queries
    /// on each login node (reservations, your finished jobs, fair share,
    /// your queued jobs' priority; see `SchedulingSchedule`).
    @Published var schedulingDetails: Bool {
        didSet {
            guard schedulingDetails != oldValue else {
                return
            }
            for session in sessions {
                session.schedulingDetailsChanged(isOn: schedulingDetails)
            }
        }
    }

    /// What the menu bar item shows next to its icon ("Show in Menu Bar").
    @Published var menuBarTitleMode: StatusTitleMode

    /// "Share sessions with Terminal": link the live masters into ~/.ssh so
    /// `ssh aire`, scp, rsync and Claude sessions ride them. Always on while
    /// signing in while away (`isAwayModeOn`): that mode exists for them.
    @Published var shareSessions: Bool {
        didSet {
            if !shareSessions, isAwayModeOn {
                isLockingSharingOn = true
                shareSessions = true
                isLockingSharingOn = false
                return
            }
            guard shareSessions != oldValue, !isLockingSharingOn else {
                return
            }
            logSettingChange(
                "Share with Terminal and Claude sessions",
                from: Self.onOff(oldValue),
                to: Self.onOff(shareSessions) + (shareSessions && isAwayModeOn ? " (Also while I'm away needs it)" : "")
            )
        }
    }
    /// Set while `shareSessions` puts itself back on (the away mode locks
    /// it on): that is no change to log.
    private var isLockingSharingOn = false
    /// "Sign in again after a drop" (see `AutoReconnectPolicy`).
    @Published var reconnectAutomatically: Bool {
        didSet {
            guard reconnectAutomatically != oldValue else {
                return
            }
            logSettingChange("Sign in again after a drop", from: Self.onOff(oldValue), to: Self.onOff(reconnectAutomatically))
            if !reconnectAutomatically {
                autoReconnect.reset()
            }
            automaticSignInSettingsChanged()
        }
    }
    /// "…also while I'm away": sign in again with nobody at the Mac, outside
    /// quiet hours and within the push budget. Off by default (it sends Duo
    /// pushes unattended); turning it on turns sharing on.
    @Published var reconnectWhileAway: Bool {
        didSet {
            guard reconnectWhileAway != oldValue else {
                return
            }
            logSettingChange("Also while I'm away", from: Self.onOff(oldValue), to: Self.onOff(reconnectWhileAway))
            automaticSignInSettingsChanged()
        }
    }
    /// No automatic sign-in in this daily window while signing in away.
    @Published var quietHours: QuietHours {
        didSet {
            guard quietHours != oldValue else {
                return
            }
            logSettingChange("Quiet hours", from: Self.describe(oldValue), to: Self.describe(quietHours))
            considerAutomaticSignIn()
        }
    }
    /// R: the wait after a first unanswered push while away (3R after a
    /// second). One of `PushBudget.retryWaitChoices`.
    @Published var retryWaitMinutes: Int {
        didSet {
            let valid = PushBudget.validRetryWaitMinutes(retryWaitMinutes)
            if valid != retryWaitMinutes {
                retryWaitMinutes = valid
                return
            }
            guard retryWaitMinutes != oldValue else {
                return
            }
            logSettingChange("Try again after", from: "\(oldValue) min", to: "\(retryWaitMinutes) min")
            considerAutomaticSignIn()
        }
    }
    /// The last sharing pass: each live master's age, its stable link and
    /// what happened to every matching ~/.ssh/config alias.
    @Published private(set) var sharingReport = SessionSharingReport()
    /// The most recent drop of each cluster, for the session bar.
    @Published private(set) var lastDrops: [ClusterID: SessionDrop] = [:]
    @Published private(set) var autoReconnect: AutoReconnectPolicy

    private static let notifyWhenGPUFreesKey = "notifyWhenGPUFrees"
    private static let projectRootKey = "projectRoot"
    private static let rejectedPasswordKeyPrefix = "savedPasswordRejected:"
    static let keychainAccountPrefix = "leeds:"

    let sessions: [ClusterSession]
    let notificationService: JobNotificationService

    private let defaults: UserDefaults
    private let credentials: CredentialStore
    /// The validated project root sessions use for scripts and caches.
    private(set) var appliedProjectRoot: String

    /// Tail of the serialized login chain. Each sign-in request appends one
    /// link that awaits the previous one, so Duo pushes arrive one at a
    /// time and two logins never race to build the shared rash jump master.
    private var loginChain: Task<Void, Never>?
    /// Bumped by `cancelLogins()`; every link stops once it no longer
    /// matches the generation it was created under — without touching any
    /// session's queued state, which by then may belong to a newer link.
    private var loginChainGeneration = 0
    private var cancellables: Set<AnyCancellable> = []
    private var heartbeat: Timer?
    private var widgetLauncher: Process?
    private var errorSource: ErrorSource?
    private var persistenceProblems: [ClusterID: String] = [:]
    private var hasStarted = false
    /// nil in tests and previews: they must never touch the real ~/.ssh.
    private let sharingService: (any SessionSharingReconciling)?
    private var sharingTask: Task<Void, Never>?
    private var sharingPassRequested = false
    private var continuityTimer: Timer?
    private var connectivity: ConnectivityMonitor?
    private var connectivityTask: Task<Void, Never>?
    /// Each shared master's start time from the last pass, kept so a drop
    /// can say how long the session lasted once its socket is gone.
    private var lastKnownSessionStart: [String: Date] = [:]

    // Automatic sign-in (see AutoReconnect.swift).
    private let clock: () -> Date
    private let isUserPresent: () -> Bool
    private let calendar: () -> Calendar
    /// Clusters the user left signed in (the relaunch rule), persisted with
    /// the push budget in `.runtime/auto_connect.json`.
    private var intents: [String: AutoConnectState.Intent]
    private var lastSavedAutoConnectState: AutoConnectState?
    /// Where the per-user copy of the push budget lives (the channel's
    /// folder); nil in previews and most tests.
    private let userStateDirectory: URL?
    /// The control socket of the identity each cluster dropped under (it
    /// names route, account, host and jump host). An automatic sign-in only
    /// ever signs that identity in again: after an edit, the saved password
    /// and a push must not go to whatever the fields hold now.
    private var dropIdentities: [ClusterID: String] = [:]
    /// Automatic attempts counted as a push that did not end in a session
    /// (not a decline or a cancel): when, the identity, and what the charge
    /// changed. A session of that identity found live soon after was that
    /// push's success (`AutoReconnectPolicy.lateSuccess`).
    private var chargedAutomaticAttempts: [ClusterID: AutoReconnectPolicy.ChargedAttempt] = [:]
    /// The password a read found after its sign-in had given up on it (the
    /// user answered the prompt late). Kept only for the very next
    /// automatic sign-in of that account, so "Allow" (rather than "Always
    /// Allow") does not raise the prompt a second time. Dropped once used,
    /// at any other sign-in, when a password is saved, forgotten or flagged
    /// rejected, at quit, and by its own timer after `latePasswordLifetime`.
    /// Never logged, saved or published.
    private var latePassword: (user: String, password: String, at: Date)? {
        didSet {
            // Its own timer drops it, not the next look (App Nap or sleep
            // can put that off for long).
            latePasswordTimer?.invalidate()
            latePasswordTimer = nil
            guard latePassword != nil else {
                return
            }
            let timer = Timer(fire: Date().addingTimeInterval(Self.latePasswordLifetime), interval: 0, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.latePassword = nil
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            latePasswordTimer = timer
        }
    }
    static let latePasswordLifetime: TimeInterval = 120
    private var latePasswordTimer: Timer?
    /// Moves on whenever the password may have changed: one saved,
    /// forgotten or flagged rejected, or a sign-in the user started. A late
    /// read that began before such a change found what may be the old
    /// password, which is never kept.
    private var passwordEpoch = 0

    /// Test hooks: whether a late read's password is held, and when its
    /// timer drops it.
    var holdsLatePassword: Bool { latePassword != nil }
    var latePasswordDropsAt: Date? { latePasswordTimer?.fireDate }
    /// The last save of `.runtime/auto_connect.json` failed (a full disk,
    /// say). A push could not be counted then, so no automatic sign-in
    /// starts until a save works again (`Context.isStateUnsaved`).
    @Published private(set) var isAutoConnectStateUnsaved = false
    /// Reading the saved password needs the user (a Keychain prompt nobody
    /// answered, or access denied); set until a read succeeds.
    private(set) var keychainNeedsUser = false
    /// A Keychain prompt of an automatic sign-in was denied (saved, so a
    /// relaunch does not ask again by itself either): new drops are held
    /// until a read finds the password or the user signs in.
    private var keychainDenied = false
    /// This build's run heartbeat in this checkout (`AutoConnectState.lastRunAt`).
    private var lastRunAt: Date?
    /// The readiness last logged (`noteReadinessChange`).
    private var loggedReadiness: AutoConnectReadiness?
    /// Set while a requested sign-in's helper runs (`AutoConnectState.requestedSignInSince`).
    private var requestedSignInSince: Date?
    /// The last accepted request and how each of its sign-ins went, for
    /// `hpc-session reconnect --wait` (in the status file).
    private var requestReport: AppStateChannel.Status.RequestReport?
    /// The running request was made with `--now-in-quiet-hours` (the user
    /// asked for it now): quiet hours do not stop it between clusters.
    private var requestAllowsQuietHours = false
    /// Whether the Mac is fully awake: false from "will sleep" until the
    /// full wake. A dark wake (Power Nap) posts no wake, so nothing
    /// automatic starts in one.
    private(set) var isSystemAwake = true
    /// The Mac went to sleep while an automatic sign-in's helper ran: if no
    /// Duo prompt had been seen by then, the attempt was interrupted, not a
    /// push nobody answered.
    private var sleptDuringAutomaticAttempt = false
    /// An automatic Keychain read is still waiting (behind a prompt).
    private var keychainReadInFlight = false
    /// The one timer for the next moment an automatic sign-in may become
    /// possible (a retry, the push budget, quiet hours ending).
    private var reconnectTimer: Timer?
    /// Keeps App Nap from holding that timer back while a drop waits.
    private var reconnectActivity: NSObjectProtocol?
    /// Checking that the old masters are gone before an automatic sign-in.
    private var automaticStartTask: Task<Void, Never>?
    /// The clusters that check is for: still running, for the lost-attempt
    /// sweep, though no helper started yet.
    private var automaticStartIDs: Set<ClusterID> = []
    /// Awake time (`ProcessInfo.systemUptime`, which stops while the Mac
    /// sleeps): how long a sign-in helper has really run.
    private let uptime: () -> TimeInterval
    /// Clusters whose relaunch drop was decided this run (counted, or ruled
    /// out). A first probe that could not tell (a timeout, say) leaves its
    /// cluster to a later look.
    private var relaunchChecked: Set<ClusterID> = []
    /// When the helper of the automatic sign-in now running started:
    /// persisted before it can send a push (see
    /// `AutoConnectState.automaticSignInSince`).
    private var automaticSignInSince: Date?
    /// The app is quitting: what its sign-ins report now is the quit's
    /// doing, not the user's.
    private var isTerminating = false
    /// The last silent Keychain check: can the saved password be read with
    /// nobody there to answer a prompt? nil before it answered.
    @Published private(set) var keychainProbe: KeychainSilentRead?
    /// `hasSavedPassword` has been looked up at least once (until then
    /// "no saved password" only means "not checked yet").
    private var savedPasswordChecked = false
    private var keychainProbeTask: Task<Void, Never>?
    /// Shown after "Allow now" read the password but a silent read still
    /// cannot ("Allow" rather than "Always Allow").
    @Published private(set) var keychainAllowHint: String?
    private var keychainAllowInFlight = false
    /// Readiness states already announced this launch (one notification
    /// each).
    private var announcedReadiness: Set<[AutoConnectReadiness.Missing]> = []
    /// The budget stop already announced ("Automatic sign-in paused").
    private var announcedStop: PushBudget.Stop?
    /// Seconds since the last keyboard or mouse input from the hardware.
    private let hardwareIdleSeconds: () -> TimeInterval
    /// No hardware input for `AutoReconnectPolicy.returnAfterAbsence` at the
    /// last look: the next input is a return.
    private var awayLongEnoughForReturn = false
    /// `hpc-session`'s channel (nil in tests unless given a folder).
    private let appStateChannel: AppStateChannel?

    private enum ErrorSource {
        case projectRoot
        case signIn
        case widget
        case persistence
    }

    /// The app's model: preferences from the detected project root, one
    /// session per catalogued cluster, the real Keychain and notification
    /// center.
    convenience init() {
        let defaults = UserDefaults.standard
        let root = Self.defaultProjectRoot(defaults: defaults)
        let preferences = PreferencesStore(projectRoot: root).load()
        let sessions = ClusterCatalog.all.map { profile in
            let saved = preferences.clusters[profile.id.rawValue]
            return ClusterSession(
                profile: profile,
                isEnabled: saved?.enabled ?? true,
                hostname: saved?.hostname
            )
        }
        self.init(
            sessions: sessions,
            preferences: preferences,
            projectRoot: root,
            defaults: defaults,
            credentials: KeychainCredentialStore(),
            notificationService: JobNotificationService(),
            sharingService: SessionSharingService(),
            autoConnectState: AutoConnectStore.merged(
                root: AutoConnectStore(projectRoot: root).load(),
                user: AutoConnectStore(userDirectory: AppStateChannel.defaultDirectory).load()
            ),
            appStateDirectory: AppStateChannel.defaultDirectory
        )
    }

    /// Designated initializer with every dependency injected (tests).
    init(
        sessions: [ClusterSession],
        preferences: AppPreferences,
        projectRoot: String,
        defaults: UserDefaults,
        credentials: CredentialStore,
        notificationService: JobNotificationService,
        sharingService: (any SessionSharingReconciling)? = nil,
        autoConnectState: AutoConnectState = AutoConnectState(),
        clock: @escaping () -> Date = Date.init,
        isUserPresent: @escaping () -> Bool = { UserPresence.isActive() },
        hardwareIdleSeconds: @escaping () -> TimeInterval = { UserPresence.secondsSinceLastHardwareInput() },
        calendar: @escaping () -> Calendar = { Calendar.autoupdatingCurrent },
        appStateDirectory: URL? = nil,
        uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.sessions = sessions
        self.sharingService = sharingService
        self.clock = clock
        self.isUserPresent = isUserPresent
        self.hardwareIdleSeconds = hardwareIdleSeconds
        self.uptime = uptime
        self.calendar = calendar
        appStateChannel = appStateDirectory.map { AppStateChannel(directory: $0, now: clock) }
        userStateDirectory = appStateDirectory
        announcedStop = autoConnectState.budget.stop
        var policy = AutoReconnectPolicy(
            budget: autoConnectState.budget,
            lastRequestAcceptedAt: autoConnectState.lastRequestAcceptedAt,
            provisionalSuccesses: Dictionary(uniqueKeysWithValues: autoConnectState.provisionalSuccesses.map { key, success in
                (ClusterID(rawValue: key), success)
            })
        )
        if let lost = autoConnectState.requestedSignInSince {
            // The last run ended while a requested sign-in's helper ran.
            let away = preferences.reconnectAutomatically && preferences.reconnectWhileAway
            policy.requestLost(at: lost, mode: away ? .alsoWhileAway : .whilePresent)
        }
        if let lost = autoConnectState.automaticSignInSince {
            // The last run ended while an automatic sign-in's helper ran,
            // without seeing how it went: a push may have gone out.
            let away = preferences.reconnectAutomatically && preferences.reconnectWhileAway
            policy.automaticSignInLost(at: lost, mode: away ? .alsoWhileAway : .whilePresent)
        }
        autoReconnect = policy
        intents = autoConnectState.intents
        if !autoConnectState.intents.isEmpty {
            if let lastRun = autoConnectState.lastRunAt {
                if AutoConnectState.anotherAppRan(since: lastRun, projectRoot: projectRoot) {
                    // Another build ran here since (a rollback): what it
                    // left signed in or signed out is unknown, so these
                    // intents count nothing.
                    Log.sharing.notice("Another build of the app ran since this one last did: the clusters left signed in then count as no drop")
                    intents = [:]
                }
            } else {
                // No heartbeat: an older build wrote them (one from before
                // the heartbeat existed). When it last ran, and what ran
                // since, is unknown, so they count nothing either.
                Log.sharing.notice("The record has no run heartbeat (an older build wrote it): the clusters left signed in then count as no drop")
                intents = [:]
            }
        }
        lastRunAt = autoConnectState.lastRunAt
        keychainDenied = autoConnectState.keychainDenied
        keychainNeedsUser = autoConnectState.keychainDenied
        lastSavedAutoConnectState = autoConnectState
        self.defaults = defaults
        self.credentials = credentials
        self.notificationService = notificationService
        self.projectRoot = projectRoot
        self.appliedProjectRoot = projectRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        username = preferences.username
        connectionRoute = preferences.route
        jumpHostname = preferences.jumpHostname
        duoOption = preferences.duoOption
        rememberPassword = preferences.rememberPassword
        // Away mode exists for Terminal and Claude sessions: on, it brings
        // sharing with it, whatever a hand-edited or older preferences file
        // says (`didSet` does not run in an initializer).
        shareSessions = preferences.shareSessions || (preferences.reconnectAutomatically && preferences.reconnectWhileAway)
        sampleJobUsage = preferences.sampleJobUsage
        schedulingDetails = preferences.schedulingDetails
        menuBarTitleMode = preferences.menuBarTitleMode
        reconnectAutomatically = preferences.reconnectAutomatically
        reconnectWhileAway = preferences.reconnectWhileAway
        quietHours = preferences.quietHours
        retryWaitMinutes = PushBudget.validRetryWaitMinutes(preferences.retryWaitMinutes)
        notifyWhenGPUFrees = defaults.bool(forKey: Self.notifyWhenGPUFreesKey)
        selection = SidebarSelection(storageKey: preferences.selection) ?? .overview
        if case .cluster(let id) = selection, !sessions.contains(where: { $0.id == id }) {
            selection = .overview
        }
        notificationAuthorizationSummary = notificationService.authorization.summary
        notificationPermissionAction = notificationService.authorization.permissionAction
        notificationService.onAuthorizationChange = { [weak self] authorization in
            self?.applyNotificationAuthorization(authorization)
        }
        for session in sessions {
            session.host = self
            // Forward session changes so views observing only the
            // coordinator (menu bar, overview) repaint too. Sessions publish
            // only real changes, so this stays cheap.
            session.objectWillChange
                .sink { [weak self] _ in self?.objectWillChange.send() }
                .store(in: &cancellables)
        }
    }

    #if DEBUG
    /// Preview/test model: wires the given sessions to this coordinator but
    /// starts nothing — no preferences or Keychain access, no notification
    /// prompt, no refresh timers, no SSH. Used by the offscreen preview
    /// renderer (scripts/render_previews.sh).
    convenience init(previewSessions: [ClusterSession], projectRoot: String, username: String = "preview-user") {
        var preferences = AppPreferences()
        preferences.username = username
        self.init(
            sessions: previewSessions,
            preferences: preferences,
            projectRoot: projectRoot,
            defaults: UserDefaults(suiteName: "local.aire.monitor.previews") ?? .standard,
            credentials: EmptyCredentialStore(),
            notificationService: JobNotificationService(poster: nil),
            // Renders must not depend on who is at the Mac running them.
            isUserPresent: { false },
            hardwareIdleSeconds: { .infinity }
        )
        notificationAuthorizationSummary = "Allowed"
        notificationPermissionAction = nil
    }
    #endif

    /// Begins monitoring: notification permission, Keychain status,
    /// preference persistence, every session's cache and probe, and the
    /// widget-lease heartbeat. Called once, from applicationDidFinishLaunching
    /// (a notification request made while the app is still launching fails).
    func start() {
        guard !hasStarted else {
            return
        }
        hasStarted = true
        Log.app.notice("Leeds HPC Monitor started: \(BuildInfo.summary(), privacy: .public), pid \(ProcessInfo.processInfo.processIdentifier, privacy: .public)")
        Log.app.info("Starting with project root \(self.appliedProjectRoot, privacy: .private)")
        Log.sharing.notice("Settings loaded from the preferences file: \(self.autoConnectSettingsLine, privacy: .public)")
        notificationService.configure()
        refreshSavedPasswordStatus()
        startSavedPasswordMonitoring()
        startActivationMonitoring()
        startPreferencePersistence()
        startRouteMonitoring()
        startProjectRootMonitoring()
        validateProjectRoot()
        for session in sessions {
            session.start()
        }
        startHeartbeat()
        noteRunning(force: true)
        notificationService.onAction = { [weak self] action in
            self?.handleNotificationAction(action)
        }
        startAppStateChannel()
        startSessionContinuity()
        probeKeychainSilently()
    }

    /// App termination: cancels sign-ins (their helper process groups get
    /// SIGTERM synchronously, so a late Duo approval cannot build a master
    /// after the app is gone), flushes each session's cache and removes the
    /// widget leases, and saves preferences.
    func prepareForTermination() {
        isTerminating = true
        latePassword = nil
        cancelLogins(byUser: false)
        noteRunning(force: true)
        // `hpc-session` sees at once that nothing can sign in now.
        appStateChannel?.withdrawStatus()
        appStateChannel?.stop()
        heartbeat?.invalidate()
        heartbeat = nil
        // The masters outlive the app, and so do their shared links.
        continuityTimer?.invalidate()
        continuityTimer = nil
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        if let reconnectActivity {
            ProcessInfo.processInfo.endActivity(reconnectActivity)
            self.reconnectActivity = nil
        }
        connectivity?.stop()
        for session in sessions {
            session.prepareForTermination()
        }
        if hasStarted {
            savePreferences()
        }
    }

    // MARK: - Sessions

    func session(for id: ClusterID) -> ClusterSession? {
        sessions.first { $0.id == id }
    }

    var selectedSession: ClusterSession? {
        guard case .cluster(let id) = selection else {
            return nil
        }
        return session(for: id)
    }

    var enabledSessions: [ClusterSession] {
        sessions.filter(\.isEnabled)
    }

    var isAnyLoginActive: Bool {
        sessions.contains { $0.isLoggingIn || $0.isLoginQueued }
    }

    var isAnyRefreshing: Bool {
        sessions.contains { $0.isRefreshing }
    }

    var signInConfiguration: SignInConfiguration {
        SignInConfiguration(
            username: username,
            route: connectionRoute,
            jumpHostname: jumpHostname,
            duoOption: duoOption,
            projectRoot: appliedProjectRoot
        )
    }

    var eventNotifier: ClusterEventNotifying? {
        notificationService
    }

    func session(_ session: ClusterSession, persistenceProblem: String?) {
        if let persistenceProblem {
            persistenceProblems[session.id] = persistenceProblem
            report(.persistence, persistenceProblem)
        } else {
            persistenceProblems[session.id] = nil
            if let remaining = persistenceProblems.values.first {
                report(.persistence, remaining)
            } else {
                clearError([.persistence])
            }
        }
    }

    // MARK: - Sign-in

    /// Plain sign-in to one cluster (the menu bar's Connect). Like every
    /// plain sign-in it reuses a healthy ControlMaster — no teardown, no
    /// Duo push — so it is safe even if the cluster turns out to be live.
    func connect(_ id: ClusterID) {
        guard let session = session(for: id) else {
            return
        }
        enqueueLogins(for: [session], forceReplace: false)
    }

    /// Enabled clusters that are not live, not already signing in, and not
    /// still on their startup / route-change probe — the only ones "Connect
    /// all" may touch. A probing cluster may be about to confirm a live
    /// master; signing it in now would race that probe for nothing.
    var sessionsNeedingSignIn: [ClusterSession] {
        enabledSessions.filter {
            !$0.isLoggedIn && !$0.isLoggingIn && !$0.isLoginQueued && $0.presentation.phase != .checking
        }
    }

    /// Plain sign-in for clusters that are not live (Connect, Connect all,
    /// Return in the password field). A healthy ControlMaster found on the
    /// way is reused — no teardown, no Duo push (HPC_FORCE_RELOGIN is not
    /// set).
    func signIn(_ ids: [ClusterID]) {
        enqueueLogins(for: ids.compactMap { session(for: $0) }, forceReplace: false)
    }

    /// Deliberately re-authenticates clusters: replaces each ControlMaster
    /// even when it is healthy (HPC_FORCE_RELOGIN=1, one Duo push each).
    /// Callers must confirm first: open terminals on those clusters close.
    func reconnect(_ ids: [ClusterID]) {
        enqueueLogins(for: ids.compactMap { session(for: $0) }, forceReplace: true)
    }

    /// "Renew all": signs in to `ids` again from scratch — on the rash
    /// route the shared jump master first — so every session's age starts
    /// over (the bedtime refresh before a long unattended stretch). Like
    /// Reconnect it replaces healthy masters, one Duo push per leg, so
    /// callers confirm first (`renewConfirmation()`).
    func renew(_ ids: [ClusterID]) {
        enqueueLogins(
            for: ids.compactMap { session(for: $0) },
            forceReplace: true,
            renewJumpHost: connectionRoute == .rashJump
        )
    }

    /// Signs out of one cluster: closes its ControlMaster, which ends every
    /// terminal and transfer on it — callers confirm first
    /// (`runningTerminalCount(on:)`). The last snapshot stays on screen.
    /// When this leaves nothing else on the rash route, the shared jump
    /// master is offered for closing too (the stop helper still keeps it if
    /// anything rides on it).
    func disconnect(_ id: ClusterID) {
        guard let session = session(for: id) else {
            return
        }
        let stopJump = Self.disconnectLeavesJumpHostUnused(session, among: sessions)
        // Recorded before anything closes: a crash midway must not read as
        // a drop at the next launch.
        endIntent(for: id)
        autoReconnect.forget(id)
        lastDrops[id] = nil
        dropIdentities[id] = nil
        Task { [weak self] in
            await session.disconnect(stopJumpIfUnused: stopJump)
            // A cluster that had dropped changes no published state here,
            // yet its links (kept while its master might answer) go now.
            self?.scheduleSharingPass()
        }
    }

    /// True when `leaving` is on the rash route and no other enabled
    /// cluster is live, signing in or queued through the same jump master.
    static func disconnectLeavesJumpHostUnused(_ leaving: ClusterSession, among sessions: [ClusterSession]) -> Bool {
        let target = leaving.settings
        guard target.useJumpHost, !target.jumpControlPath.isEmpty else {
            return false
        }
        return !sessions.contains { other in
            other !== leaving
                && other.isEnabled
                && (other.isLoggedIn || other.isLoggingIn || other.isLoginQueued)
                && other.settings.useJumpHost
                && other.settings.jumpControlPath == target.jumpControlPath
        }
    }

    /// Stops every queued and running sign-in. The running helper's process
    /// group is signalled at once, and no queued cluster sends a Duo push.
    /// The user asking for that also stops automatic sign-in until they
    /// sign in themselves.
    func cancelLogins() {
        cancelLogins(byUser: true)
    }

    private func cancelLogins(byUser: Bool) {
        if byUser {
            autoReconnect.userCancelledEverything(at: clock())
        } else if automaticSignInSince != nil {
            // Quitting while an automatic sign-in's helper runs: a push may
            // still be on its way, and nobody will see how it ends.
            autoReconnect.automaticSignInLost(at: clock(), mode: reconnectMode)
            automaticSignInSince = nil
        } else if requestedSignInSince != nil {
            // The same for a requested one; further requests wait.
            autoReconnect.requestLost(at: clock(), mode: reconnectMode)
            requestedSignInSince = nil
        }
        persistAutoConnectState()
        loginChainGeneration += 1
        // The tail link stops as soon as it resumes. It is deliberately kept
        // as `loginChain`: a sign-in requested right after this waits for
        // the cancelled chain to unwind instead of racing it.
        loginChain?.cancel()
        for session in sessions {
            session.cancelLogin()
        }
    }

    /// Terminal tabs whose ssh is still running on `ids` — what a reconnect
    /// or disconnect would end.
    func runningTerminalCount(on ids: [ClusterID]) -> Int {
        ids.compactMap { session(for: $0) }
            .reduce(0) { $0 + $1.terminals.sessions.filter(\.isRunning).count }
    }

    /// Where a sign-in comes from decides which password it may send, how
    /// the Keychain is read, and how its outcome counts.
    enum SignInOrigin: Equatable {
        /// Connect, Connect all, Return: the typed password, else the saved
        /// one.
        case manual
        /// "Sign In Now" (a notification, the menu): the saved password
        /// only; the user is at the Mac.
        case savedPasswordOnly
        /// `hpc-session reconnect`: the saved password only, read without a
        /// prompt (nobody may be there). Asked again before every cluster
        /// (`AutoReconnectPolicy.mayContinueRequest`), and stopped after a
        /// sign-in that may have pushed without ending in a session: one
        /// request, at most one push that can go unanswered.
        case requested
        /// The app by itself after a drop (`AutoReconnectPolicy`).
        case automatic

        var isRequested: Bool {
            self == .requested
        }

        /// How the log names it.
        var logName: String {
            switch self {
            case .manual:
                return "Connect"
            case .savedPasswordOnly:
                return "Sign In Now"
            case .requested:
                return "hpc-session reconnect"
            case .automatic:
                return "automatic"
            }
        }
    }

    /// `origin` (see `SignInOrigin`): an automatic sign-in's outcomes are
    /// recorded in `AutoReconnectPolicy` so a declined or unanswered push is
    /// never followed by another. Returns the clusters it queued.
    @discardableResult
    private func enqueueLogins(
        for targets: [ClusterSession],
        forceReplace: Bool,
        renewJumpHost: Bool = false,
        origin: SignInOrigin = .manual
    ) -> [ClusterID] {
        let candidates = targets.filter { $0.isEnabled && !$0.isLoggingIn && !$0.isLoginQueued }
        guard !candidates.isEmpty else {
            return []
        }
        let account = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !account.isEmpty else {
            report(.signIn, "Username is required.")
            return []
        }
        if connectionRoute == .rashJump,
           jumpHostname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            report(.signIn, "Jump host is required for the rash jump route.")
            return []
        }
        // Only a sign-in the user started in the window sends what is typed
        // in the field; every other one sends the saved password only.
        let typedPassword = origin == .manual ? password : ""
        let useSavedPassword = typedPassword.isEmpty && rememberPassword && !savedPasswordRejected
        guard !typedPassword.isEmpty || useSavedPassword else {
            if origin == .manual || origin == .savedPasswordOnly {
                report(.signIn, missingPasswordMessage)
            }
            return []
        }
        clearError([.signIn, .widget])
        for session in candidates {
            session.markLoginQueued()
        }

        let previous = loginChain
        let ids = candidates.map(\.id)
        let configuration = signInConfiguration
        let generation = loginChainGeneration
        let accounts = useSavedPassword ? [keychainAccount(for: account)] + legacyKeychainAccounts(for: account) : []
        let credentials = self.credentials
        // An automatic read never holds the chain: with nobody at the Mac it
        // may not show the access prompt at all, and either way it gives up
        // after a while, the prompt (if any) staying up for the user.
        let attended = !isAwayModeOn || isUserPresent()
        // A late read's password, for this account's next automatic sign-in
        // only; any sign-in drops it.
        if origin == .manual || origin == .savedPasswordOnly {
            // The user's own sign-in: a read still out may return what
            // their sign-in is about to replace.
            passwordEpoch += 1
        }
        let epoch = passwordEpoch
        var reusedPassword: String?
        if let late = latePassword {
            latePassword = nil
            if useSavedPassword, case .automatic = origin, late.user == account,
               clock().timeIntervalSince(late.at) <= Self.latePasswordLifetime {
                reusedPassword = late.password
            }
        }
        let keychainRead: (allowingUI: Bool, timeout: TimeInterval)?
        switch origin {
        case _ where reusedPassword != nil:
            keychainRead = nil
        case .automatic:
            keychainRead = (allowingUI: attended, timeout: attended ? keychainTimeouts.attended : keychainTimeouts.unattended)
        case .requested:
            keychainRead = (allowingUI: false, timeout: keychainTimeouts.unattended)
        case .manual, .savedPasswordOnly:
            keychainRead = nil
        }
        if keychainRead != nil {
            keychainReadInFlight = true
        }
        loginChain = Task { [weak self] in
            var loginPassword: String? = typedPassword
            if let reusedPassword {
                loginPassword = reusedPassword
            } else if useSavedPassword {
                let lookup: SavedPasswordLookup
                if let keychainRead {
                    lookup = await Self.readSavedPassword(
                        accounts: accounts,
                        in: credentials,
                        allowingUI: keychainRead.allowingUI,
                        timeout: keychainRead.timeout
                    ) { late in
                        Task { @MainActor in
                            self?.lateKeychainRead(late, user: account, epoch: epoch)
                        }
                    }
                } else {
                    // On the Keychain queue: a read can sit behind a
                    // SecurityAgent prompt for as long as the user leaves it
                    // (and awaiting it is not interrupted by a cancel).
                    lookup = await Self.onKeychainQueue {
                        Self.lookUpSavedPassword(accounts: accounts, in: credentials)
                    }
                }
                loginPassword = self?.savedPassword(
                    from: lookup,
                    for: ids,
                    generation: generation,
                    origin: origin,
                    timedRead: keychainRead != nil,
                    attended: keychainRead?.allowingUI ?? true
                )
            }
            // Finish only after the link ahead, even with nothing to sign
            // in: the next link awaits this one, and must never overtake a
            // sign-in still running — or still unwinding from a cancel —
            // ahead of it.
            await previous?.value
            guard let loginPassword else {
                // A request's clusters never got their turn: the report
                // says why, so `reconnect --wait` stops at once.
                if origin.isRequested {
                    self?.requestEndedBeforeItsChain(ids, generation: generation)
                }
                return
            }
            await self?.runLoginChain(
                ids: ids,
                password: loginPassword,
                typedPassword: typedPassword,
                usedSavedPassword: useSavedPassword,
                account: account,
                configuration: configuration,
                forceReplace: forceReplace,
                renewJumpHost: renewJumpHost,
                origin: origin,
                generation: generation
            )
        }
        return ids
    }

    /// The saved password a link's Keychain lookup found, or nil after
    /// abandoning the link's queue with the reason. A link cancelled while
    /// its lookup waited (behind a SecurityAgent prompt, say) returns nil
    /// without touching any session: `cancelLogins()` already un-queued its
    /// clusters, and whatever is queued on them now belongs to a newer link.
    private func savedPassword(
        from lookup: SavedPasswordLookup,
        for ids: [ClusterID],
        generation: Int,
        origin: SignInOrigin,
        timedRead: Bool,
        attended: Bool
    ) -> String? {
        if timedRead, lookup != .timedOut {
            keychainReadInFlight = false
        }
        if case .found = lookup {
            keychainFound()
        }
        guard loginChainGeneration == generation, !Task.isCancelled else {
            return nil
        }
        if origin == .automatic {
            return automaticSavedPassword(from: lookup, for: ids, attended: attended)
        }
        if origin.isRequested, lookup == .needsUser || lookup == .timedOut {
            // The silent check said it could; it cannot now.
            keychainNeedsUser = true
            probeKeychainSilently()
        }
        switch lookup {
        case .found(let saved):
            return saved
        case .notFound:
            abandonQueuedLogins(ids, error: missingPasswordMessage)
        case .denied, .needsUser, .timedOut:
            abandonQueuedLogins(
                ids,
                error: origin.isRequested
                    ? "The saved password could not be read without asking (hpc-session reconnect): click Allow now in the session bar or Settings > Sessions, then Always Allow."
                    : "Keychain access was denied — type your password, or allow access when macOS asks."
            )
        case .failed(let reason):
            abandonQueuedLogins(
                ids,
                error: "Could not read the saved password from Keychain (\(reason)) — type your password."
            )
        }
        return nil
    }

    /// An automatic sign-in's Keychain read. A failure sends nothing and
    /// raises no error box: the session bar says what it waits for. A
    /// prompt the user denied (or a read that failed outright while they
    /// were there) is not asked again by itself.
    private func automaticSavedPassword(from lookup: SavedPasswordLookup, for ids: [ClusterID], attended: Bool) -> String? {
        let now = clock()
        var denied = false
        var notFound = false
        switch lookup {
        case .found(let saved):
            return saved
        case .notFound:
            // Held until a password is saved again: an existence check that
            // still says "saved" must not make this read again at once.
            Log.keychain.notice("Automatic sign-in: no saved password")
            notFound = true
            refreshSavedPasswordStatus()
        case .needsUser, .timedOut:
            Log.keychain.notice("Automatic sign-in: reading the saved password needs you (\(String(describing: lookup), privacy: .public))")
            keychainNeedsUser = true
        case .denied:
            Log.keychain.notice("Automatic sign-in: Keychain access denied")
            keychainNeedsUser = true
            denied = attended
        case .failed(let reason):
            Log.keychain.error("Automatic sign-in: Keychain read failed: \(reason, privacy: .public)")
            keychainNeedsUser = true
            denied = attended
        }
        if denied {
            keychainDenied = true
        }
        for id in ids {
            session(for: id)?.cancelQueuedLogin(reason: "Sign-in needs your password")
            autoReconnect.keychainUnavailable(id, at: now, mode: reconnectMode, denied: denied, notFound: notFound)
        }
        considerAutomaticSignIn()
        return nil
    }

    /// A read that gave up waiting (behind a prompt) finally returned: the
    /// user answered the prompt. Allowed: the clusters waiting on it try at
    /// once. Denied: they wait for the user.
    private func lateKeychainRead(_ lookup: SavedPasswordLookup, user: String, epoch: Int) {
        keychainReadInFlight = false
        switch lookup {
        case .found(let password):
            // Used by the next automatic sign-in instead of a second read
            // (and a second prompt, after "Allow" rather than "Always"),
            // unless the password may have changed since the read began.
            if epoch == passwordEpoch {
                latePassword = (user: user, password: password, at: clock())
            } else {
                Log.keychain.info("A late Keychain read returned after the password changed: what it found is not kept")
            }
            keychainFound()
        case .denied, .failed:
            keychainDenied = true
            autoReconnect.keychainAnswered(allowed: false, at: clock())
        case .notFound, .needsUser, .timedOut:
            break
        }
        considerAutomaticSignIn()
    }

    /// The saved password was read: nothing waits on the Keychain any more.
    /// A silent check follows: whether it can be read again with nobody
    /// there is what "armed" needs.
    private func keychainFound(probing: Bool = true) {
        keychainNeedsUser = false
        keychainDenied = false
        var policy = autoReconnect
        policy.keychainAnswered(allowed: true, at: clock())
        if policy != autoReconnect {
            autoReconnect = policy
        }
        if probing {
            probeKeychainSilently()
        }
    }

    private func runLoginChain(
        ids: [ClusterID],
        password loginPassword: String,
        typedPassword: String,
        usedSavedPassword: Bool,
        account: String,
        configuration: SignInConfiguration,
        forceReplace: Bool,
        renewJumpHost: Bool,
        origin: SignInOrigin,
        generation: Int
    ) async {
        let automatic = origin == .automatic
        // Nobody may be watching: no master that still answers is closed.
        let unattended = automatic || origin.isRequested
        // A request's clusters that never got their turn say so.
        defer {
            if origin.isRequested {
                for id in ids {
                    reportRequested(id, "not-attempted", onlyIfPending: true)
                }
            }
        }
        // Whatever happened, look again: the next retry, the budget, quiet
        // hours.
        defer {
            if !isTerminating {
                considerAutomaticSignIn()
            }
        }
        // Only the first cluster that actually signs in renews the shared
        // jump master; the others ride the new one.
        var jumpRenewalPending = renewJumpHost
        // A renewal that stops early leaves the clusters after it without
        // the jump master they rode on: the user's doing, not a drop.
        func endInterruptedRenewal(from start: Int) {
            guard renewJumpHost, !jumpRenewalPending, start < ids.count else {
                return
            }
            for remaining in ids[start...] where session(for: remaining)?.endedByInterruptedRenewal() == true {
                endIntent(for: remaining)
            }
        }
        for (index, id) in ids.enumerated() {
            // A cancelled link stops without touching any session's queue:
            // `cancelLogins()` already un-queued every cluster it held, and
            // a cluster queued again since belongs to a newer link (maybe
            // with a newly typed password) that must not be dropped.
            guard loginChainGeneration == generation, !Task.isCancelled, !isTerminating else {
                if !isTerminating {
                    endInterruptedRenewal(from: index)
                }
                return
            }
            guard let session = session(for: id) else {
                continue
            }
            if automatic {
                // The gate allowed this link when it started; an earlier
                // cluster's push, quiet hours or the Keychain wait may have
                // changed that since. Asked again for every cluster.
                let gate = autoReconnect.mayContinueAutomaticSignIn(of: id, in: reconnectContext(now: clock()))
                guard gate == .allowed else {
                    Log.sharing.notice("Automatic sign-in of \(id.rawValue, privacy: .public) held back: \(String(describing: gate), privacy: .public)")
                    for remaining in ids[index...] {
                        self.session(for: remaining)?.cancelQueuedLogin(reason: "Waiting to sign in again")
                    }
                    notAttempted(ids[index...], automatic: true)
                    return
                }
                // The identity may have been edited since the chain started:
                // never sign in anything but what dropped.
                guard isDroppedIdentity(id, session.settings(using: configuration)) else {
                    Log.sharing.notice("Automatic sign-in of \(id.rawValue, privacy: .public) dropped: the account, host or route changed since the drop")
                    session.cancelQueuedLogin(reason: "Sign in to continue")
                    autoReconnect.forget(id)
                    continue
                }
                // Recorded before the helper can send a push: a crash from
                // here on still counts it. If it cannot be recorded, the
                // helper does not run.
                automaticSignInSince = clock()
                sleptDuringAutomaticAttempt = false
                guard persistAutoConnectState() else {
                    automaticSignInSince = nil
                    Log.sharing.error("Automatic sign-in of \(id.rawValue, privacy: .public) held back: its record could not be saved")
                    for remaining in ids[index...] {
                        self.session(for: remaining)?.cancelQueuedLogin(reason: "Waiting to sign in again")
                    }
                    notAttempted(ids[index...], automatic: true)
                    return
                }
                // From here on it may push (the lost-attempt sweep counts
                // its awake time).
                autoReconnect.helperStarted(id, uptime: uptime())
            }
            // Whether automatic sign-in was stopped as this cluster's
            // helper starts (`recordRequested`).
            var requestedWhileStopped = false
            if origin.isRequested {
                // An earlier cluster's push, a cancel or a record that
                // stopped saving may have changed what the request may do.
                if let refusal = autoReconnect.mayContinueRequest(in: reconnectContext(now: clock()), userAskedNow: requestAllowsQuietHours) {
                    Log.sharing.notice("Requested sign-in of \(id.rawValue, privacy: .public) held back: \(String(describing: refusal), privacy: .public)")
                    for remaining in ids[index...] {
                        self.session(for: remaining)?.cancelQueuedLogin(reason: "Not signed in: \(requestRefusalText(refusal))")
                    }
                    return
                }
                // Only what dropped, as it was: never a cluster paused since,
                // nor another account, host or route.
                guard !session.isPaused, isDroppedIdentity(id, session.settings(using: configuration)) else {
                    Log.sharing.notice("Requested sign-in of \(id.rawValue, privacy: .public) dropped: paused, or the account, host or route changed since the drop")
                    session.cancelQueuedLogin(reason: "Not signed in: \(session.displayName) was paused or changed since it dropped; sign in at the Mac")
                    reportRequested(id, "not-attempted")
                    continue
                }
                requestedWhileStopped = autoReconnect.budget.stop != nil
                // As for an automatic sign-in: recorded before the helper
                // can push, or the helper does not run.
                requestedSignInSince = clock()
                guard persistAutoConnectState() else {
                    requestedSignInSince = nil
                    Log.sharing.error("Requested sign-in of \(id.rawValue, privacy: .public) held back: its record could not be saved")
                    for remaining in ids[index...] {
                        self.session(for: remaining)?.cancelQueuedLogin(reason: "Sign-in held back: its record could not be saved")
                    }
                    return
                }
            }
            if origin.isRequested {
                reportRequested(id, "signing-in")
            }
            Log.login.notice("Sign-in of \(id.rawValue, privacy: .public) starting (\(origin.logName, privacy: .public)\(forceReplace ? ", replacing its session" : "", privacy: .public))")
            let outcome = await session.performLogin(
                password: loginPassword,
                configuration: configuration,
                forceReplace: forceReplace,
                renewJumpHost: jumpRenewalPending,
                unattended: unattended
            )
            // Quitting: the quit already counted what was running.
            guard !isTerminating else {
                return
            }
            if automatic {
                automaticSignInSince = nil
            }
            if origin.isRequested {
                requestedSignInSince = nil
            }
            if outcome != .skipped {
                jumpRenewalPending = false
            }
            // The Mac slept before any Duo prompt of this automatic attempt
            // was seen: it was interrupted, and sent no push to count. Only
            // when nothing better than "unproven" came back AND the app saw
            // no prompt itself: an unknown exit status reads "unproven" even
            // after a push went out.
            var duo = session.lastLoginDuo
            if automatic, sleptDuringAutomaticAttempt, duo == .unproven, !session.lastLoginSawDuoPrompt {
                Log.sharing.notice("\(id.rawValue, privacy: .public): the Mac slept during the automatic sign-in before any Duo prompt: interrupted, not counted")
                duo = DuoPush.none
            }
            Log.login.notice("Sign-in of \(id.rawValue, privacy: .public) (\(origin.logName, privacy: .public)) ended: \(String(describing: outcome), privacy: .public), Duo push \(duo.rawValue, privacy: .public)")
            if automatic {
                sleptDuringAutomaticAttempt = false
            }
            if origin.isRequested {
                reportRequested(id, Self.requestReportWord(outcome, duo: duo))
            }
            // What the outcome's charge changes (a late success may take
            // back exactly that).
            let budgetBeforeOutcome = autoReconnect.budget
            switch origin {
            case .requested:
                autoReconnect.recordRequested(
                    outcome,
                    for: id,
                    at: clock(),
                    duo: duo,
                    mode: reconnectMode,
                    whileStopped: requestedWhileStopped
                )
            case .manual, .savedPasswordOnly, .automatic:
                autoReconnect.record(
                    outcome,
                    for: id,
                    automatic: automatic,
                    at: clock(),
                    duo: duo,
                    mode: reconnectMode
                )
            }
            // A push counted as not ending in a session (never a decline or
            // a cancel): if the session turns up live soon, it did after all.
            switch (outcome, duo) {
            case (.succeeded, _), (.cancelled, _), (.skipped, _):
                chargedAutomaticAttempts[id] = nil
            case (_, .unanswered), (_, .unproven), (_, .approved):
                if automatic {
                    chargedAutomaticAttempts[id] = AutoReconnectPolicy.ChargedAttempt(
                        at: clock(),
                        identity: session.settings(using: configuration).controlPath,
                        budgetBefore: budgetBeforeOutcome,
                        budgetAfter: autoReconnect.budget,
                        chain: autoReconnect.plan(of: id)?.lastAttemptAt
                    )
                }
            default:
                chargedAutomaticAttempts[id] = nil
            }
            if forceReplace, outcome != .skipped {
                if case .succeeded = outcome {} else {
                    // A replacement the user asked for failed or was
                    // cancelled: the old session is gone (the starter closes
                    // it first), and the cluster stays signed out, as the
                    // confirmation said. If it survived, the follow-up probe
                    // finds it live and writes the intent again.
                    endIntent(for: id)
                }
            }
            if case .succeeded = outcome, !automatic {
                // The user (or their request) signed in: whatever needed them
                // for the Keychain is worth another (silent) try.
                keychainNeedsUser = false
                keychainDenied = false
            }
            persistAutoConnectState()
            // Cancelled while this cluster signed in: its own outcome is
            // still handled below, but the clusters after it are left alone,
            // as above.
            let isCurrent = loginChainGeneration == generation
            switch outcome {
            case .succeeded(let passwordVerified):
                // Only a password a server just accepted may replace the
                // saved one or lift its "rejected" flag. A sign-in that
                // merely reused open sessions never sent it. Any but the
                // user's own sent the saved password itself: nothing to
                // save, and no second Keychain read while nobody may be
                // there.
                if passwordVerified, origin == .manual {
                    persistPasswordIfNeeded(typedPassword: typedPassword, loginPassword: loginPassword, account: account)
                }
                if !typedPassword.isEmpty, password == typedPassword {
                    password = ""
                }
                if !automatic, origin != .requested {
                    set(\.passwordRefusal, nil)
                }
                lastDrops[id] = nil
                // Terminal and Claude sessions ride this session again now,
                // not at the next pass.
                scheduleSharingPass()
            case .passwordRejected, .passwordExpired, .jumpHostFailed, .duoNotApproved:
                if origin == .manual || origin == .savedPasswordOnly, outcome == .passwordRejected || outcome == .passwordExpired {
                    set(\.passwordRefusal, PasswordRefusal(
                        message: outcome == .passwordExpired
                            ? "The password has expired (seen while signing in to \(session.displayName)). Change it first, then sign in with the new one."
                            : "\(session.displayName) rejected the password. Check it and sign in again.",
                        at: clock()
                    ))
                }
                if usedSavedPassword, outcome == .passwordRejected || outcome == .passwordExpired {
                    // Never send a known-bad saved password again (each
                    // attempt counts toward the account lockout). A Duo
                    // push that was not approved says nothing about the
                    // password — it was accepted — so it is never flagged.
                    flagSavedPasswordRejected(account: account)
                }
                // Every queued login was about to send the same password,
                // retry the same shared rash leg, or push another Duo
                // request nobody is approving; stop them all rather than
                // pushing the account towards a lockout or sending
                // pointless Duo pushes.
                let reason: String
                switch outcome {
                case .passwordExpired:
                    reason = "Skipped — the password has expired (seen while signing in to \(session.displayName))"
                case .jumpHostFailed:
                    reason = "Skipped — the rash jump host sign-in failed"
                case .duoNotApproved:
                    reason = "Skipped — Duo approval was not completed for \(session.displayName)"
                default:
                    reason = "Skipped — the password was rejected while signing in to \(session.displayName)"
                }
                // Deliberately not limited to this link's clusters, even when
                // it was cancelled meanwhile: a newer link may be about to
                // send the very password that was just refused.
                for other in sessions {
                    other.cancelQueuedLogin(reason: reason)
                }
                notAttempted(ids[(index + 1)...], automatic: automatic, after: id)
                endInterruptedRenewal(from: index + 1)
                return
            case .timedOut, .cancelled:
                // Nobody is answering Duo (or the user said stop): do not
                // push the next cluster at them.
                let reason = outcome == .cancelled
                    ? "Sign-in cancelled"
                    : "Skipped — the sign-in to \(session.displayName) timed out waiting for Duo"
                if isCurrent {
                    for remaining in ids[(index + 1)...] {
                        self.session(for: remaining)?.cancelQueuedLogin(reason: reason)
                    }
                    notAttempted(ids[(index + 1)...], automatic: automatic, after: id)
                }
                endInterruptedRenewal(from: index + 1)
                return
            case .failed where automatic && session.lastLoginDuo != .none:
                // A push went out (or may have) and no session came of it:
                // the budget decides about the next one, not this link.
                for remaining in ids[(index + 1)...] {
                    self.session(for: remaining)?.cancelQueuedLogin(reason: "Waiting to sign in again")
                }
                notAttempted(ids[(index + 1)...], automatic: true, after: id)
                return
            case .failed where origin.isRequested && session.lastLoginDuo != .none:
                // The same for a request: it may cost one push that goes
                // unanswered, never a second.
                for remaining in ids[(index + 1)...] {
                    self.session(for: remaining)?.cancelQueuedLogin(reason: "Skipped — the sign-in to \(session.displayName) did not end in a session")
                }
                return
            case .failed, .skipped:
                continue
            }
        }
    }

    /// Automatic sign-ins the queue stopped before their turn: they sent no
    /// push, and wait for the next chance (the budget still applies) instead
    /// of being taken for lost and retried on their own later.
    /// `failed`: the cluster whose outcome stopped the queue. Those behind
    /// it wait as long as it does (it may have failed the very leg they
    /// share), instead of trying again at once.
    private func notAttempted(_ ids: ArraySlice<ClusterID>, automatic: Bool, after failed: ClusterID? = nil) {
        guard automatic else {
            return
        }
        let now = clock()
        var wait: Date?
        if let failed, case .pending(let notBefore)? = autoReconnect.plan(of: failed)?.stage {
            wait = notBefore
        }
        for id in ids {
            autoReconnect.notAttempted(id, at: now, mode: reconnectMode, notBefore: wait)
        }
    }

    private func abandonQueuedLogins(_ ids: [ClusterID], error: String) {
        for id in ids {
            session(for: id)?.cancelQueuedLogin(reason: "Sign-in needs your password")
        }
        report(.signIn, error)
    }

    private var missingPasswordMessage: String {
        if !rememberPassword {
            return "Password is required because Remember in Keychain is disabled."
        }
        if savedPasswordRejected {
            return "The saved password was rejected — type the new password."
        }
        return "Password is required, or save it once in Keychain by signing in with Remember enabled."
    }

    /// Refreshes every enabled cluster. Each session decides how: clusters
    /// with no master (never signed in, signed out) or still on their first
    /// probe are probed quietly instead of painting a red "control master
    /// is not running" error (see ClusterSession.refresh()).
    func refreshAll() {
        for session in enabledSessions {
            session.refresh()
        }
    }

    /// See ClusterSession.refreshQuietly().
    func refreshAllQuietly() {
        for session in enabledSessions {
            session.refreshQuietly()
        }
    }

    // MARK: - Keychain

    /// One Keychain item for the university account: the same password
    /// unlocks rash, AIRE and Calder.
    private func keychainAccount(for user: String) -> String {
        "\(Self.keychainAccountPrefix)\(user)"
    }

    /// Accounts written by single-cluster releases: one per host and route,
    /// plus the original '<user>@leeds'. Read as a fallback and removed once
    /// the password is saved under the shared account.
    private func legacyKeychainAccounts(for user: String) -> [String] {
        var accounts: [String] = []
        let jump = jumpHostname.trimmingCharacters(in: .whitespacesAndNewlines)
        for session in sessions {
            let host = session.configuredSettings.hostname
            accounts.append("explicit:\(user)@\(host):direct")
            if !jump.isEmpty {
                accounts.append("explicit:\(user)@\(host):via:\(jump)")
            }
        }
        accounts.append("\(user)@leeds")
        return accounts
    }

    enum SavedPasswordLookup: Sendable, Equatable, CustomStringConvertible {
        case found(String)
        case notFound
        case denied
        /// A read without the prompt would have needed one.
        case needsUser
        /// Still waiting (behind a prompt) when the automatic read gave up.
        case timedOut
        case failed(String)

        var description: String {
            switch self {
            case .found: return "found"
            case .notFound: return "not found"
            case .denied: return "denied"
            case .needsUser: return "needs the user"
            case .timedOut: return "no answer in time"
            case .failed(let reason): return "failed: \(reason)"
            }
        }
    }

    /// How long an automatic sign-in waits for its Keychain read: with
    /// someone at the Mac (a prompt they can answer), and without (a read
    /// that may not prompt, which should answer at once). Shorter in tests.
    var keychainTimeouts: (attended: TimeInterval, unattended: TimeInterval) = (attended: 120, unattended: 20)

    /// Shared account first, then the legacy ones. Runs off the main actor.
    nonisolated private static func lookUpSavedPassword(
        accounts: [String],
        in credentials: CredentialStore,
        allowingUI: Bool = true
    ) -> SavedPasswordLookup {
        var failure: KeychainError?
        for account in accounts {
            switch credentials.password(for: account, allowingUI: allowingUI) {
            case .success(let password?):
                return .found(password)
            case .success(nil):
                continue
            case .failure(let error):
                if case .accessDenied = error {
                    // One denied prompt answers for every item: do not raise
                    // six more.
                    Log.keychain.error("Keychain access denied while reading the saved password")
                    return .denied
                }
                if case .needsUser = error {
                    // Asking would show the prompt: so would every other item.
                    return .needsUser
                }
                failure = failure ?? error
            }
        }
        if let failure {
            Log.keychain.error("Keychain read failed: \(failure.localizedDescription, privacy: .public)")
            return .failed(failure.localizedDescription)
        }
        return .notFound
    }

    /// The automatic sign-in's Keychain read: on its own queue (a read can
    /// block behind a prompt for as long as it stays up, and must never hold
    /// a thread of the shared pool), and given up after `timeout` so the
    /// sign-in chain is never held behind a prompt nobody answers. A read
    /// that answers after that reaches `onLate`.
    nonisolated private static func readSavedPassword(
        accounts: [String],
        in credentials: CredentialStore,
        allowingUI: Bool,
        timeout: TimeInterval,
        onLate: @escaping @Sendable (SavedPasswordLookup) -> Void
    ) async -> SavedPasswordLookup {
        await withCheckedContinuation { continuation in
            let once = ResumeOnce()
            keychainQueue.async {
                let lookup = lookUpSavedPassword(accounts: accounts, in: credentials, allowingUI: allowingUI)
                if once.claim() {
                    continuation.resume(returning: lookup)
                } else {
                    onLate(lookup)
                }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                if once.claim() {
                    continuation.resume(returning: .timedOut)
                }
            }
        }
    }

    /// Every Keychain call of the app, in order, one at a time (the store
    /// also holds one lock for them: a read that may not prompt switches
    /// user interaction off for the whole process). Its own thread, never
    /// one of the shared pool, which a call waiting behind a prompt would
    /// hold for as long as the prompt stays up.
    nonisolated private static let keychainQueue = DispatchQueue(label: "local.aire.monitor.keychain")

    nonisolated private static func onKeychainQueue<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            keychainQueue.async {
                continuation.resume(returning: body())
            }
        }
    }

    private func persistPasswordIfNeeded(typedPassword: String, loginPassword: String, account user: String) {
        // A password is being saved: a late read's copy has had its day,
        // and so has any read still out.
        latePassword = nil
        passwordEpoch += 1
        guard rememberPassword else {
            return
        }
        let account = keychainAccount(for: user)
        let legacy = legacyKeychainAccounts(for: user)
        let credentials = self.credentials
        let typed = !typedPassword.isEmpty
        Task { [weak self] in
            let outcome: Result<Bool, Error> = await Self.onKeychainQueue {
                // Overwrite only when the user typed a new password or
                // nothing is readable under the shared account yet (first
                // run after upgrading).
                if !typed, case .success(.some) = credentials.password(for: account) {
                    return .success(false)
                }
                do {
                    try credentials.save(loginPassword, for: account)
                    // Complete the migration: the credential now lives under
                    // the shared account, so drop the per-host legacy entries.
                    for legacyAccount in legacy {
                        do {
                            try credentials.delete(account: legacyAccount)
                        } catch {
                            Log.keychain.error("Could not remove a legacy Keychain item: \(error.localizedDescription, privacy: .public)")
                        }
                    }
                    return .success(true)
                } catch {
                    return .failure(error)
                }
            }
            guard let self else {
                return
            }
            switch outcome {
            case .success(let saved):
                if saved {
                    self.keychainWarning = nil
                    self.autoReconnect.passwordSaved(at: self.clock())
                    if typed {
                        // A typed password just worked and is now the saved
                        // one: the old rejection no longer applies.
                        self.clearSavedPasswordRejected(account: user)
                    }
                }
            case .failure(let error):
                Log.keychain.error("Saving the password failed: \(error.localizedDescription, privacy: .public)")
                self.keychainWarning = "Password was not saved to Keychain: \(error.localizedDescription)"
            }
            self.refreshSavedPasswordStatus()
            // A freshly saved item belongs to this build: readable without
            // a prompt from now on, which the silent check confirms.
            self.probeKeychainSilently()
        }
    }

    func forgetSavedPassword() {
        latePassword = nil
        passwordEpoch += 1
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let accounts = [keychainAccount(for: user)] + legacyKeychainAccounts(for: user)
        let credentials = self.credentials
        set(\.offerToForgetSavedPassword, false)
        clearSavedPasswordRejected(account: user)
        Task { [weak self] in
            let failure: String? = await Self.onKeychainQueue {
                for account in accounts {
                    do {
                        try credentials.delete(account: account)
                    } catch {
                        return error.localizedDescription
                    }
                }
                return nil
            }
            guard let self else {
                return
            }
            self.keychainWarning = failure.map { "Could not remove the saved password: \($0)" }
            self.refreshSavedPasswordStatus()
        }
    }

    func dismissForgetSavedPasswordOffer() {
        set(\.offerToForgetSavedPassword, false)
    }

    /// Whether an empty password field will fall back to the saved password.
    var savedPasswordWillBeUsed: Bool {
        rememberPassword && hasSavedPassword && !savedPasswordRejected
    }

    func refreshSavedPasswordStatus() {
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        set(\.savedPasswordRejected, !user.isEmpty && defaults.bool(forKey: Self.rejectedPasswordKeyPrefix + user))
        guard !user.isEmpty else {
            set(\.hasSavedPassword, false)
            savedPasswordChecked = true
            return
        }
        let accounts = [keychainAccount(for: user)] + legacyKeychainAccounts(for: user)
        let credentials = self.credentials
        Task { [weak self] in
            let exists = await Self.onKeychainQueue {
                accounts.contains { credentials.exists(account: $0) }
            }
            guard let self else {
                return
            }
            self.set(\.hasSavedPassword, exists)
            self.savedPasswordChecked = true
            self.considerAutomaticSignIn()
        }
    }

    private func flagSavedPasswordRejected(account user: String) {
        latePassword = nil
        passwordEpoch += 1
        defaults.set(true, forKey: Self.rejectedPasswordKeyPrefix + user)
        set(\.savedPasswordRejected, true)
        keychainWarning = "The saved password was rejected — type the new password."
        Log.keychain.notice("The saved password was rejected; it will not be sent again")
    }

    private func clearSavedPasswordRejected(account user: String) {
        defaults.removeObject(forKey: Self.rejectedPasswordKeyPrefix + user)
        set(\.savedPasswordRejected, false)
    }

    private func startSavedPasswordMonitoring() {
        Publishers.CombineLatest($username, $jumpHostname)
            .dropFirst()
            .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshSavedPasswordStatus()
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - Preferences

    private var currentPreferences: AppPreferences {
        var preferences = AppPreferences()
        preferences.username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        preferences.route = connectionRoute
        preferences.jumpHostname = jumpHostname.trimmingCharacters(in: .whitespacesAndNewlines)
        preferences.duoOption = duoOption.trimmingCharacters(in: .whitespacesAndNewlines)
        preferences.rememberPassword = rememberPassword
        preferences.shareSessions = shareSessions
        preferences.sampleJobUsage = sampleJobUsage
        preferences.schedulingDetails = schedulingDetails
        preferences.menuBarTitleMode = menuBarTitleMode
        preferences.reconnectAutomatically = reconnectAutomatically
        preferences.reconnectWhileAway = reconnectWhileAway
        preferences.quietHours = quietHours
        preferences.retryWaitMinutes = retryWaitMinutes
        preferences.selection = selection.storageKey
        for session in sessions {
            preferences.clusters[session.id.rawValue] = .init(
                enabled: session.isEnabled,
                hostname: session.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return preferences
    }

    /// Persists the password-free preferences shortly after any of them
    /// changes, coalescing keystrokes in the text fields.
    private func startPreferencePersistence() {
        var triggers: [AnyPublisher<Void, Never>] = [
            $username.map { _ in () }.eraseToAnyPublisher(),
            $connectionRoute.map { _ in () }.eraseToAnyPublisher(),
            $jumpHostname.map { _ in () }.eraseToAnyPublisher(),
            $duoOption.map { _ in () }.eraseToAnyPublisher(),
            $rememberPassword.map { _ in () }.eraseToAnyPublisher(),
            $shareSessions.map { _ in () }.eraseToAnyPublisher(),
            $sampleJobUsage.map { _ in () }.eraseToAnyPublisher(),
            $schedulingDetails.map { _ in () }.eraseToAnyPublisher(),
            $menuBarTitleMode.map { _ in () }.eraseToAnyPublisher(),
            $reconnectAutomatically.map { _ in () }.eraseToAnyPublisher(),
            $reconnectWhileAway.map { _ in () }.eraseToAnyPublisher(),
            $quietHours.map { _ in () }.eraseToAnyPublisher(),
            $retryWaitMinutes.map { _ in () }.eraseToAnyPublisher(),
            $selection.map { _ in () }.eraseToAnyPublisher()
        ]
        for session in sessions {
            triggers.append(session.$isEnabled.map { _ in () }.eraseToAnyPublisher())
            triggers.append(session.$hostname.map { _ in () }.eraseToAnyPublisher())
        }
        Publishers.MergeMany(triggers)
            .dropFirst(triggers.count)
            .debounce(for: .milliseconds(500), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.savePreferences()
                }
            }
            .store(in: &cancellables)
    }

    func savePreferences() {
        let root = appliedProjectRoot
        guard !root.isEmpty else {
            return
        }
        do {
            try PreferencesStore(projectRoot: root).save(currentPreferences)
        } catch {
            Log.cache.error("Could not save preferences: \(String(describing: error), privacy: .public)")
            report(.persistence, "Could not save preferences under \(root)/.runtime: \(error.localizedDescription)")
        }
    }

    /// Each route has its own ControlMaster sockets, so a route change
    /// closes the previous route's masters and re-probes every cluster under
    /// the new route.
    private func startRouteMonitoring() {
        $connectionRoute
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in
                // @Published emits from willSet: read the new value on the
                // next turn, once the property holds it.
                Task { @MainActor in
                    guard let self else {
                        return
                    }
                    // Each route has its own sessions: what was signed in or
                    // dropped under the old one is not coming back.
                    for session in self.sessions {
                        self.endIntent(for: session.id)
                        self.autoReconnect.forget(session.id)
                        self.lastDrops[session.id] = nil
                    }
                    for session in self.sessions {
                        session.connectionSettingsDidChange()
                    }
                    self.refreshSavedPasswordStatus()
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - Notifications

    private func applyNotificationAuthorization(_ authorization: NotificationAuthorization) {
        set(\.notificationAuthorizationSummary, authorization.summary)
        set(\.notificationPermissionAction, authorization.permissionAction)
    }

    /// The Notifications settings' permission button: request again, or open System
    /// Settings when denied.
    func performNotificationPermissionAction() {
        notificationService.performPermissionAction()
    }

    /// Whenever the app becomes active: picks up grants or revocations made
    /// in System Settings, and asks again while the permission is still
    /// undetermined (e.g. the launch-time request failed).
    private func startActivationMonitoring() {
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.notificationService.refreshAuthorization(requestIfUndetermined: true)
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - Shared sessions, drops and automatic sign-in

    /// Every master other programs may ride: each live cluster's own, and
    /// on the rash route the shared jump master (as "rash"). A cluster that
    /// dropped (not signed out, nor moved to another route) is listed with
    /// the identity it dropped from: its master may still answer (a drop
    /// the app saw wrongly), and then everything riding it keeps its links.
    /// The sharing pass links only masters that answer and removes links
    /// only for masters proven gone (`SessionSharing.reconcile`). Live
    /// clusters come first, so an alias two masters could serve rides the
    /// live one.
    var sharedMasters: [SharedMaster] {
        var masters: [SharedMaster] = []
        let ordered = enabledSessions.filter(\.isLoggedIn) + enabledSessions.filter { !$0.isLoggedIn }
        for session in ordered {
            guard let identity = session.isLoggedIn ? session.activeConnection : session.droppedIdentity else {
                continue
            }
            masters.append(SharedMaster(
                name: session.id.rawValue,
                displayName: session.displayName,
                hostname: identity.hostname,
                username: identity.username,
                socketPath: identity.controlPath
            ))
            if identity.useJumpHost, !identity.jumpControlPath.isEmpty,
               !masters.contains(where: { $0.socketPath == identity.jumpControlPath }) {
                let label = identity.jumpHostname.split(separator: ".").first.map(String.init) ?? ""
                let usable = SessionSharing.isLiteralAlias(label) && !masters.contains { $0.name == label }
                masters.append(SharedMaster(
                    name: usable ? label : "jump",
                    displayName: label.isEmpty ? identity.jumpHostname : label,
                    hostname: identity.jumpHostname,
                    username: identity.username,
                    socketPath: identity.jumpControlPath
                ))
            }
        }
        return masters
    }

    private func startSessionContinuity() {
        var sharingTriggers: [AnyPublisher<Void, Never>] = [
            $shareSessions.map { _ in () }.eraseToAnyPublisher(),
            $connectionRoute.map { _ in () }.eraseToAnyPublisher()
        ]
        for session in sessions {
            sharingTriggers.append(session.$isLoggedIn.map { _ in () }.eraseToAnyPublisher())
            sharingTriggers.append(session.$activeConnection.map { _ in () }.eraseToAnyPublisher())
            sharingTriggers.append(session.$hasCompletedFirstProbe.map { _ in () }.eraseToAnyPublisher())
            sharingTriggers.append(session.$isEnabled.map { _ in () }.eraseToAnyPublisher())
            session.$droppedAt
                .dropFirst()
                .compactMap { $0 }
                .removeDuplicates()
                .sink { [weak self, weak session] date in
                    MainActor.assumeIsolated {
                        guard let self, let session else {
                            return
                        }
                        self.sessionDropped(session, at: date)
                    }
                }
                .store(in: &cancellables)
            // A live session is one the user wants (the relaunch rule).
            session.$isLoggedIn
                .removeDuplicates()
                .filter { $0 }
                .sink { [weak self, weak session] _ in
                    MainActor.assumeIsolated {
                        guard let self, let session else {
                            return
                        }
                        // @Published emits from willSet: read the session on
                        // the next turn, once it holds the new state.
                        Task { @MainActor in
                            self.sessionWentLive(session)
                        }
                    }
                }
                .store(in: &cancellables)
            session.$isEnabled
                .dropFirst()
                .removeDuplicates()
                .filter { !$0 }
                .sink { [weak self, weak session] _ in
                    MainActor.assumeIsolated {
                        guard let self, let session else {
                            return
                        }
                        // Switched off: nothing to come back to.
                        self.endIntent(for: session.id)
                        self.autoReconnect.forget(session.id)
                        self.lastDrops[session.id] = nil
                        self.considerAutomaticSignIn()
                    }
                }
                .store(in: &cancellables)
            session.$hasCompletedFirstProbe
                .filter { $0 }
                .first()
                .sink { [weak self, weak session] _ in
                    MainActor.assumeIsolated {
                        guard let self, let session else {
                            return
                        }
                        Task { @MainActor in
                            self.considerRelaunchDrop(session)
                        }
                    }
                }
                .store(in: &cancellables)
        }
        Publishers.MergeMany(sharingTriggers)
            .debounce(for: .milliseconds(400), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.scheduleSharingPass()
                }
            }
            .store(in: &cancellables)

        // Sharing passes pick up aliases freed by masters that ended on
        // their own (the user's own `ssh aire-rash`, say) and the timers in
        // the session bar; the policy checks whether a dropped cluster
        // may be signed in again now that the user is back at the Mac.
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scheduleSharingPass()
                self?.considerPendingRelaunchDrops()
                self?.considerAutomaticSignIn()
            }
        }
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        continuityTimer = timer

        let monitor = ConnectivityMonitor { [weak self] change in
            self?.connectivityChanged(change)
        }
        monitor.start()
        connectivity = monitor

        // Quiet hours are wall-clock times: a new time zone or a clock change
        // moves the moment they end. Foundation may post these on any
        // thread, so they are moved to the main queue first.
        for name in [Notification.Name.NSSystemTimeZoneDidChange, .NSSystemClockDidChange] {
            NotificationCenter.default.publisher(for: name)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.considerAutomaticSignIn()
                    }
                }
                .store(in: &cancellables)
        }
        // Sleep, and only the full wake: a dark wake (Power Nap) posts no
        // didWake, so nothing automatic starts in one.
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.systemWillSleep()
                }
            }
            .store(in: &cancellables)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.systemDidWake()
                }
            }
            .store(in: &cancellables)
        considerAutomaticSignIn()
    }

    /// Runs a sharing pass soon; passes requested while one runs coalesce
    /// into one more.
    func scheduleSharingPass() {
        guard let sharingService, hasStarted else {
            return
        }
        sharingPassRequested = true
        guard sharingTask == nil else {
            return
        }
        sharingTask = Task { [weak self] in
            while let self, self.sharingPassRequested {
                self.sharingPassRequested = false
                // Until every cluster's startup probe has answered, "not
                // live" may only mean "not checked yet": a pass now would
                // remove links to masters that are fine.
                guard self.enabledSessions.allSatisfy(\.hasCompletedFirstProbe) else {
                    break
                }
                let report = await sharingService.reconcile(masters: self.sharedMasters, share: self.shareSessions, now: self.clock())
                self.applySharingReport(report)
            }
            self?.sharingTask = nil
        }
    }

    private func applySharingReport(_ report: SessionSharingReport) {
        for status in report.sessions {
            lastKnownSessionStart[status.name] = status.since
        }
        set(\.sharingReport, report)
    }

    private func sessionDropped(_ session: ClusterSession, at date: Date) {
        let lasted = lastKnownSessionStart[session.id.rawValue].map { date.timeIntervalSince($0) }
        lastDrops[session.id] = SessionDrop(at: date, lasted: lasted)
        if var intent = intents[session.id.rawValue], intent.droppedAt == nil {
            intent.droppedAt = date
            intents[session.id.rawValue] = intent
        }
        // The identity that dropped: the only one an automatic sign-in or
        // `hpc-session reconnect` may sign in again.
        dropIdentities[session.id] = session.droppedIdentity?.controlPath
        // A paused cluster is not signed in again behind the user's back
        // (a sign-in would resume it).
        if reconnectAutomatically, !session.isPaused {
            autoReconnect.sessionDropped(session.id, at: date)
            if keychainDenied {
                autoReconnect.holdForDeniedKeychain(session.id)
            }
        }
        // Decide first, so the notification states the real next step.
        considerAutomaticSignIn()
        notifyDropOnceDecided(session, lasted: lasted, whileAppClosed: false)
        scheduleSharingPass()
    }

    /// Posts the drop notification once the next step is known: after the
    /// check for the old master that an automatic sign-in starts with, so
    /// it never asks for a push that the check then holds back.
    private func notifyDropOnceDecided(_ session: ClusterSession, lasted: TimeInterval?, whileAppClosed: Bool) {
        let post = { [weak self] in
            guard let self else {
                return
            }
            let next = self.reconnectNext(for: session.id)
            Log.sharing.notice(
                "\(session.id.rawValue, privacy: .public): dropped\(whileAppClosed ? " while the app was not running" : "", privacy: .public) after \(lasted.map { SessionAge.text($0) } ?? "an unknown time", privacy: .public); next: \(next.text(now: self.clock()), privacy: .public)"
            )
            self.notificationService.notifySessionDropped(
                cluster: session.profile,
                lasted: lasted,
                next: next,
                whileAppClosed: whileAppClosed,
                offerSignIn: self.savedPasswordWillBeUsed
            )
        }
        if let check = automaticStartTask {
            Task { @MainActor in
                await check.value
                post()
            }
        } else {
            post()
        }
    }

    /// The relaunch rule (while signing in away): a cluster the user left
    /// signed in last time — under this route, account and control socket,
    /// not disconnected or switched off since — whose probe finds its
    /// master gone counts as a drop (a reboot, a crash, the VPN ending while
    /// the app was closed). Anything less certain (no record, another
    /// identity, a probe that could not tell) does not; such a probe is
    /// looked at again after the next one.
    private func considerRelaunchDrop(_ session: ClusterSession) {
        guard !relaunchChecked.contains(session.id) else {
            return
        }
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isAwayModeOn,
              session.isEnabled, !session.isPaused, !session.isLoggedIn,
              lastDrops[session.id] == nil, autoReconnect.plan(of: session.id) == nil,
              let intent = intents[session.id.rawValue],
              intent.route == connectionRoute, intent.username == user,
              let controlPath = intent.controlPath, controlPath == session.settings.controlPath else {
            relaunchChecked.insert(session.id)
            return
        }
        // Not decided yet: signing in, or the probe failed in a way that
        // says nothing about the master (a timeout, a configuration error).
        guard !session.isLoggingIn, !session.isLoginQueued,
              session.hasCompletedFirstProbe, session.lastFailureWasMissingMaster else {
            return
        }
        relaunchChecked.insert(session.id)
        let seenWhileRunning = intent.droppedAt != nil
        let at = intent.droppedAt ?? clock()
        if !seenWhileRunning {
            // From now on the drop has a date: the day-long limit counts
            // from it, not from each launch.
            intents[session.id.rawValue]?.droppedAt = at
            persistAutoConnectState()
        }
        lastDrops[session.id] = SessionDrop(at: at, lasted: nil, whileAppClosed: !seenWhileRunning)
        dropIdentities[session.id] = controlPath
        autoReconnect.sessionDropped(session.id, at: at)
        if keychainDenied {
            autoReconnect.holdForDeniedKeychain(session.id)
        }
        considerAutomaticSignIn()
        Log.sharing.notice("\(session.id.rawValue, privacy: .public): signed in when the app last ran, no session now: a drop")
        // A drop the last run saw was announced then.
        if !seenWhileRunning {
            notifyDropOnceDecided(session, lasted: nil, whileAppClosed: true)
        }
    }

    /// The relaunch rule's clusters whose first probe could not tell.
    private func considerPendingRelaunchDrops() {
        for session in sessions where !relaunchChecked.contains(session.id) && session.hasCompletedFirstProbe {
            considerRelaunchDrop(session)
        }
    }

    /// A session went live (a sign-in, or a master found at launch): the
    /// user wants it, so a drop later is worth coming back from.
    private func sessionWentLive(_ session: ClusterSession) {
        guard session.isLoggedIn, let live = session.activeConnection else {
            return
        }
        relaunchChecked.insert(session.id)
        lastDrops[session.id] = nil
        if let charged = chargedAutomaticAttempts.removeValue(forKey: session.id),
           clock().timeIntervalSince(charged.at) <= AutoReconnectPolicy.lostAttemptAfter,
           !session.isLoggingIn {
            if autoReconnect.lateSuccess(session.id, of: charged, identity: live.controlPath, at: clock()) {
                Log.sharing.notice("\(session.id.rawValue, privacy: .public): live soon after an automatic attempt counted as unanswered: its push was approved after all, and its strike is taken back")
            } else {
                Log.sharing.notice("\(session.id.rawValue, privacy: .public): live soon after an automatic attempt counted as unanswered, but another identity or something since: nothing taken back")
            }
        }
        autoReconnect.forget(session.id)
        intents[session.id.rawValue] = AutoConnectState.Intent(
            route: live.useJumpHost ? .rashJump : .directVPN,
            username: live.username,
            signedInAt: clock(),
            droppedAt: nil,
            controlPath: live.controlPath
        )
        persistAutoConnectState()
        considerAutomaticSignIn()
    }

    /// The user ended `id`'s session (or switched it off): written at once
    /// (for a Disconnect, before anything closes).
    private func endIntent(for id: ClusterID) {
        guard intents.removeValue(forKey: id.rawValue) != nil else {
            return
        }
        persistAutoConnectState()
    }

    /// Writes the push budget and the intents when they changed (once
    /// started: a preview or a model under construction writes nothing).
    /// Returns whether the file now holds them. A failed save is not only
    /// logged: it holds automatic sign-in (`isAutoConnectStateUnsaved`)
    /// until a later save works.
    @discardableResult
    private func persistAutoConnectState() -> Bool {
        guard hasStarted else {
            return true
        }
        var state = AutoConnectState()
        state.budget = autoReconnect.budget
        state.intents = intents
        state.automaticSignInSince = automaticSignInSince
        state.keychainDenied = keychainDenied
        state.lastRunAt = lastRunAt
        state.requestedSignInSince = requestedSignInSince
        state.lastRequestAcceptedAt = autoReconnect.lastRequestAcceptedAt
        state.provisionalSuccesses = Dictionary(uniqueKeysWithValues: autoReconnect.provisionalSuccesses.map { ($0.key.rawValue, $0.value) })
        // Unchanged since the last save that worked: nothing to write,
        // unless a later save failed (then write, so a disk that works again
        // clears the flag even if the state went back to what is on disk).
        guard state != lastSavedAutoConnectState || isAutoConnectStateUnsaved else {
            return true
        }
        let root = appliedProjectRoot
        guard !root.isEmpty else {
            return true
        }
        do {
            try AutoConnectStore(projectRoot: root).save(state)
            if let userStateDirectory {
                var user = state
                user.intents = [:]
                try AutoConnectStore(userDirectory: userStateDirectory).save(user)
            }
            lastSavedAutoConnectState = state
            if isAutoConnectStateUnsaved {
                isAutoConnectStateUnsaved = false
                Log.cache.info("The automatic sign-in state could be saved again")
            }
            return true
        } catch {
            Log.cache.error("Could not save the automatic sign-in state: \(String(describing: error), privacy: .public)")
            isAutoConnectStateUnsaved = true
            return false
        }
    }

    #if DEBUG
    /// Preview/test hook: shows these sessions, drops and automatic sign-in
    /// states without touching ~/.ssh.
    func installPreviewSharing(
        _ report: SessionSharingReport,
        drops: [ClusterID: SessionDrop] = [:],
        dropped: [ClusterID] = [],
        hasSavedPassword: Bool = false
    ) {
        sharingReport = report
        self.hasSavedPassword = hasSavedPassword
        lastDrops = drops
        for id in dropped {
            dropIdentities[id] = session(for: id)?.configuredSettings.controlPath
            autoReconnect.sessionDropped(id, at: drops[id]?.at ?? clock())
        }
    }

    /// Test hook: what the policy holds, and a way to set it.
    func installAutoReconnectPolicy(_ policy: AutoReconnectPolicy) {
        autoReconnect = policy
    }

    /// Preview/test hook: the saved password needs the user's permission,
    /// as the launch checks would find it (the silent read asked for them).
    func installPreviewKeychainNeedsUser(_ needsUser: Bool) {
        keychainNeedsUser = needsUser
        savedPasswordChecked = true
        keychainProbe = needsUser ? .needsUser : .readable
    }

    /// Test hook: whether App Nap is held off for a waiting drop.
    var isHoldingReconnectActivity: Bool {
        reconnectActivity != nil
    }

    /// Test hook: when the reconnect timer fires next.
    var reconnectTimerFireDate: Date? {
        reconnectTimer?.isValid == true ? reconnectTimer?.fireDate : nil
    }
    #endif

    // MARK: Automatic sign-in

    /// The coordinator's clock and calendar (injected in tests), for wording
    /// that must agree with its decisions.
    var currentTime: Date { clock() }
    var wallCalendar: Calendar { calendar() }

    /// Also while away, with "Sign in again after a drop" on.
    var isAwayModeOn: Bool {
        reconnectAutomatically && reconnectWhileAway
    }

    var reconnectMode: AutoReconnectPolicy.Mode {
        isAwayModeOn ? .alsoWhileAway : .whilePresent
    }

    private func automaticSignInSettingsChanged() {
        if isAwayModeOn, !shareSessions {
            // The mode exists for Terminal and Claude sessions.
            shareSessions = true
        }
        if isAwayModeOn {
            probeKeychainSilently()
        }
        considerAutomaticSignIn()
    }

    /// Everything the gate needs to know, now.
    func reconnectContext(now: Date) -> AutoReconnectPolicy.Context {
        AutoReconnectPolicy.Context(
            now: now,
            mode: reconnectMode,
            quietHours: quietHours,
            calendar: calendar(),
            isUserPresent: isUserPresent(),
            isNetworkAvailable: connectivity?.isNetworkAvailable ?? true,
            savedPassword: savedPasswordState,
            keychainNeedsUser: keychainNeedsUser,
            isKeychainReadInFlight: keychainReadInFlight,
            isKeychainSilentlyReadable: keychainProbe == .readable,
            isAnyLoginActive: isAnyLoginActive || automaticStartTask != nil,
            isStateUnsaved: isAutoConnectStateUnsaved,
            retryWait: TimeInterval(retryWaitMinutes * 60),
            isSystemAwake: isSystemAwake
        )
    }

    /// The saved password as the gate sees it.
    var savedPasswordState: AutoReconnectPolicy.Context.SavedPassword {
        if !rememberPassword || !hasSavedPassword {
            return .missing
        }
        return savedPasswordRejected ? .rejected : .usable
    }

    /// What happens next for a dropped `id`, for the session bar, the menu and the
    /// notification.
    func reconnectNext(for id: ClusterID, now: Date? = nil) -> ReconnectNext {
        let session = session(for: id)
        return autoReconnect.nextStep(
            for: id,
            in: reconnectContext(now: now ?? clock()),
            isSigningIn: session.map { $0.isLoggingIn || $0.isLoginQueued } ?? false
        )
    }

    /// Signs dropped clusters in again when the policy's gate allows it
    /// (`AutoReconnectPolicy.mayStartAutomaticPush`), and arms the one timer
    /// for the next moment that may change. A plain sign-in: a master that
    /// survived is reused without a push, and one that still answers is
    /// never touched.
    func considerAutomaticSignIn(now: Date? = nil) {
        let now = now ?? clock()
        let mode = reconnectMode
        if let late = latePassword, now.timeIntervalSince(late.at) > Self.latePasswordLifetime {
            latePassword = nil
        }
        defer {
            announcePauseIfNeeded()
            announceReadinessIfNeeded()
            publishAutoConnectStatus()
        }
        guard reconnectAutomatically else {
            updateReconnectSchedule(nil)
            persistAutoConnectState()
            return
        }
        noteHardwareInput(now: now)
        // On a copy: published (and redrawn) only when something changed.
        var policy = autoReconnect
        // Back on its own (a probe found the master answering again),
        // switched off, or paused.
        for id in policy.plans.keys where session(for: id).map({ $0.isLoggedIn || !$0.isEnabled || $0.isPaused }) ?? true {
            policy.forget(id)
        }
        let running = Set(sessions.filter { $0.isLoggingIn || $0.isLoginQueued }.map(\.id)).union(automaticStartIDs)
        policy.confirmSuccesses(at: now)
        policy.sweepLostAttempts(at: now, uptime: uptime(), mode: mode, stillRunning: running)
        policy.expire(at: now, mode: mode)
        if policy != autoReconnect {
            autoReconnect = policy
        }
        // Saved before deciding: no automatic push may start while a push
        // could not be counted (a failed save holds them, and every look
        // tries the save again).
        persistAutoConnectState()
        let decision = autoReconnect.decide(reconnectContext(now: now))
        updateReconnectSchedule(decision)
        // Only a started app signs in: previews and a model under
        // construction never run a helper.
        guard hasStarted, !decision.start.isEmpty else {
            return
        }
        startAutomaticSignIn(decision.start, at: now, mode: mode)
    }

    /// Whether `settings` (what a sign-in of `id` would use) is the identity
    /// `id` dropped under. Unknown counts as not.
    private func isDroppedIdentity(_ id: ClusterID, _ settings: ConnectionSettings) -> Bool {
        guard let dropped = dropIdentities[id] else {
            return false
        }
        return dropped == settings.controlPath
    }

    /// Starts the automatic sign-in of `ids`, after making sure each old
    /// master is proven gone (`MasterState`): one that still answers on its
    /// socket (a dead link it has not noticed yet, or a session someone
    /// else uses), or that cannot be told gone (its check failed for
    /// another reason), is left alone and looked at again shortly, before
    /// the saved password is read.
    private func startAutomaticSignIn(_ ids: [ClusterID], at now: Date, mode: AutoReconnectPolicy.Mode) {
        for id in ids {
            autoReconnect.attemptStarted(id, at: now)
        }
        Log.sharing.info("Signing in again automatically: \(ids.map(\.rawValue).joined(separator: ", "), privacy: .public)")
        automaticStartIDs = Set(ids)
        automaticStartTask = Task { [weak self] in
            guard let self else {
                return
            }
            var ready: [ClusterSession] = []
            for id in ids {
                guard let session = self.session(for: id), session.isEnabled, !session.isLoggedIn, !session.isPaused else {
                    self.autoReconnect.forget(id)
                    continue
                }
                if session.isLoggingIn || session.isLoginQueued {
                    // The user's own sign-in got there first.
                    self.autoReconnect.superseded(id, at: self.clock())
                    continue
                }
                // Only the identity it dropped under: after an account,
                // host or route edit (before or after the drop), it waits
                // for the user to sign in.
                guard self.isDroppedIdentity(id, session.configuredSettings) else {
                    Log.sharing.info("\(id.rawValue, privacy: .public): the account, host or route changed since the drop; not signing in automatically")
                    self.autoReconnect.forget(id)
                    continue
                }
                // The identity that dropped as well as the configured one:
                // only a master proven gone is signed in over.
                switch await session.ownMasterState() {
                case .gone:
                    ready.append(session)
                case .answers:
                    Log.sharing.info("\(id.rawValue, privacy: .public): the old session still answers; not signing in over it")
                    self.autoReconnect.oldSessionStillOpen(id, at: self.clock())
                case .unknown(let reason):
                    Log.sharing.info("\(id.rawValue, privacy: .public): the old session could not be checked (\(reason, privacy: .private)); not signing in over it")
                    self.autoReconnect.oldSessionUnchecked(id, at: self.clock())
                }
            }
            self.automaticStartTask = nil
            self.automaticStartIDs = []
            var queued: [ClusterID] = []
            if self.reconnectAutomatically, self.reconnectMode == mode, !ready.isEmpty {
                queued = self.enqueueLogins(for: ready, forceReplace: false, origin: .automatic)
            }
            let now = self.clock()
            for session in ready where !queued.contains(session.id) {
                if session.isLoginQueued || session.isLoggingIn {
                    // Queued meanwhile by the user's own sign-in.
                    self.autoReconnect.superseded(session.id, at: now)
                } else {
                    // Not queued after all (the setting changed meanwhile, or
                    // a setting the sign-in needs is missing): not at once
                    // again.
                    self.autoReconnect.couldNotStart(session.id, at: now)
                }
            }
            self.considerAutomaticSignIn()
        }
    }

    /// How near an automatic attempt must be for App Nap to be held off.
    static let activityLeadTime: TimeInterval = 120

    /// The one timer for the next moment anything can change by itself,
    /// and — while away and an automatic sign-in is under way, due, or due
    /// within `activityLeadTime` — an activity that keeps App Nap from
    /// holding it back. Never one that keeps the Mac awake. A long wait
    /// (quiet hours, a backoff, the old session's 30 s looks, a record that
    /// cannot be saved) holds nothing: it un-napped the whole app, so a
    /// still-live cluster's refreshes ran at full speed in the background
    /// all night. For such a wait the timer fires `activityLeadTime` before
    /// the attempt instead, which takes the activity then; App Nap may make
    /// that a little late, which is fine.
    private func updateReconnectSchedule(_ decision: AutoReconnectPolicy.Decision?) {
        guard hasStarted else {
            return
        }
        let now = clock()
        var fireAt = decision?.nextCheck
        if let attempt = decision?.nextAttempt, attempt.timeIntervalSince(now) > Self.activityLeadTime {
            let early = attempt.addingTimeInterval(-Self.activityLeadTime)
            fireAt = min(fireAt ?? early, early)
        }
        if let timer = reconnectTimer, timer.isValid, timer.fireDate == fireAt {
            // Already set for that moment.
        } else {
            reconnectTimer?.invalidate()
            reconnectTimer = nil
        }
        if let fireAt, reconnectTimer == nil {
            let timer = Timer(fire: fireAt, interval: 0, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.considerAutomaticSignIn()
                }
            }
            timer.tolerance = 1
            RunLoop.main.add(timer, forMode: .common)
            reconnectTimer = timer
        }
        let underWay = automaticStartTask != nil || automaticSignInSince != nil || autoReconnect.plans.values.contains {
            if case .attempting = $0.stage {
                return true
            }
            return false
        }
        let due = decision.map { !$0.start.isEmpty } ?? false
        let soon = decision?.nextAttempt.map { $0.timeIntervalSince(now) <= Self.activityLeadTime } ?? false
        let waiting = isAwayModeOn && decision != nil && (underWay || due || soon)
        if waiting, reconnectActivity == nil {
            reconnectActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep],
                reason: "Signing a dropped SSH session in again"
            )
        } else if !waiting, let activity = reconnectActivity {
            ProcessInfo.processInfo.endActivity(activity)
            reconnectActivity = nil
        }
    }

    /// The Mac is about to sleep: nothing automatic starts until it is
    /// fully awake again, and a running automatic attempt that has not
    /// reached Duo by then counts as interrupted.
    func systemWillSleep() {
        isSystemAwake = false
        // Trend points waiting in memory reach the disk before the Mac
        // sleeps (it may not wake).
        for session in sessions {
            session.flushHistory()
        }
        if automaticSignInSince != nil {
            sleptDuringAutomaticAttempt = true
        }
        considerAutomaticSignIn()
    }

    /// The Mac is fully awake (a dark wake posts no such notification).
    func systemDidWake() {
        isSystemAwake = true
        considerAutomaticSignIn()
    }

    /// A probe after one that could not tell may decide the relaunch rule.
    func sessionCompletedRefresh(_ session: ClusterSession) {
        guard hasStarted, !relaunchChecked.contains(session.id) else {
            return
        }
        considerRelaunchDrop(session)
    }

    /// The user cancelled a queued sign-in by itself (the menu bar, the
    /// banner): like any cancel, a "stop" for automatic sign-in until they
    /// sign in, not a skipped turn. (Quitting un-queues everything too; that
    /// is not the user's cancel.)
    func sessionCancelledQueuedSignIn(_ session: ClusterSession) {
        guard !isTerminating else {
            return
        }
        let automatic: Bool
        if case .attempting? = autoReconnect.plan(of: session.id)?.stage {
            automatic = true
        } else {
            automatic = false
        }
        autoReconnect.record(.cancelled, for: session.id, automatic: automatic, at: clock(), duo: DuoPush.none, mode: reconnectMode)
        persistAutoConnectState()
        considerAutomaticSignIn()
    }

    /// Wake or a new network: look at every session now rather than at the
    /// next (possibly backed-off) refresh, once the network had a moment.
    private func connectivityChanged(_ change: ConnectivityMonitor.Change) {
        Log.sharing.notice("Connectivity changed (\(change.rawValue, privacy: .public)); checking every session")
        connectivityTask?.cancel()
        connectivityTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(change == .wake ? 5 : 3))
            guard let self, !Task.isCancelled else {
                return
            }
            self.refreshAllQuietly()
            if change == .wake {
                self.probeKeychainSilently()
            }
            await self.sharingService?.invalidateAliases()
            self.scheduleSharingPass()
            self.autoReconnect.connectivityChanged(at: self.clock(), mode: self.reconnectMode)
            self.considerAutomaticSignIn()
        }
    }

    // MARK: Away: back at the Mac, armed, Sign In Now, hpc-session

    /// The user's return (hardware input after `returnAfterAbsence` without
    /// any) lets a push waiting out the retry wait go now, once.
    private func noteHardwareInput(now: Date) {
        let idle = hardwareIdleSeconds()
        if idle >= AutoReconnectPolicy.returnAfterAbsence {
            awayLongEnoughForReturn = true
            return
        }
        guard awayLongEnoughForReturn else {
            return
        }
        awayLongEnoughForReturn = false
        var policy = autoReconnect
        if policy.userReturned(in: reconnectContext(now: now)) {
            Log.sharing.notice("Back at the Mac during a retry wait: the next try is due now")
            autoReconnect = policy
        }
    }

    /// Whether automatic sign-in while away is armed, and what is missing.
    var autoConnectReadiness: AutoConnectReadiness {
        // Until both checks answered, it is still being checked.
        AutoConnectReadiness.make(
            awayModeOn: isAwayModeOn,
            savedPassword: savedPasswordChecked ? savedPasswordState : .usable,
            keychain: savedPasswordChecked ? keychainProbe : nil,
            keychainNeedsUser: keychainNeedsUser,
            sharing: shareSessions
        )
    }

    /// Checks, with no prompt possible, whether the saved password can be
    /// read with nobody at the Mac (`KeychainPasswordStore.probe`). The value
    /// read is dropped at once. Run at launch, when the mode goes on, after
    /// a password is saved, after "Allow now" or any read that found it,
    /// and on wake.
    func probeKeychainSilently() {
        guard hasStarted else {
            return
        }
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard rememberPassword, !user.isEmpty else {
            keychainProbe = .notFound
            return
        }
        let accounts = [keychainAccount(for: user)] + legacyKeychainAccounts(for: user)
        let credentials = self.credentials
        keychainProbeTask?.cancel()
        keychainProbeTask = Task { [weak self] in
            let result = await Self.onKeychainQueue {
                Self.silentRead(accounts: accounts, in: credentials)
            }
            guard let self, !Task.isCancelled else {
                return
            }
            self.applyKeychainProbe(result)
        }
    }

    private func applyKeychainProbe(_ result: KeychainSilentRead) {
        keychainProbe = result
        Log.keychain.notice("Silent Keychain check: \(String(describing: result), privacy: .public)")
        switch result {
        case .readable:
            keychainAllowHint = nil
            keychainFound(probing: false)
        case .needsUser:
            // Nothing can be read with nobody there until the user allows
            // it: no attempt goes ahead without them.
            keychainNeedsUser = true
        case .notFound, .failed:
            break
        }
        considerAutomaticSignIn()
    }

    nonisolated private static func silentRead(accounts: [String], in credentials: CredentialStore) -> KeychainSilentRead {
        var needsUser = false
        var failure: String?
        for account in accounts {
            switch credentials.silentRead(for: account) {
            case .readable:
                return .readable
            case .needsUser:
                needsUser = true
            case .notFound:
                continue
            case .failed(let reason):
                failure = failure ?? reason
            }
        }
        if needsUser {
            return .needsUser
        }
        return failure.map { .failed($0) } ?? .notFound
    }

    /// "Allow now" (the session bar, Settings > Sessions, the menu, the not-ready notification):
    /// reads the saved password with the access prompt allowed (the user is
    /// here to answer it), then checks silently again. "Always Allow" arms
    /// signing in while away; "Allow" lets that one read through only, which
    /// the hint says.
    func allowKeychainAccessNow() {
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hasStarted, !keychainAllowInFlight, rememberPassword, !user.isEmpty else {
            return
        }
        let accounts = [keychainAccount(for: user)] + legacyKeychainAccounts(for: user)
        let credentials = self.credentials
        keychainAllowInFlight = true
        keychainAllowHint = nil
        Task { [weak self] in
            let lookup = await Self.onKeychainQueue {
                Self.lookUpSavedPassword(accounts: accounts, in: credentials, allowingUI: true)
            }
            let silent = await Self.onKeychainQueue {
                Self.silentRead(accounts: accounts, in: credentials)
            }
            guard let self else {
                return
            }
            self.keychainAllowInFlight = false
            switch lookup {
            case .found:
                if silent != .readable {
                    self.keychainAllowHint = "Read once. To sign in while you're away, choose Always Allow when macOS asks (Allow now again)."
                }
            case .notFound:
                self.refreshSavedPasswordStatus()
            case .denied:
                self.keychainAllowHint = "Keychain access was denied. Choose Allow now again and click Always Allow."
            case .needsUser, .timedOut, .failed:
                self.keychainAllowHint = "The saved password could not be read (\(String(describing: lookup)))."
            }
            self.applyKeychainProbe(silent)
        }
    }

    /// Dropped clusters that are not live or signing in: what "Sign In Now"
    /// signs in.
    var clustersToSignInNow: [ClusterSession] {
        sessions.filter {
            $0.isEnabled && !$0.isLoggedIn && !$0.isLoggingIn && !$0.isLoginQueued
                && (lastDrops[$0.id] != nil || autoReconnect.plan(of: $0.id) != nil)
        }
    }

    /// "Sign In Now" (the drop and paused notifications, the menu): every
    /// dropped cluster, with the saved password only, as the user's own
    /// sign-in (so it is allowed whatever automatic sign-in waits for, and
    /// starts it over when it works).
    func signInNow() {
        enqueueLogins(for: clustersToSignInNow, forceReplace: false, origin: .savedPasswordOnly)
    }

    private func handleNotificationAction(_ action: String) {
        switch action {
        case JobNotificationService.signInNowAction:
            signInNow()
        case JobNotificationService.allowKeychainAction:
            allowKeychainAccessNow()
        default:
            break
        }
    }

    /// "Automatic sign-in paused", once per stop, while a dropped cluster
    /// waits on it. Not for a cancel: the user just did that.
    private func announcePauseIfNeeded() {
        let stop = autoReconnect.budget.stop
        defer {
            announcedStop = stop
        }
        guard hasStarted, let stop, announcedStop == nil, stop != .cancelled else {
            return
        }
        let waiting = sessions.filter { autoReconnect.plan(of: $0.id) != nil }.map(\.displayName)
        guard !waiting.isEmpty else {
            return
        }
        notificationService.notifyAutomaticSignInPaused(
            why: AutoReconnectPolicy.reason(for: stop, budget: autoReconnect.budget).phrase,
            waiting: waiting,
            offerSignIn: savedPasswordWillBeUsed
        )
    }

    /// Once per launch for each set of missing pieces: what signing in
    /// while away waits for.
    private func announceReadinessIfNeeded() {
        guard hasStarted, case .notReady(let missing) = autoConnectReadiness,
              !missing.contains(.checkingKeychain),
              announcedReadiness.insert(missing).inserted else {
            return
        }
        notificationService.notifyAutoConnectNotReady(missing: missing)
    }

    // MARK: hpc-session

    private func startAppStateChannel() {
        guard let appStateChannel else {
            return
        }
        appStateChannel.onRequest = { [weak self] request in
            guard let self else {
                return AppStateChannel.Response(id: request.id, result: .refused, message: "Leeds HPC Monitor is quitting.")
            }
            return await self.answer(request)
        }
        appStateChannel.start()
    }

    /// Rewrites `hpc-session`'s status file when it changed (and once a
    /// minute, so its time proves the app runs).
    func publishAutoConnectStatus() {
        guard hasStarted, !isTerminating else {
            return
        }
        noteReadinessChange()
        guard let appStateChannel else {
            return
        }
        appStateChannel.publish(autoConnectStatus())
    }

    /// Logs each change of whether signing in while away is armed (and
    /// what it waits for). Checked with every status publish: whenever the
    /// policy is asked, and at least every 30 s.
    private func noteReadinessChange() {
        let readiness = autoConnectReadiness
        guard readiness != loggedReadiness else {
            return
        }
        let before = loggedReadiness?.text ?? "not known yet"
        loggedReadiness = readiness
        Log.keychain.notice("Signing in while away: \(readiness.text, privacy: .public) (was \(before, privacy: .public))")
    }

    // MARK: Settings log

    /// Where a change of the automatic sign-in settings comes from, for the
    /// log: Settings > Sessions, unless `answerSettings` is
    /// applying a request.
    enum SettingsSource: String {
        case settings = "Settings > Sessions"
        case hpcSession = "hpc-session auto-connect"
    }

    private var settingsSource = SettingsSource.settings

    private func logSettingChange(_ name: String, from old: String, to new: String) {
        Log.sharing.notice("Setting \"\(name, privacy: .public)\": \(old, privacy: .public) -> \(new, privacy: .public), from \(self.settingsSource.rawValue, privacy: .public)")
    }

    static func onOff(_ value: Bool) -> String {
        value ? "on" : "off"
    }

    /// "00:00-08:00", or "off (00:00-08:00)" with the window kept.
    static func describe(_ quiet: QuietHours) -> String {
        func clock(_ minute: Int) -> String {
            String(format: "%02d:%02d", minute / 60, minute % 60)
        }
        let window = "\(clock(quiet.start))-\(clock(quiet.end))"
        return quiet.isEnabled ? window : "off (\(window))"
    }

    /// Every automatic sign-in setting in one line, for the start of the log.
    var autoConnectSettingsLine: String {
        "Sign in again after a drop \(Self.onOff(reconnectAutomatically)), Also while I'm away \(Self.onOff(reconnectWhileAway)), "
            + "quiet hours \(Self.describe(quietHours)), try again after \(retryWaitMinutes) min, sharing \(Self.onOff(shareSessions))"
    }

    var autoConnectSettings: AppStateChannel.Settings {
        AppStateChannel.Settings(
            reconnectAutomatically: reconnectAutomatically,
            reconnectWhileAway: reconnectWhileAway,
            quietHours: quietHours,
            retryWaitMinutes: retryWaitMinutes,
            shareSessions: shareSessions
        )
    }

    /// What `hpc-session` may know: the settings, whether automatic sign-in
    /// is armed, and each cluster's next step in the session bar's words.
    /// No username, host, path or socket.
    func autoConnectStatus() -> AppStateChannel.Status {
        let now = clock()
        let readiness = autoConnectReadiness
        var clusters: [String: AppStateChannel.Status.Cluster] = [:]
        let howToSignIn = requestHint(now: now)
        for session in sessions {
            clusters[session.id.rawValue] = clusterStatus(session, now: now, howToSignIn: howToSignIn)
        }
        let line: String
        if let away = MenuBarAwaySignIn(model: self) {
            line = away.text
        } else {
            line = reconnectAutomatically
                ? "signing in again after a drop while you're at the Mac only"
                : "off: a dropped session waits for Connect"
        }
        return AppStateChannel.Status(
            pid: ProcessInfo.processInfo.processIdentifier,
            updatedEpoch: now.timeIntervalSince1970,
            settings: autoConnectSettings,
            armed: readiness.isArmed,
            readiness: readiness.text,
            line: line,
            clusters: clusters,
            request: requestReport
        )
    }

    /// What `hpc-session status` tells a dropped cluster's reader to do:
    /// run `hpc-session reconnect` only when the app would accept it now
    /// (or once the 2 minutes or the running sign-in are over), otherwise
    /// what only the user can do in the app.
    func requestHint(now: Date) -> String {
        switch autoReconnect.mayAcceptRequest(in: reconnectContext(now: now)) {
        case nil:
            return "run hpc-session reconnect"
        case .tooSoon(let until):
            return "run hpc-session reconnect after \(ReconnectNext.clock(until, now: now, calendar: calendar()))"
        case .quietHours(let until):
            return "run hpc-session reconnect after \(until.map { ReconnectNext.clock($0, now: now, calendar: calendar()) } ?? "quiet hours") (quiet hours)"
        case .signingIn:
            return "run hpc-session reconnect once the sign-in running now ends"
        case .keychain:
            return "allow Keychain access in Leeds HPC Monitor"
        case .noSavedPassword, .passwordRejected, .blocked, .stateUnsaved, .stopped:
            return "sign in at the Mac"
        }
    }

    private func clusterStatus(_ session: ClusterSession, now: Date, howToSignIn: String) -> AppStateChannel.Status.Cluster {
        if !session.isEnabled {
            return .init(live: false, next: nil, cli: "off")
        }
        if session.isLoggedIn {
            return .init(live: true, next: nil, cli: "signed in")
        }
        if session.isLoggingIn || session.isLoginQueued {
            return .init(live: false, next: "signing in…", cli: "signing in…")
        }
        guard lastDrops[session.id] != nil || autoReconnect.plan(of: session.id) != nil else {
            return .init(live: false, next: nil, cli: "not signed in")
        }
        let next = reconnectNext(for: session.id, now: now)
        let text = next.text(now: now, calendar: calendar())
        let cli: String
        switch next {
        case .waiting(.keychain):
            cli = "waiting for you: allow Keychain access in Leeds HPC Monitor"
        case .waiting(.passwordRejected):
            cli = "waiting for you: the saved password was rejected; sign in in Leeds HPC Monitor"
        case .waiting(let reason):
            cli = "paused: \(reason.phrase), \(requestHold(session) == nil ? howToSignIn : "sign in at the Mac")"
        case .signInToContinue:
            // A request would not sign this one in (paused, or another
            // account, host or route since the drop): say what would.
            cli = "dropped: \(requestHold(session) == nil ? howToSignIn : "sign in at the Mac")"
        default:
            cli = text
        }
        return .init(live: false, next: text, cli: cli)
    }

    private func answer(_ request: AppStateChannel.Request) async -> AppStateChannel.Response {
        switch request.kind {
        case .reconnect:
            return await answerReconnect(request)
        case .settings:
            return answerSettings(request)
        }
    }

    /// `hpc-session reconnect`: treated as pressing Connect with the saved
    /// password (allowed during a retry wait and while paused after
    /// unanswered pushes; refused after the user's "no", and in quiet hours
    /// or the 10 minutes before them unless the user asked for it now),
    /// within `AutoReconnectPolicy.mayAcceptRequest`'s limits. Only what
    /// dropped is signed in again (`requestHold`). A cluster that is live,
    /// or whose master still answers, is reported as already signed in and
    /// never touched; one whose old master cannot be told gone is not
    /// signed in either (`MasterState`).
    private func answerReconnect(_ request: AppStateChannel.Request) async -> AppStateChannel.Response {
        func refused(_ message: String) -> AppStateChannel.Response {
            Log.sharing.notice("hpc-session reconnect refused: \(message, privacy: .public)")
            return AppStateChannel.Response(id: request.id, result: .refused, message: message)
        }
        var targets: [ClusterSession] = []
        if let names = request.clusters, !names.isEmpty {
            // A name given twice is one cluster.
            var seen: Set<String> = []
            for name in names where seen.insert(name).inserted {
                guard let session = sessions.first(where: { $0.id.rawValue == name }) else {
                    return refused("There is no cluster called \(name).")
                }
                guard session.isEnabled else {
                    return refused("\(session.displayName) is switched off in Leeds HPC Monitor: switch it on and sign in at the Mac.")
                }
                targets.append(session)
            }
        } else {
            targets = sessions.filter {
                $0.isEnabled && !$0.isLoggedIn && (lastDrops[$0.id] != nil || autoReconnect.plan(of: $0.id) != nil)
            }
            if targets.isEmpty {
                return AppStateChannel.Response(id: request.id, result: .nothingToDo, message: "Nothing to sign in: no cluster has dropped.")
            }
        }
        if isAutoConnectStateUnsaved {
            // A save that works again lets requests through.
            persistAutoConnectState()
        }
        let userAskedNow = request.nowInQuietHours == true
        if let refusal = autoReconnect.mayAcceptRequest(in: reconnectContext(now: clock()), userAskedNow: userAskedNow) {
            return refused(requestRefusalText(refusal))
        }
        var verdicts: [String: String] = [:]
        var toSignIn: [ClusterSession] = []
        var heldTexts: [String] = []
        for session in targets {
            if session.isLoggedIn {
                verdicts[session.id.rawValue] = "already-up"
                continue
            }
            // Only what dropped is signed in again, as it was.
            if let hold = requestHold(session) {
                verdicts[session.id.rawValue] = "signed-out"
                heldTexts.append(hold)
                continue
            }
            // Local only. A master that answers is left alone (the next
            // refresh finds it live); one that cannot be told gone is never
            // signed in over.
            switch await session.ownMasterState() {
            case .answers:
                verdicts[session.id.rawValue] = "already-up"
            case .unknown(let reason):
                Log.sharing.info("hpc-session reconnect: \(session.id.rawValue, privacy: .public)'s old session could not be checked (\(reason, privacy: .private))")
                verdicts[session.id.rawValue] = "unchecked"
            case .gone:
                toSignIn.append(session)
            }
        }
        let alreadyUp = targets.filter { verdicts[$0.id.rawValue] == "already-up" }.map(\.displayName)
        let unchecked = targets.filter { verdicts[$0.id.rawValue] == "unchecked" }.map(\.displayName)
        let alreadyText = ([
            alreadyUp.isEmpty ? "" : "\(alreadyUp.joined(separator: " and ")) \(alreadyUp.count == 1 ? "is" : "are") already signed in.",
            unchecked.isEmpty ? "" : "The old \(unchecked.joined(separator: " and ")) session\(unchecked.count == 1 ? "" : "s") could not be checked, so \(unchecked.count == 1 ? "it was" : "they were") not signed in (Leeds HPC Monitor looks again by itself).",
        ] + heldTexts).filter { !$0.isEmpty }.joined(separator: " ")
        guard !toSignIn.isEmpty else {
            if !unchecked.isEmpty || !heldTexts.isEmpty {
                return AppStateChannel.Response(id: request.id, result: .refused, message: alreadyText, clusters: verdicts)
            }
            return AppStateChannel.Response(id: request.id, result: .alreadyUp, message: alreadyText, clusters: verdicts)
        }
        // The checks above awaited: ask again before anything starts.
        if let refusal = autoReconnect.mayAcceptRequest(in: reconnectContext(now: clock()), userAskedNow: userAskedNow) {
            return refused(requestRefusalText(refusal))
        }
        // They may have taken long enough for the command to give up
        // waiting: past the deadline nothing starts.
        if let appStateChannel, !appStateChannel.isWithinDeadline(request) {
            return refused("Checking the old sessions took too long (more than \(Int(AppStateChannel.requestDeadline)) s since the request): nothing was signed in. Run hpc-session reconnect again.")
        }
        let previouslyAccepted = autoReconnect.lastRequestAcceptedAt
        autoReconnect.requestAccepted(at: clock())
        requestAllowsQuietHours = userAskedNow
        // On record before anything starts (each sign-in's marker is saved
        // again right before its helper runs).
        guard persistAutoConnectState() else {
            // Nothing started: no 2 minutes to wait for it either.
            autoReconnect.requestNotAccepted(previous: previouslyAccepted)
            return refused(requestRefusalText(.stateUnsaved))
        }
        let queued = enqueueLogins(for: toSignIn, forceReplace: false, origin: .requested)
        guard !queued.isEmpty else {
            return refused("The sign-in could not start: check the username (and the jump host on the rash route) in Leeds HPC Monitor.")
        }
        for id in queued {
            verdicts[id.rawValue] = "accepted"
        }
        requestReport = AppStateChannel.Status.RequestReport(
            id: request.id,
            clusters: Dictionary(queued.map { ($0.rawValue, "queued") }, uniquingKeysWith: { first, _ in first })
        )
        let names = queued.compactMap { session(for: $0)?.displayName }
        let message = "Signing in to \(names.joined(separator: " and ")): approve the Duo push on your phone."
            + (alreadyText.isEmpty ? "" : " " + alreadyText)
        Log.sharing.notice("hpc-session reconnect accepted: \(names.joined(separator: ", "), privacy: .public)")
        publishAutoConnectStatus()
        return AppStateChannel.Response(id: request.id, result: .accepted, message: message, clusters: verdicts)
    }

    /// A request whose sign-ins never started: no password could be read
    /// without asking (or none is saved), or the user cancelled during the
    /// read.
    private func requestEndedBeforeItsChain(_ ids: [ClusterID], generation: Int) {
        let word = loginChainGeneration == generation ? "password-unreadable" : "cancelled"
        for id in ids {
            reportRequested(id, word, onlyIfPending: true)
        }
    }

    /// Records how a requested sign-in of `id` stands, for the status file.
    /// `onlyIfPending`: only while it is still queued or signing in.
    private func reportRequested(_ id: ClusterID, _ state: String, onlyIfPending: Bool = false) {
        guard let current = requestReport?.clusters[id.rawValue] else {
            return
        }
        if onlyIfPending, current != "queued", current != "signing-in" {
            return
        }
        requestReport?.clusters[id.rawValue] = state
        publishAutoConnectStatus()
    }

    /// How a requested sign-in ended, in the status file's words.
    static func requestReportWord(_ outcome: LoginOutcome, duo: DuoPush) -> String {
        switch outcome {
        case .succeeded:
            return "signed-in"
        case .passwordRejected:
            return "password-rejected"
        case .passwordExpired:
            return "password-expired"
        case .jumpHostFailed:
            return "jump-host-failed"
        case .timedOut:
            return "timed-out"
        case .duoNotApproved:
            return duo == .declined ? "declined" : "not-approved"
        case .cancelled:
            return "cancelled"
        case .failed:
            return "failed"
        case .skipped:
            return "not-attempted"
        }
    }

    /// Why a request may not sign `session` in, or nil: it signs in again
    /// only a cluster that dropped, as it was (`isDroppedIdentity`), never
    /// one the user signed out, paused or switched off.
    private func requestHold(_ session: ClusterSession) -> String? {
        guard session.isEnabled else {
            return "\(session.displayName) is switched off in Leeds HPC Monitor: switch it on and sign in at the Mac."
        }
        if session.isPaused {
            return "\(session.displayName) is paused in Leeds HPC Monitor: resume it, or sign in at the Mac."
        }
        guard lastDrops[session.id] != nil || autoReconnect.plan(of: session.id) != nil else {
            return "\(session.displayName) was signed out by you (or never signed in): sign in at the Mac."
        }
        guard isDroppedIdentity(session.id, session.configuredSettings) else {
            return "\(session.displayName)'s account, host or route changed since it dropped: sign in at the Mac."
        }
        return nil
    }

    func requestRefusalText(_ refusal: AutoReconnectPolicy.RequestRefusal) -> String {
        switch refusal {
        case .noSavedPassword:
            return "No password is saved in Keychain: sign in once in Leeds HPC Monitor with Remember in Keychain on."
        case .passwordRejected:
            return "The saved password was rejected: sign in with the new one in Leeds HPC Monitor."
        case .keychain:
            return "Leeds HPC Monitor cannot read the saved password without asking: click Allow now in its session bar or Settings > Sessions, then Always Allow."
        case .signingIn:
            return "A sign-in is already running: approve its Duo push, or wait for it to end."
        case .tooSoon(let until):
            return "Asked less than 2 minutes ago: try again after \(ReconnectNext.clock(until, now: clock(), calendar: calendar()))."
        case .blocked:
            return "A Duo push from hpc-session reconnect went unanswered while automatic sign-in was paused (or the app stopped during it): sign in from Leeds HPC Monitor first."
        case .stateUnsaved:
            return "Leeds HPC Monitor cannot save its automatic sign-in record (is the disk full?), so a Duo push could not be counted: sign in at the Mac."
        case .stopped(.declined):
            return "A Duo push was declined (or its answer could not be told), so nothing more is sent until you sign in from Leeds HPC Monitor at the Mac."
        case .stopped(.cancelled):
            return "A sign-in was cancelled, so nothing more is sent until you sign in from Leeds HPC Monitor at the Mac."
        case .stopped(.stateUnreadable):
            return "The record of earlier Duo pushes could not be read, so nothing is sent until you sign in from Leeds HPC Monitor at the Mac."
        case .stopped(.unanswered):
            return "Automatic sign-in is paused: sign in from Leeds HPC Monitor at the Mac."
        case .quietHours(let until):
            let end = until.map { ReconnectNext.clock($0, now: clock(), calendar: calendar()) } ?? "the end of quiet hours"
            return "Quiet hours (or the 10 minutes before them) until \(end): no Duo push is sent while you may be asleep. Only if you yourself asked for this sign-in now: hpc-session reconnect --now-in-quiet-hours."
        }
    }

    /// `hpc-session auto-connect …` while the app runs: validated, applied
    /// and saved at once, as if changed in Settings > Sessions.
    private func answerSettings(_ request: AppStateChannel.Request) -> AppStateChannel.Response {
        guard let change = request.settings else {
            return AppStateChannel.Response(id: request.id, result: .refused, message: "No settings were given.")
        }
        if let problem = Self.problem(in: change) {
            return AppStateChannel.Response(id: request.id, result: .refused, message: problem)
        }
        settingsSource = .hpcSession
        defer { settingsSource = .settings }
        if let value = change.reconnectAutomatically {
            reconnectAutomatically = value
        }
        if let value = change.reconnectWhileAway {
            reconnectWhileAway = value
        }
        if let quiet = change.quietHours {
            quietHours = QuietHours(
                isEnabled: quiet.isEnabled ?? quietHours.isEnabled,
                start: quiet.start ?? quietHours.start,
                end: quiet.end ?? quietHours.end
            )
        }
        if let value = change.retryWaitMinutes {
            retryWaitMinutes = value
        }
        if let value = change.shareSessions {
            shareSessions = value
        }
        savePreferences()
        considerAutomaticSignIn()
        return AppStateChannel.Response(
            id: request.id,
            result: .accepted,
            message: "Saved.",
            settings: autoConnectSettings,
            readiness: autoConnectReadiness.text
        )
    }

    nonisolated static func problem(in change: AppStateChannel.SettingsChange) -> String? {
        if let quiet = change.quietHours {
            for minute in [quiet.start, quiet.end].compactMap({ $0 }) where !(0..<(24 * 60)).contains(minute) {
                return "Quiet hours are times of day (00:00 to 23:59); \(minute) minutes is not one."
            }
        }
        if let minutes = change.retryWaitMinutes, !PushBudget.retryWaitChoices.contains(minutes) {
            return "The retry wait is one of \(PushBudget.retryWaitChoices.map(String.init).joined(separator: ", ")) minutes."
        }
        return nil
    }

    // MARK: - Widget lease heartbeat

    /// Refreshes this build's run heartbeat at start, every 5 minutes and at
    /// quit, so a later launch can tell whether another build ran in
    /// between. The real clock: it is compared with files' modification
    /// times.
    private func noteRunning(force: Bool = false) {
        let now = Date()
        if force || lastRunAt.map({ now.timeIntervalSince($0) >= 5 * 60 }) ?? true {
            lastRunAt = now
            persistAutoConnectState()
        }
    }

    /// Paused and switched-off clusters never refresh, so their lease would
    /// expire and the widget would start collecting behind the user's back.
    private func startHeartbeat() {
        heartbeat?.invalidate()
        let timer = Timer(timeInterval: ClusterAppState.heartbeatInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                for session in self?.sessions ?? [] {
                    session.writeAppState(heartbeat: true)
                }
                self?.noteRunning()
            }
        }
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        heartbeat = timer
    }

    // MARK: - Desktop widget

    /// The launcher's own build log, relative to the project root. The
    /// script truncates and writes it itself, so the Process must never be
    /// pointed at it.
    nonisolated static let widgetBuildLog = ".runtime/swift-widget-build.log"
    /// Where the launcher's stdout/stderr go instead: a file rather than a
    /// pipe, because the script may start the widget binary directly and
    /// the widget inherits these descriptors — a pipe the app stopped
    /// reading would block or SIGPIPE the widget.
    nonisolated static let widgetLauncherOutput = ".runtime/widget-launcher.log"
    /// scripts/build_bundle.sh: another build of this checkout held the
    /// build lock for too long.
    nonisolated static let widgetBuildBusyExitCode: Int32 = 75

    /// Builds (incrementally) and relaunches the desktop widget through
    /// scripts/run_desktop_widget.sh. The script is always run, never
    /// skipped because a bundle already exists: opening an existing bundle
    /// launched a months-old single-cluster build that nothing ever
    /// rebuilt. When the bundle is current it only brings the widget
    /// forward. A second click while it runs is ignored; a failure shows
    /// the tail of the build log.
    func openDesktopWidget() {
        guard widgetLauncher == nil else {
            return
        }
        let root = appliedProjectRoot
        let launcher = "\(root)/scripts/run_desktop_widget.sh"
        guard FileManager.default.fileExists(atPath: launcher) else {
            report(.widget, "Desktop widget launcher is missing: \(launcher)")
            return
        }

        var environment = MonitorService.childEnvironment()
        // The widget validates this against scripts/hpc_snapshot.py, so a
        // bundle that was moved or copied still finds the checkout.
        environment["HPC_PROJECT_ROOT"] = root

        // stdout is a few status lines; stderr carries the script's own
        // error summary, for a failure before the build log was written.
        let outputURL = URL(fileURLWithPath: root).appendingPathComponent(Self.widgetLauncherOutput)
        let outputHandle: FileHandle
        do {
            try FileManager.default.createDirectory(
                at: outputURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            FileManager.default.createFile(atPath: outputURL.path, contents: nil)
            outputHandle = try FileHandle(forWritingTo: outputURL)
        } catch {
            report(.widget, "Could not prepare \(Self.widgetLauncherOutput): \(error.localizedDescription)")
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [launcher]
        process.currentDirectoryURL = URL(fileURLWithPath: root)
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outputHandle
        process.standardError = outputHandle
        let launchedAt = Date()
        process.terminationHandler = { [weak self] finished in
            let status = finished.terminationStatus
            try? outputHandle.close()
            Task { @MainActor in
                self?.desktopWidgetLauncherFinished(status: status, root: root, launchedAt: launchedAt)
            }
        }
        do {
            try process.run()
            widgetLauncher = process
            set(\.isPreparingDesktopWidget, true)
            Log.app.info("Building and launching the desktop widget")
        } catch {
            try? outputHandle.close()
            report(.widget, "Could not launch the desktop widget builder: \(error.localizedDescription)")
        }
    }

    private func desktopWidgetLauncherFinished(status: Int32, root: String, launchedAt: Date) {
        widgetLauncher = nil
        set(\.isPreparingDesktopWidget, false)
        guard status != 0 else {
            clearError([.widget])
            return
        }
        Log.app.error("Desktop widget launcher exited \(status, privacy: .public)")
        if status == Self.widgetBuildBusyExitCode {
            report(.widget, "Another build of this checkout is still running, so the desktop widget was not opened. Try again once it has finished.")
            return
        }
        report(.widget, Self.widgetFailureMessage(
            status: status,
            buildLog: Self.freshLog(Self.widgetBuildLog, root: root, since: launchedAt),
            launcherOutput: Self.freshLog(Self.widgetLauncherOutput, root: root, since: launchedAt) ?? ""
        ))
    }

    /// A log's text, only if this run wrote it (an older build log would
    /// describe a different failure).
    private static func freshLog(_ relativePath: String, root: String, since launchedAt: Date) -> String? {
        let path = "\(root)/\(relativePath)"
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let modified = attributes[.modificationDate] as? Date,
              modified >= launchedAt.addingTimeInterval(-1) else {
            return nil
        }
        return try? String(contentsOfFile: path, encoding: .utf8)
    }

    /// The error for a failed launcher run: the last few lines of the build
    /// log (the script ends it with the compiler errors and a final
    /// `build_bundle.sh: error:` line), else of the launcher's own output.
    nonisolated static func widgetFailureMessage(status: Int32, buildLog: String?, launcherOutput: String) -> String {
        func tail(_ text: String) -> String {
            text.split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .suffix(5)
                .joined(separator: "\n")
        }
        let logTail = buildLog.map(tail) ?? ""
        let details = logTail.isEmpty ? tail(launcherOutput) : logTail
        return "The desktop widget could not be built or launched (exit \(status))."
            + (details.isEmpty ? "" : "\n\n\(details)")
            + (buildLog == nil ? "" : "\n\nFull log: \(widgetBuildLog)")
    }

    // MARK: - Errors

    private func report(_ source: ErrorSource, _ message: String) {
        errorSource = source
        set(\.errorMessage, message)
    }

    private func clearError(_ sources: Set<ErrorSource>) {
        guard let errorSource, sources.contains(errorSource) else {
            return
        }
        self.errorSource = nil
        set(\.errorMessage, nil)
    }

    /// The ✕ on the app-level error box.
    func dismissError() {
        errorSource = nil
        set(\.errorMessage, nil)
    }

    private func set<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<AppModel, Value>, _ value: Value) {
        if self[keyPath: keyPath] != value {
            self[keyPath: keyPath] = value
        }
    }

    // MARK: - Project root

    /// Applies a project root at once (the field's submit action).
    func commitProjectRoot(_ value: String) {
        if projectRoot != value {
            projectRoot = value
        }
        applyProjectRoot(value)
    }

    private func startProjectRootMonitoring() {
        $projectRoot
            .dropFirst()
            .debounce(for: .milliseconds(800), scheduler: DispatchQueue.main)
            .removeDuplicates()
            .sink { [weak self] value in
                MainActor.assumeIsolated {
                    self?.applyProjectRoot(value)
                }
            }
            .store(in: &cancellables)
    }

    /// Validates the root; a valid new one becomes the applied root: it is
    /// remembered (UserDefaults, outside the root itself), every session
    /// re-reads its cache there, and preferences are saved there. An
    /// invalid one only shows the warning — nothing ever runs against a
    /// half-typed path.
    private func applyProjectRoot(_ raw: String) {
        let root = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidProjectRoot(root) else {
            reportInvalidProjectRoot(root)
            return
        }
        clearError([.projectRoot])
        guard root != appliedProjectRoot else {
            return
        }
        let oldRoot = appliedProjectRoot
        appliedProjectRoot = root
        defaults.set(root, forKey: Self.projectRootKey)
        Log.app.info("Project root changed to \(root, privacy: .private)")
        for session in sessions {
            session.projectRootDidChange(from: oldRoot)
        }
        savePreferences()
        // The push budget and the intents move with it: the next launch
        // reads them from the new root. The new root's own record is never
        // made less strict: the stricter budget of the two is kept (one
        // person answers every push, whichever checkout asked), and an
        // automatic sign-in it shows in flight counts as unanswered.
        let incoming = AutoConnectStore(projectRoot: root).load()
        var theirs = AutoReconnectPolicy(budget: incoming.budget)
        if let lost = incoming.automaticSignInSince {
            theirs.automaticSignInLost(at: lost, mode: reconnectMode)
        }
        autoReconnect.adoptStricterBudget(theirs.budget)
        lastSavedAutoConnectState = nil
        persistAutoConnectState()
    }

    private func validateProjectRoot() {
        if Self.isValidProjectRoot(appliedProjectRoot) {
            clearError([.projectRoot])
        } else {
            reportInvalidProjectRoot(appliedProjectRoot)
        }
    }

    private func reportInvalidProjectRoot(_ root: String) {
        report(.projectRoot, """
        Project root \(root.isEmpty ? "(empty)" : "'\(root)'") does not contain \(MonitorService.collectorScript). \
        Set Project root in Settings > General, under Advanced, to your checkout of this repository, or export HPC_PROJECT_ROOT before launching.
        """)
    }

    nonisolated static func isValidProjectRoot(_ root: String) -> Bool {
        !root.isEmpty && FileManager.default.fileExists(atPath: "\(root)/\(MonitorService.collectorScript)")
    }

    /// `ProjectRootLocator`'s rule (environment, the bundle's HPCProjectRoot
    /// Info.plist key, working directory, the checkout this bundle lives in),
    /// then the root the user last set by hand — which therefore survives a
    /// relaunch exactly when auto-detection fails, the case the "set Project
    /// root" message is about.
    private static func defaultProjectRoot(defaults: UserDefaults) -> String {
        defaultProjectRoot(
            environment: ProcessInfo.processInfo.environment,
            infoPlistValue: Bundle.main.object(forInfoDictionaryKey: ProjectRootLocator.infoPlistKey),
            currentDirectory: FileManager.default.currentDirectoryPath,
            bundlePath: Bundle.main.bundleURL.path,
            savedRoot: defaults.string(forKey: projectRootKey)
        )
    }

    /// The same with every input given (tests). Falls back to the working
    /// directory, whose error message then tells the user what to set.
    nonisolated static func defaultProjectRoot(
        environment: [String: String],
        infoPlistValue: Any?,
        currentDirectory: String,
        bundlePath: String,
        savedRoot: String?
    ) -> String {
        if let root = ProjectRootLocator.locate(
            environment: environment,
            infoPlistValue: infoPlistValue,
            currentDirectory: currentDirectory,
            bundlePath: bundlePath,
            isValid: isValidProjectRoot
        ) {
            return root
        }
        if let savedRoot, isValidProjectRoot(savedRoot) {
            return savedRoot
        }
        return currentDirectory
    }
}

/// Lets exactly one of two racing callbacks resume a continuation.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !claimed else {
            return false
        }
        claimed = true
        return true
    }
}
