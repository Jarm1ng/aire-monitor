import HPCCore
import AppKit
import CoreGraphics
import Foundation
import Network

// MARK: - Keeping sessions going on a Mac that moves around
//
// A laptop sleeps, changes networks and drops off the VPN, and every one of
// those can end the app's ControlMasters — and with them every `ssh aire`
// other programs run over the shared sessions. These pieces keep that
// graceful:
//
// - `ConnectivityMonitor` notices wake and network changes, so the app
//   checks its sessions at once instead of on the next (possibly backed-off)
//   refresh tick, and sharing drops links to masters that died.
// - `MasterExitWatcher` hears a master process exit the moment it happens
//   (a kernel event, no polling, no network), so a drop is noticed even
//   while App Nap slows the refresh timer.
// - `ClusterSession.droppedAt` tells a lost session from a Disconnect.
// - `AutoReconnectPolicy` (AutoReconnect.swift) decides when the app may sign
//   a dropped cluster in again by itself.

/// Seconds since the last keyboard, mouse or trackpad input in this login
/// session. Needs no permission.
enum UserPresence {
    /// Seconds since the last keyboard or mouse event from the hardware
    /// (`.hidSystemState`). `.combinedSessionState` would also count events
    /// another process posts into the login session (automation, remote
    /// control), which must never make the Mac look used.
    static func secondsSinceLastHardwareInput() -> TimeInterval {
        guard let anyInput = CGEventType(rawValue: UInt32.max) else {
            return .infinity
        }
        return CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: anyInput)
    }

    static func isActive(within window: TimeInterval = AutoReconnectPolicy.presenceWindow) -> Bool {
        secondsSinceLastHardwareInput() <= window
    }
}

/// Wake and network-path changes, delivered on the main actor (debounced by
/// the caller), plus whether a usable network path exists right now.
@MainActor
final class ConnectivityMonitor {
    enum Change: String {
        case wake
        case network
    }

    private(set) var isNetworkAvailable = true
    private var pathMonitor: NWPathMonitor?
    private var wakeObserver: NSObjectProtocol?
    private var lastPathSignature: String?
    private let onChange: @MainActor (Change) -> Void

    init(onChange: @escaping @MainActor (Change) -> Void) {
        self.onChange = onChange
    }

    func start() {
        guard pathMonitor == nil else {
            return
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.onChange(.wake)
            }
        }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            // Interfaces in use plus the status: a Wi-Fi network change
            // keeps the interface name, so also note whether IPv4/IPv6
            // gateways exist (they flip while a new network is joined).
            let signature = "\(path.status)|"
                + path.availableInterfaces.map(\.name).joined(separator: ",")
                + "|\(path.supportsIPv4)|\(path.supportsIPv6)|\(path.gateways.count)"
            Task { @MainActor in
                guard let self else {
                    return
                }
                self.isNetworkAvailable = available
                let changed = self.lastPathSignature != nil && self.lastPathSignature != signature
                self.lastPathSignature = signature
                if changed {
                    self.onChange(.network)
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "local.aire.monitor.network-path"))
        pathMonitor = monitor
    }

    func stop() {
        pathMonitor?.cancel()
        pathMonitor = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        wakeObserver = nil
    }
}

/// "3 h 12 min", "45 min", "under a minute": how long a session has been up
/// or lasted.
enum SessionAge {
    /// Past this age the session bar suggests renewing. The university
    /// VPN session has been seen ending about 12 h after it started,
    /// taking every SSH session over it along.
    static let renewSuggestedAfter: TimeInterval = 11 * 3600

    /// How long a session has been up, in the app's one duration wording
    /// ("45 min", "10 h 12 min", "2 days 2 h"), to the minute.
    static func text(_ interval: TimeInterval) -> String {
        let minutes = Int(max(interval, 0) / 60)
        if minutes < 1 {
            return "under a minute"
        }
        let days = minutes / 1440
        // Beside days, the minutes say nothing.
        return slurmDurationText(seconds: days > 0 ? (minutes / 60) * 3600 : minutes * 60)
    }

    /// "4:12" style clock for compact places (menu bar rows).
    static func clock(_ interval: TimeInterval) -> String {
        let minutes = Int(max(interval, 0) / 60)
        return String(format: "%d:%02d", minutes / 60, minutes % 60)
    }
}

/// One lost session: when, and how long it had been up (nil when the app
/// never saw its master's start).
struct SessionDrop: Equatable {
    let at: Date
    let lasted: TimeInterval?
    /// Found at launch: the session ended while the app was not running,
    /// some time before `at`.
    var whileAppClosed = false
}

