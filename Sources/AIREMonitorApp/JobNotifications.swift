import HPCCore
import AppKit
import Foundation
import UserNotifications

/// Notification permission as the app understands it, including the
/// failure modes the system API reports only through a completion handler
/// (which used to be ignored, so a failing request looked like "Not
/// requested yet" forever and no alert ever fired).
enum NotificationAuthorization: Equatable, Sendable {
    /// Running as a bare binary without a bundle identifier
    /// (UNUserNotificationCenter aborts the process there).
    case unsupported
    case checking
    case notDetermined
    /// The permission request itself failed (the system's error text).
    case requestFailed(String)
    case denied
    case authorized
    case provisional
    case ephemeral

    var canPost: Bool {
        switch self {
        case .authorized, .provisional, .ephemeral:
            return true
        default:
            return false
        }
    }

    /// Settings wording.
    var summary: String {
        switch self {
        case .unsupported:
            return "Unavailable outside the app bundle"
        case .checking:
            return "Checking…"
        case .notDetermined:
            return "Not requested yet"
        case .requestFailed(let reason):
            return "Request failed: \(reason)"
        case .denied:
            return "Denied — enable in System Settings"
        case .authorized:
            return "Allowed"
        case .provisional:
            return "Allowed (provisional)"
        case .ephemeral:
            return "Ephemeral"
        }
    }

    /// What a button next to the summary should offer, if anything.
    var permissionAction: NotificationPermissionAction? {
        switch self {
        case .notDetermined, .requestFailed:
            return .request
        case .denied:
            return .openSystemSettings
        default:
            return nil
        }
    }
}

enum NotificationPermissionAction: Equatable, Sendable {
    case request
    case openSystemSettings

    var title: String {
        switch self {
        case .request:
            return "Request permission"
        case .openSystemSettings:
            return "Open System Settings"
        }
    }
}

/// One local notification, independent of UserNotifications types so tests
/// can inspect what would have been posted.
struct LocalNotification: Equatable, Sendable {
    let title: String
    let subtitle: String
    let body: String
    let identifier: String
    let thread: String
    /// The notification category, whose action buttons it shows.
    var category: String?
}

/// A notification category and its buttons (`UNNotificationCategory`).
struct LocalNotificationCategory: Equatable, Sendable {
    struct Action: Equatable, Sendable {
        let identifier: String
        let title: String
    }

    let identifier: String
    let actions: [Action]
}

/// The slice of UNUserNotificationCenter the app uses. Tests inject a fake:
/// the real center aborts or prompts inside a test runner.
@MainActor
protocol NotificationPosting: AnyObject {
    func install(delegate: UNUserNotificationCenterDelegate)
    func register(categories: [LocalNotificationCategory])
    func authorizationStatus() async -> UNAuthorizationStatus
    func requestAuthorization() async throws -> Bool
    func post(_ notification: LocalNotification)
}

@MainActor
final class UserNotificationCenterPoster: NotificationPosting {
    // Resolved lazily: merely creating the poster must not touch the
    // notification center (AppModel is built before launch finishes).
    private var center: UNUserNotificationCenter { .current() }

    func install(delegate: UNUserNotificationCenterDelegate) {
        center.delegate = delegate
    }

    func register(categories: [LocalNotificationCategory]) {
        center.setNotificationCategories(Set(categories.map { category in
            UNNotificationCategory(
                identifier: category.identifier,
                actions: category.actions.map { UNNotificationAction(identifier: $0.identifier, title: $0.title, options: []) },
                intentIdentifiers: [],
                options: []
            )
        }))
    }

    func authorizationStatus() async -> UNAuthorizationStatus {
        // Only the status crosses back to the main actor: UNNotificationSettings
        // is not Sendable in the macOS 15 SDK (CI's), so it never leaves the
        // callback.
        await withCheckedContinuation { continuation in
            center.getNotificationSettings { settings in
                continuation.resume(returning: settings.authorizationStatus)
            }
        }
    }