/// How a dropped session is worded, shared by the session bar and the
/// menu bar so the two can never describe one drop differently.
struct SessionDropNote: Equatable {
    /// "14:05", "Fri 14:05" from an earlier day (a drop the last run saw),
    /// or "before 09:12" for a drop found at launch.
    let when: String
    /// "11 h 52 min": how long it had been up; nil when unknown.
    let lasted: String?
    /// What happens next: "sign in to continue", "signs in again at 08:00
    /// (quiet hours)", … (see `ReconnectNext`).
    let next: String
    /// Found at launch: it ended while the app was not running.
    var whileAppClosed = false

    static func make(drop: SessionDrop, next: ReconnectNext, now: Date = Date(), calendar: Calendar = .current) -> SessionDropNote {
        let time = clock(drop.at, now: now, calendar: calendar)
        return SessionDropNote(
            when: drop.whileAppClosed ? "before \(time)" : time,
            lasted: drop.lasted.map { SessionAge.text($0) },
            next: next.text(now: now, calendar: calendar),
            whileAppClosed: drop.whileAppClosed
        )
    }

    /// "14:05" today, "Fri 14:05" this past week, "27 Nov 14:05" before.
    static func clock(_ date: Date, now: Date, calendar: Calendar) -> String {
        let template: String
        if calendar.isDate(date, inSameDayAs: now) {
            template = "jmm"
        } else if now.timeIntervalSince(date) < 6 * 24 * 3600 {
            template = "EEEjmm"
        } else {
            template = "dMMMjmm"
        }
        return ReconnectNext.clockFormatter(template: template, calendar: calendar).string(from: date)
    }

    /// For a sentence: "at 14:05", or "before 09:12".
    var atText: String {
        whileAppClosed ? when : "at \(when)"
    }

    /// The older form: a policy state and the setting, no context.
    static func make(
        drop: SessionDrop,
        state: AutoReconnectPolicy.State?,
        reconnectAutomatically: Bool,
        isSigningIn: Bool
    ) -> SessionDropNote {
        let next: ReconnectNext
        switch state {
        case .attempting?:
            next = .signingInAgain
        case .pending?:
            next = reconnectAutomatically ? .whenYouAreBack : .signInToContinue
        case .suspended?:
            next = .signInToContinue
        case nil:
            next = isSigningIn ? .signingIn : .signInToContinue
        }
        return make(drop: drop, next: next)
    }

    /// The session bar's line: "dropped 14:05 · sign in to continue" (how
    /// long it lasted is in its tooltip).
    var barText: String {
        "dropped \(when) · \(next)"
    }

    /// The menu's note under the "Dropped 14:05" header:
    /// "Lasted 11 h 52 min · sign in to continue".
    var menuText: String {
        guard let lasted else {
            return next.prefix(1).uppercased() + next.dropFirst()
        }
        return "Lasted \(lasted) · \(next)"
    }
}

// MARK: - Hearing a master exit

/// Calls back the moment a ControlMaster process exits: a kqueue process
/// event (EVFILT_PROC / NOTE_EXIT) on the master's pid, which `ssh -O check`
/// reports over the local socket ("Master running (pid=N)"). It needs no
/// polling and no network, and unlike a timer it is not held back while App
/// Nap throttles the app. Masters are not the app's children (launchd runs
/// the sign-in helpers), but they are the same user's processes, which is
/// all kqueue needs.
@MainActor
final class MasterExitWatcher {
    private var watch: ProcessExitSource?

    /// The pid being watched, if any.
    var pid: pid_t? { watch?.pid }

    /// Watches `pid`, replacing any earlier watch. `onExit` runs on the
    /// main actor, at most once per watch.
    func watch(pid: pid_t, onExit: @escaping @MainActor () -> Void) {
        guard pid > 1, watch?.pid != pid else {
            return
        }
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.cancel()
                onExit()
            }
        }
        watch = ProcessExitSource(source, pid: pid)
        source.resume()
    }

    func cancel() {
        watch = nil
    }
}

/// Cancels its dispatch source when released, so the watcher needs no
/// (nonisolated) deinit of its own.
private final class ProcessExitSource: @unchecked Sendable {
    let source: DispatchSourceProcess
    let pid: pid_t

    init(_ source: DispatchSourceProcess, pid: pid_t) {
        self.source = source
        self.pid = pid
    }

    deinit {
        source.cancel()
    }
}