    func requestAuthorization() async throws -> Bool {
        // The completion-handler form, like authorizationStatus(): the async
        // one sends the non-Sendable center off the main actor, which the
        // Swift 6.1 compiler (Xcode 16, CI) rejects as a data race.
        try await withCheckedThrowingContinuation { continuation in
            center.requestAuthorization(options: [.alert, .sound]) { granted, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: granted)
                }
            }
        }
    }

    func post(_ notification: LocalNotification) {
        let content = UNMutableNotificationContent()
        content.title = notification.title
        content.subtitle = notification.subtitle
        content.body = notification.body
        content.sound = .default
        content.threadIdentifier = notification.thread
        if let category = notification.category {
            content.categoryIdentifier = category
        }
        let request = UNNotificationRequest(identifier: notification.identifier, content: content, trigger: nil)
        let identifier = notification.identifier
        center.add(request) { error in
            if let error {
                Log.notifications.error(
                    "Could not post \(identifier, privacy: .public): \(String(describing: error), privacy: .public)"
                )
            }
        }
    }
}

/// What a session needs to announce events. AppModel hands sessions the
/// shared JobNotificationService; tests hand them a recorder.
@MainActor
protocol ClusterEventNotifying: AnyObject {
    /// Posts the given job events (asynchronously; never touches session
    /// state, so it cannot cause an extra render pass).
    func notifyJobChanges(_ changes: JobStateChanges, cluster: ClusterProfile)
    /// Posts the "a GPU freed up" alert. True when it was actually queued,
    /// so the caller can start its cooldown.
    func notifyGPUBecameAvailable(
        cluster: ClusterProfile,
        idleCount: Int,
        gpuModel: String?,
        partitions: [String]
    ) async -> Bool
}

/// Posts job start/end and GPU-free alerts and tracks the permission.
///
/// The authorization status is queried only when something is about to be
/// posted, at launch and when the app becomes active — never once per
/// refresh (that used to cost two notification-settings XPC round trips per
/// cluster every 10 s and an extra app-wide render pass for an unchanged
/// summary).
@MainActor
final class JobNotificationService: NSObject, UNUserNotificationCenterDelegate, ClusterEventNotifying {
    static let notificationsSupported = Bundle.main.bundleIdentifier != nil

    private let poster: NotificationPosting?
    private let now: () -> Date
    private(set) var authorization: NotificationAuthorization
    /// Called on the main actor whenever `authorization` changes.
    var onAuthorizationChange: ((NotificationAuthorization) -> Void)?
    /// Called on the main actor with the identifier of an action button the
    /// user chose (`signInNowAction`, `allowKeychainAction`).
    var onAction: ((String) -> Void)?

    /// "Sign In Now": every dropped cluster, with the saved password.
    nonisolated static let signInNowAction = "auto-connect.sign-in-now"
    /// "Allow Now": read the saved password once with the Keychain prompt.
    nonisolated static let allowKeychainAction = "auto-connect.allow-keychain"
    nonisolated static let signInCategory = "auto-connect.sign-in"
    nonisolated static let keychainCategory = "auto-connect.keychain"
    nonisolated static let categories = [
        LocalNotificationCategory(identifier: signInCategory, actions: [.init(identifier: signInNowAction, title: "Sign In Now")]),
        LocalNotificationCategory(identifier: keychainCategory, actions: [.init(identifier: allowKeychainAction, title: "Allow Now")])
    ]
    private var isRequesting = false
    private var lastRequestError: String?

    private static let iso8601 = ISO8601DateFormatter()

    /// `poster` defaults to the real notification center when the process
    /// has a bundle identifier, and to nothing (alerts unsupported) for a
    /// bare `swift run` binary.
    init(poster: NotificationPosting?, now: @escaping () -> Date = Date.init) {
        self.poster = poster
        self.now = now
        self.authorization = poster == nil ? .unsupported : .checking
        super.init()
    }

    convenience override init() {
        let poster: NotificationPosting? = Self.notificationsSupported ? UserNotificationCenterPoster() : nil
        self.init(poster: poster)
    }

    /// Installs the delegate and asks for permission when it has never been
    /// decided. Called from applicationDidFinishLaunching (via
    /// AppModel.start()): a request made while the app is still launching
    /// failed on every launch.
    func configure() {
        guard let poster else {
            update(.unsupported)
            return
        }
        poster.install(delegate: self)
        poster.register(categories: Self.categories)
        refreshAuthorization(requestIfUndetermined: true)
    }

    /// Re-reads the permission; while it is still undetermined (the last
    /// request failed, or was never answered) asks again. Called when the
    /// app becomes active, which also catches changes made in System
    /// Settings.
    func refreshAuthorization(requestIfUndetermined: Bool) {
        guard let poster else {
            return
        }
        Task {
            let status = await poster.authorizationStatus()
            if status == .notDetermined, requestIfUndetermined, !isRequesting {
                await request(using: poster)
            } else {
                update(from: status)
            }
        }
    }

    /// The Notifications settings' permission button.
    func performPermissionAction() {
        switch authorization.permissionAction {
        case .request:
            guard let poster, !isRequesting else {
                return
            }
            Task {
                await request(using: poster)
            }
        case .openSystemSettings:
            let settings = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")
            if let settings {
                NSWorkspace.shared.open(settings)
            }
        case nil:
            break
        }
    }

    private func request(using poster: NotificationPosting) async {
        isRequesting = true
        defer { isRequesting = false }
        do {
            let granted = try await poster.requestAuthorization()
            lastRequestError = nil
            Log.notifications.info("Notification authorization answered: granted=\(granted, privacy: .public)")
        } catch {
            let nsError = error as NSError
            lastRequestError = nsError.localizedDescription
            Log.notifications.error(
                "Notification authorization request failed: \(nsError.domain, privacy: .public) \(nsError.code, privacy: .public) \(nsError.localizedDescription, privacy: .public)"
            )
        }
        update(from: await poster.authorizationStatus())
    }

    private func update(from status: UNAuthorizationStatus) {
        let value: NotificationAuthorization
        switch status {
        case .authorized:
            value = .authorized
        case .provisional:
            value = .provisional
        case .ephemeral:
            value = .ephemeral
        case .denied:
            value = .denied
        case .notDetermined:
            value = lastRequestError.map { .requestFailed($0) } ?? .notDetermined
        @unknown default:
            value = .notDetermined
        }
        update(value)
    }

    private func update(_ value: NotificationAuthorization) {
        guard value != authorization else {
            return
        }
        authorization = value
        onAuthorizationChange?(value)
    }

    /// Fresh status right before posting, so a grant or revocation made in
    /// System Settings takes effect without relaunching.
    private func postingAllowed(_ poster: NotificationPosting) async -> Bool {
        update(from: await poster.authorizationStatus())
        return authorization.canPost
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let action = response.actionIdentifier
        guard action == Self.signInNowAction || action == Self.allowKeychainAction else {
            return
        }
        await MainActor.run {
            self.onAction?(action)
        }
    }

    // MARK: - ClusterEventNotifying

    func notifyJobChanges(_ changes: JobStateChanges, cluster: ClusterProfile) {
        guard let poster, !changes.isEmpty else {
            return
        }
        Task {
            guard await postingAllowed(poster) else {
                Log.notifications.debug("Job events for \(cluster.id.rawValue, privacy: .public) not posted: not authorized")
                return
            }
            for notification in Self.notifications(for: changes, cluster: cluster, timestamp: Self.iso8601.string(from: now())) {
                poster.post(notification)
            }
        }
    }

    func notifyGPUBecameAvailable(
        cluster: ClusterProfile,
        idleCount: Int,
        gpuModel: String?,
        partitions: [String]
    ) async -> Bool {
        guard let poster, await postingAllowed(poster) else {
            return false
        }
        let nodesText = partitions.isEmpty
            ? "GPU nodes"
            : "\(partitions.joined(separator: ", ")) partition nodes"
        let modelText = gpuModel.map { " \($0)" } ?? ""
        let countText = "\(idleCount)\(modelText) GPU\(idleCount == 1 ? "" : "s")"
        poster.post(LocalNotification(
            title: "GPU available on \(cluster.displayName)",
            subtitle: "Idle GPUs detected",
            body: "\(countText) idle across \(nodesText)",
            identifier: "\(cluster.id.rawValue)-gpu-available-\(Self.iso8601.string(from: now()))",
            thread: "\(cluster.id.rawValue)-gpu-availability"
        ))
        return true
    }

    /// "AIRE session dropped": a live session was lost without the user
    /// asking (sleep, a network change, the VPN ending).
    /// `offerSignIn`: a usable password is saved, so the alert carries
    /// "Sign In Now" when nothing happens by itself.
    func notifySessionDropped(cluster: ClusterProfile, lasted: TimeInterval?, next: ReconnectNext, whileAppClosed: Bool = false, offerSignIn: Bool = false) {
        guard let poster else {
            return
        }
        let when = now()
        Task {
            guard await postingAllowed(poster) else {
                return
            }
            poster.post(Self.sessionDroppedNotification(
                cluster: cluster,
                lasted: lasted,
                next: next,
                whileAppClosed: whileAppClosed,
                offerSignIn: offerSignIn,
                now: when,
                timestamp: Self.iso8601.string(from: when)
            ))
        }
    }

    /// "Automatic sign-in paused": a push problem stopped it, and these
    /// dropped clusters wait for the user.
    func notifyAutomaticSignInPaused(why: String, waiting: [String], offerSignIn: Bool) {
        post(Self.automaticSignInPausedNotification(
            why: why,
            waiting: waiting,
            offerSignIn: offerSignIn,
            timestamp: Self.iso8601.string(from: now())
        ))
    }

    /// "Signing in while away is not ready": what it waits for.
    func notifyAutoConnectNotReady(missing: [AutoConnectReadiness.Missing]) {
        post(Self.autoConnectNotReadyNotification(missing: missing, timestamp: Self.iso8601.string(from: now())))
    }

    private func post(_ notification: LocalNotification) {
        guard let poster else {
            return
        }
        Task {
            guard await postingAllowed(poster) else {
                return
            }
            poster.post(notification)
        }
    }

    nonisolated static func automaticSignInPausedNotification(
        why: String,
        waiting: [String],
        offerSignIn: Bool,
        timestamp: String
    ) -> LocalNotification {
        let names = waiting.joined(separator: " and ")
        return LocalNotification(
            title: "Automatic sign-in paused",
            subtitle: why.prefix(1).uppercased() + why.dropFirst(),
            body: "\(names) \(waiting.count == 1 ? "waits" : "wait") for you. "
                + (offerSignIn ? "Sign In Now uses the saved password (one Duo push each)." : "Connect in Leeds HPC Monitor to sign in again."),
            identifier: "auto-connect-paused-\(timestamp)",
            thread: "auto-connect",
            category: offerSignIn ? signInCategory : nil
        )
    }

    nonisolated static func autoConnectNotReadyNotification(missing: [AutoConnectReadiness.Missing], timestamp: String) -> LocalNotification {
        let needsKeychain = missing.contains(.keychainAccess)
        let what = missing.map(\.text).joined(separator: ", ")
        let body: String
        if needsKeychain {
            body = "Allow Now, then choose Always Allow when macOS asks, so the saved password can be read with nobody at the Mac."
        } else {
            body = "Until then a dropped session waits for you. Fix it in Settings > Sessions of Leeds HPC Monitor."
        }
        return LocalNotification(
            title: "Auto-connect is not ready",
            subtitle: what.prefix(1).uppercased() + what.dropFirst(),
            body: body,
            identifier: "auto-connect-not-ready-\(timestamp)",
            thread: "auto-connect",
            category: needsKeychain ? keychainCategory : nil
        )
    }

    /// The drop alert: what ended, and the real next step — the same
    /// phrase the session bar and the menu show (`ReconnectNext`).
    nonisolated static func sessionDroppedNotification(
        cluster: ClusterProfile,
        lasted: TimeInterval?,
        next: ReconnectNext,
        whileAppClosed: Bool = false,
        offerSignIn: Bool = false,
        now: Date = Date(),
        timestamp: String
    ) -> LocalNotification {
        let lastedText = lasted.map { " after \(SessionAge.text($0))" } ?? ""
        let phrase = next.text(now: now)
        let sentence = phrase.prefix(1).uppercased() + phrase.dropFirst()
        let body: String
        switch next {
        case .signInToContinue, .signingIn, .waiting(.attemptsUsedUp):
            body = "Commands over it stop until you sign in again (Connect in Leeds HPC Monitor)."
        case .waiting:
            body = sentence + ". Connect in Leeds HPC Monitor to sign in again."
        default:
            body = sentence + "."
        }
        return LocalNotification(
            title: "\(cluster.displayName) session dropped",
            subtitle: whileAppClosed ? "The SSH session ended while the app was not running" : "The SSH session ended\(lastedText)",
            body: body,
            identifier: "\(cluster.id.rawValue)-session-dropped-\(timestamp)",
            thread: "\(cluster.id.rawValue)-session",
            // Nothing happens by itself: the button signs in now.
            category: offerSignIn && !next.isAutomatic && next != .signingIn ? signInCategory : nil
        )
    }

    // MARK: - Content

    /// The notifications one set of changes produces. Pure, for tests.
    nonisolated static func notifications(for changes: JobStateChanges, cluster: ClusterProfile, timestamp: String) -> [LocalNotification] {
        let id = cluster.id.rawValue
        let thread = "\(id)-job-events"
        switch changes.delivery {
        case .summary(let gap):
            return [catchUpSummary(changes, cluster: cluster, gap: gap, timestamp: timestamp, thread: thread)]
        case .individual:
            var result = changes.started.map { start in
                LocalNotification(
                    title: "\(cluster.displayName) · job started",
                    subtitle: "Your job started",
                    body: "\(displayName(name: start.name, jobId: start.jobId)) (#\(start.jobId))\nNow running on partition \(start.partition).",
                    identifier: "\(id)-job-started-\(start.jobId)-\(timestamp)",
                    thread: thread
                )
            }
            if changes.ended.count == 1, let ending = changes.ended.first {
                let subtitle = ending.finalState == JobEnding.leftQueue
                    ? "Job finished or left the queue"
                    : "Job ended: \(ending.finalState)"
                result.append(LocalNotification(
                    title: "\(cluster.displayName) · job ended",
                    subtitle: subtitle,
                    body: [
                        "\(displayName(name: ending.name, jobId: ending.jobId)) (#\(ending.jobId))",
                        "Partition \(ending.partition) • previous state \(ending.lastState)",
                        ending.detail
                    ].joined(separator: "\n"),
                    identifier: "\(id)-job-ended-\(ending.jobId)-\(ending.finalState)-\(timestamp)",
                    thread: thread
                ))
            } else if changes.ended.count > 1 {
                result.append(LocalNotification(
                    title: "\(cluster.displayName) · jobs ended",
                    subtitle: "\(changes.ended.count) jobs ended",
                    body: changes.ended.map(endingLine).joined(separator: "\n"),
                    identifier: "\(id)-jobs-ended-summary-\(timestamp)",
                    thread: thread
                ))
            }
            return result
        }
    }

    nonisolated private static func catchUpSummary(
        _ changes: JobStateChanges,
        cluster: ClusterProfile,
        gap: TimeInterval,
        timestamp: String,
        thread: String
    ) -> LocalNotification {
        var counts: [String] = []
        if !changes.ended.isEmpty {
            counts.append("\(changes.ended.count) job\(changes.ended.count == 1 ? "" : "s") ended or left the queue")
        }
        if !changes.started.isEmpty {
            counts.append("\(changes.started.count) started")
        }
        var lines = changes.ended.map(endingLine)
            + changes.started.map { "\(displayName(name: $0.name, jobId: $0.jobId)) (#\($0.jobId)) — started" }
        let limit = 6
        if lines.count > limit {
            let hidden = lines.count - limit
            lines = Array(lines.prefix(limit)) + ["… and \(hidden) more"]
        }
        return LocalNotification(
            title: "\(cluster.displayName) · while you were away",
            subtitle: "Not watched for \(slurmDurationText(seconds: Int(gap))): \(counts.joined(separator: ", "))",
            body: lines.joined(separator: "\n"),
            identifier: "\(cluster.id.rawValue)-jobs-catch-up-\(timestamp)",
            thread: thread
        )
    }

    nonisolated private static func endingLine(_ ending: JobEnding) -> String {
        "\(displayName(name: ending.name, jobId: ending.jobId)) (#\(ending.jobId)) — \(ending.finalState)"
    }

    nonisolated private static func displayName(name: String, jobId: String) -> String {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleanName.isEmpty ? "Job \(jobId)" : cleanName
    }
}
