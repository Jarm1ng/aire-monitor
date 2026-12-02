import HPCCore
import Combine
import Foundation
import Testing
@testable import AIREMonitorApp

// The automatic sign-in through the coordinator, with fakes for the SSH
// helpers, the Keychain, presence, the clock and sharing: drops really
// lead to sign-ins (with the saved password only), quiet hours and the push
// budget hold them back across clusters, the relaunch rule, the Keychain
// cases, and the sharing pass that runs right after every sign-in.

private let london: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Europe/London")!
    calendar.locale = Locale(identifier: "en_GB")
    return calendar
}()

private func at(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
    london.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
}

private let missingMaster = MonitorError.processFailed(
    "connection lost: SSH control master is not running (log in again from the app)"
)

/// Records every sharing pass instead of touching ~/.ssh.
final class RecordingSharing: SessionSharingReconciling, @unchecked Sendable {
    private let lock = NSLock()
    private var _passes: [[SharedMaster]] = []

    var passCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _passes.count
    }

    var lastMasters: [SharedMaster] {
        lock.lock()
        defer { lock.unlock() }
        return _passes.last ?? []
    }

    func reconcile(masters: [SharedMaster], share: Bool, now: Date) async -> SessionSharingReport {
        record(masters)
        return SessionSharingReport(isSharing: share)
    }

    private func record(_ masters: [SharedMaster]) {
        lock.withLock {
            _passes.append(masters)
        }
    }

    func invalidateAliases() async {}
}

final class PresenceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var present = false

    var value: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return present
        }
        set {
            lock.lock()
            present = newValue
            lock.unlock()
        }
    }
}

/// Seconds since the last hardware input, as the test says.
final class IdleSeconds: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds: TimeInterval = 0

    var value: TimeInterval {
        get {
            lock.withLock { seconds }
        }
        set {
            lock.withLock { seconds = newValue }
        }
    }
}

@MainActor
final class ReconnectHarness {
    static let saved = "saved-password"

    let root: TemporaryProjectRoot
    let ownsRoot: Bool
    let suiteName = "hpc-monitor-tests-\(UUID().uuidString)"
    let defaults: UserDefaults
    let credentials: FakeCredentialStore
    let poster = FakeNotificationPoster()
    let clock: TestClock
    let presence = PresenceFlag()
    let idle = IdleSeconds()
    /// Time the Mac spent asleep (`sleepMac`): awake time lags the clock by it.
    let asleep = IdleSeconds()
    let sharing = RecordingSharing()
    private(set) var backends: [ClusterID: FakeBackend] = [:]
    private(set) var schedulers: [ClusterID: ManualScheduler] = [:]
    let model: AppModel
    private var stopped = false

    /// `live`: whether a master answers at launch (the startup probe).
    init(
        away: Bool,
        root: TemporaryProjectRoot? = nil,
        state: AutoConnectState = AutoConnectState(),
        start: Date,
        route: ConnectionRoute = .directVPN,
        live: Bool = true,
        appStateDirectory: URL? = nil,
        shareSessions: Bool = true
    ) throws {
        self.root = try root ?? TemporaryProjectRoot()
        ownsRoot = root == nil
        try self.root.write("# collector stub\n", to: MonitorService.collectorScript)
        defaults = UserDefaults(suiteName: suiteName)!
        credentials = FakeCredentialStore(items: ["\(AppModel.keychainAccountPrefix)\(testUsername)": Self.saved])
        poster.status = .authorized
        clock = TestClock(start)
        let clock = self.clock
        var sessions: [ClusterSession] = []
        for id in [ClusterID.aire, .calder] {
            let backend = FakeBackend(snapshot: makeSnapshot(cluster: id))
            if !live {
                // Only the startup probe finds nothing; later ones succeed.
                backend.enqueueCollect(.failure(missingMaster))
            }
            let scheduler = ManualScheduler()
            backends[id] = backend
            schedulers[id] = scheduler
            sessions.append(ClusterSession(
                profile: catalogProfile(id),
                isEnabled: true,
                hostname: nil,
                backend: backend,
                scheduler: scheduler,
                terminals: makeTestTerminalManager(),
                files: FileBrowserModel(),
                now: { clock.now }
            ))
        }
        var preferences = AppPreferences()
        preferences.username = testUsername
        preferences.route = route
        preferences.reconnectAutomatically = true
        preferences.reconnectWhileAway = away
        preferences.shareSessions = shareSessions
        let presence = self.presence
        let idle = self.idle
        let asleep = self.asleep
        model = AppModel(
            sessions: sessions,
            preferences: preferences,
            projectRoot: self.root.path,
            defaults: defaults,
            credentials: credentials,
            notificationService: JobNotificationService(poster: poster, now: { clock.now }),
            sharingService: sharing,
            autoConnectState: state,
            clock: { clock.now },
            isUserPresent: { presence.value },
            hardwareIdleSeconds: { idle.value },
            calendar: { london },
            appStateDirectory: appStateDirectory,
            uptime: { clock.now.timeIntervalSince1970 - asleep.value }
        )
    }

    /// The Mac sleeps for `seconds`: the clock moves on, awake time does not.
    func sleepMac(_ seconds: TimeInterval) {
        clock.advance(seconds)
        asleep.value += seconds
    }

    func backend(_ id: ClusterID) -> FakeBackend { backends[id]! }
    func session(_ id: ClusterID) -> ClusterSession { model.session(for: id)! }

    /// Starts the model and waits for both startup probes and the saved
    /// password check.
    func start(expectLive: Bool = true) async throws {
        model.start()
        try await waitUntil("startup probes") {
            self.model.sessions.allSatisfy(\.hasCompletedFirstProbe)
                && (!expectLive || self.model.sessions.allSatisfy(\.isLoggedIn))
                && self.model.hasSavedPassword
        }
        await settle()
    }

    /// The master of `id` vanishes; its next refresh finds that out (and
    /// an automatic sign-in may already be on its way when this returns).
    func drop(_ id: ClusterID) async throws {
        let before = backend(id).completedCollections
        backend(id).enqueueCollect(.failure(missingMaster))
        schedulers[id]!.fire()
        try await waitUntil("\(id.rawValue)'s failing refresh") {
            self.backend(id).completedCollections > before && !self.session(id).refreshInFlight
        }
        await settle()
    }

    func waitForChain() async throws {
        try await waitUntil("sign-ins finished") {
            !self.model.isAnyLoginActive && self.model.sessions.allSatisfy { !$0.refreshInFlight }
        }
        await settle()
    }

    func stop() {
        guard !stopped else {
            return
        }
        stopped = true
        model.prepareForTermination()
        UserDefaults().removePersistentDomain(forName: suiteName)
        if ownsRoot {
            root.remove()
        }
    }
}

@MainActor
@Suite("Automatic sign-in (coordinator)", .serialized)
struct AutoReconnectModelTests {
    @Test("A drop at the Mac is signed in again by itself, with the saved password, never the typed field")
    func presentModeSignsInAgain() async throws {
        let h = try ReconnectHarness(away: false, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        h.presence.value = true
        try await h.start()
        h.model.password = "typed-but-never-sent"
        try await h.drop(.aire)
        try await waitUntil("signed in again") { h.backend(.aire).loginCalls.count == 1 && h.session(.aire).isLoggedIn }
        let call = try #require(h.backend(.aire).loginCalls.first)
        #expect(call.password == ReconnectHarness.saved)
        #expect(!call.forceReplace, "an automatic sign-in only ever reuses or signs in; it never replaces a master")
        #expect(h.backend(.aire).keepLiveMastersCalls == [true], "nor closes a master, its own or the shared rash one, that is not proven gone")
        #expect(h.model.password == "typed-but-never-sent")
        try await waitUntil("drop cleared") { h.model.lastDrops[.aire] == nil }
        #expect(h.backend(.aire).masterChecks >= 1, "the old master's socket was checked first")
        #expect(h.backend(.calder).loginCalls.isEmpty)
    }

    @Test("At the Mac only: nobody there, nothing happens, and the card says so")
    func presentModeWaitsForPresence() async throws {
        let h = try ReconnectHarness(away: false, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        try await h.start()
        try await h.drop(.aire)
        await settle()
        #expect(h.backend(.aire).loginCalls.isEmpty)
        #expect(h.model.reconnectNext(for: .aire) == .whenYouAreBack)
        h.presence.value = true
        h.model.considerAutomaticSignIn()
        try await waitUntil("signed in once someone is there") { h.backend(.aire).loginCalls.count == 1 }
    }

    @Test("An old master that still answers is never signed in over; it is waited for")
    func oldMasterStillAnswers() async throws {
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        try await h.start()
        h.backend(.aire).setMasterAlive(true)
        try await h.drop(.aire)
        await settle()
        #expect(h.backend(.aire).loginCalls.isEmpty)
        #expect(h.model.reconnectNext(for: .aire) == .oldSessionClosing)
        h.backend(.aire).setMasterAlive(false)
        h.clock.advance(31)
        h.model.considerAutomaticSignIn()
        try await waitUntil("signed in once it closed") { h.backend(.aire).loginCalls.count == 1 }
    }

    @Test("An old master that cannot be told gone is never signed in over: no password read, looked at again")
    func oldMasterUnchecked() async throws {
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        try await h.start()
        // Every check fails the way a broken ~/.ssh/config makes it fail.
        h.backend(.aire).setMasterState(.unknown("config: line 3: Bad configuration option: controlpersistt"))
        let reads = h.credentials.reads.count
        try await h.drop(.aire)
        await settle()
        #expect(h.backend(.aire).loginCalls.isEmpty)
        #expect(h.credentials.reads.count == reads, "the saved password is not read for a master that may be live")
        #expect(h.model.reconnectNext(for: .aire) == .oldSessionUnchecked)
        #expect(h.model.autoReconnect.plan(of: .aire)?.attempts == 0)
        // Still unknown 30 s later: looked at again, still nothing.
        let checks = h.backend(.aire).masterChecks
        h.clock.advance(31)
        h.model.considerAutomaticSignIn()
        try await waitUntil("looked at again") { h.backend(.aire).masterChecks > checks }
        await settle()
        #expect(h.backend(.aire).loginCalls.isEmpty)
        #expect(h.model.reconnectNext(for: .aire) == .oldSessionUnchecked)
        // Proven gone: signed in, with every master that is not proven gone
        // left alone by the helpers too.
        h.backend(.aire).setMasterState(.gone)
        h.clock.advance(31)
        h.model.considerAutomaticSignIn()
        try await waitUntil("signed in once proven gone") { h.backend(.aire).loginCalls.count == 1 }
        #expect(h.backend(.aire).keepLiveMastersCalls == [true])
    }

    @Test("An old master that answers wins over one that cannot be told: either way nothing is signed in over")
    func ownMasterStateCombines() async throws {
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        try await h.start()
        for (state, expected) in [
            (MasterState.answers, MasterState.answers),
            (.unknown("timed out"), .unknown("timed out")),
            (.gone, .gone),
        ] {
            h.backend(.aire).setMasterState(state)
            #expect(await h.session(.aire).ownMasterState() == expected)
        }
    }

    @Test("While the record cannot be saved no automatic push starts, the card says so, and a save that works lets it go")
    func unsavedRecordHolds() async throws {
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        try await h.start()
        // A directory where the file goes: every save fails.
        let file = URL(fileURLWithPath: h.root.path).appendingPathComponent(".runtime/auto_connect.json")
        try? FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        let reads = h.credentials.reads.count
        try await h.drop(.aire)
        try await waitUntil("held") { h.model.reconnectNext(for: .aire) == .recordUnsaved }
        #expect(h.model.isAutoConnectStateUnsaved)
        h.clock.advance(31)
        h.model.considerAutomaticSignIn()
        await settle()
        #expect(h.backend(.aire).loginCalls.isEmpty)
        #expect(h.credentials.reads.count == reads, "not even the password is read")
        try FileManager.default.removeItem(at: file)
        h.clock.advance(31)
        h.model.considerAutomaticSignIn()
        try await waitUntil("signed in once the record saves") { h.backend(.aire).loginCalls.count == 1 }
        #expect(!h.model.isAutoConnectStateUnsaved)
    }

    @Test("A new project root never gets a less strict record: the stricter budget wins, both ways")
    func rootChangeKeepsStricterBudget() async throws {
        // Stopped here, nothing in the new root: the new root's file is stopped.
        var stopped = AutoConnectState()
        stopped.budget.stop(.cancelled)
        let h = try ReconnectHarness(away: true, state: stopped, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        try await h.start()
        let other = try TemporaryProjectRoot()
        defer { other.remove() }
        try other.write("# collector stub\n", to: MonitorService.collectorScript)
        h.model.commitProjectRoot(other.path)
        #expect(AutoConnectStore(projectRoot: other.path).load().budget.stop == .cancelled)

        // Fresh here, a stopped record (and one in flight) in the new root:
        // it stays stopped, and this run stops too.
        let g = try ReconnectHarness(away: true, start: at(2026, 12, 1, 10, 0))
        defer { g.stop() }
        try await g.start()
        let third = try TemporaryProjectRoot()
        defer { third.remove() }
        try third.write("# collector stub\n", to: MonitorService.collectorScript)
        var theirs = AutoConnectState()
        theirs.budget.pushUnanswered(at: at(2026, 12, 1, 9, 0))
        theirs.automaticSignInSince = at(2026, 12, 1, 9, 30)
        try AutoConnectStore(projectRoot: third.path).save(theirs)
        g.model.commitProjectRoot(third.path)
        #expect(g.model.autoReconnect.budget.unansweredInARow == 2, "their strike and the lost attempt both count")
        #expect(AutoConnectStore(projectRoot: third.path).load().budget.unansweredInARow == 2)
    }

    @Test("A session found live soon after an automatic attempt counted as unanswered was that push's success")
    func lateSuccess() async throws {
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        try await h.start()
        // The helper was given up on (a slow verify after a late approval).
        h.backend(.aire).enqueueLogin(.failure(LoginFailure(error: .loginTimedOut("watchdog"), duo: .unanswered)))
        try await h.drop(.aire)
        try await waitUntil("tried") { h.backend(.aire).loginCalls.count == 1 }
        try await h.waitForChain()
        #expect(h.model.autoReconnect.budget.unansweredInARow == 1)
        // The master came up after all: the next probe finds it.
        h.clock.advance(60)
        h.schedulers[.aire]!.fire()
        try await waitUntil("live") { h.session(.aire).isLoggedIn }
        await settle()
        #expect(h.model.autoReconnect.budget.unansweredInARow == 0, "counted as the approved success it was")

        // A cancel is never lifted this way.
        let g = try ReconnectHarness(away: true, start: at(2026, 12, 1, 10, 0))
        defer { g.stop() }
        try await g.start()
        g.backend(.aire).enqueueLogin(.failure(LoginFailure(error: .loginTimedOut("watchdog"), duo: .unanswered)))
        try await g.drop(.aire)
        try await waitUntil("tried") { g.backend(.aire).loginCalls.count == 1 }
        try await g.waitForChain()
        g.model.cancelLogins()
        #expect(g.model.autoReconnect.budget.stop == .cancelled)
        g.clock.advance(60)
        g.schedulers[.aire]!.fire()
        try await waitUntil("live") { g.session(.aire).isLoggedIn }
        await settle()
        #expect(g.model.autoReconnect.budget.stop == .cancelled)

        // Nor a decline that came after the attempt: AIRE charged, then the
        // user's own push for Calder declined, then AIRE found live.
        let d = try ReconnectHarness(away: true, start: at(2026, 12, 1, 14, 0))
        defer { d.stop() }
        try await d.start()
        d.backend(.aire).enqueueLogin(.failure(LoginFailure(error: .processFailed("verify failed"), duo: .approved)))
        try await d.drop(.aire)
        try await waitUntil("tried") { d.backend(.aire).loginCalls.count == 1 }
        try await d.waitForChain()
        #expect(d.model.autoReconnect.budget.unansweredInARow == 1)
        d.clock.advance(60)
        try await d.drop(.calder)
        d.backend(.calder).enqueueLogin(.failure(LoginFailure(error: .duoNotApproved("declined"), duo: .declined)))
        d.model.connect(.calder)
        try await waitUntil("declined") { d.model.autoReconnect.budget.stop == .declined }
        try await d.waitForChain()
        d.clock.advance(60)
        d.schedulers[.aire]!.fire()
        try await waitUntil("AIRE live") { d.session(.aire).isLoggedIn }
        await settle()
        #expect(d.model.autoReconnect.budget.stop == .declined, "the decline stands")
        d.clock.advance(3600)
        d.model.considerAutomaticSignIn()
        await settle()
        #expect(d.backend(.calder).loginCalls.count == 1, "no automatic push after the decline")

        // Nor for another identity: AIRE charged, the account edited, AIRE
        // found live under the new one.
        let e = try ReconnectHarness(away: true, start: at(2026, 12, 1, 14, 0))
        defer { e.stop() }
        try await e.start()
        e.backend(.aire).enqueueLogin(.failure(LoginFailure(error: .loginTimedOut("watchdog"), duo: .unanswered)))
        try await e.drop(.aire)
        try await waitUntil("tried") { e.backend(.aire).loginCalls.count == 1 }
        try await e.waitForChain()
        e.model.username = "someone-else"
        await settle()
        e.clock.advance(60)
        e.schedulers[.aire]!.fire()
        try await waitUntil("live") { e.session(.aire).isLoggedIn }
        await settle()
        #expect(e.model.autoReconnect.budget.unansweredInARow == 1, "another identity's session takes nothing back")
    }

    @Test("A session that drops again within 5 minutes of an automatic sign-in counts a strike, and the next push waits")
    func quickRedropCountsAStrike() async throws {
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        try await h.start()
        try await h.drop(.aire)
        try await waitUntil("signed in again") { h.backend(.aire).loginCalls.count == 1 && h.session(.aire).isLoggedIn }
        await settle()
        #expect(h.model.autoReconnect.budget == PushBudget())
        h.clock.advance(120)
        try await h.drop(.aire)
        await settle()
        #expect(h.model.autoReconnect.budget.unansweredInARow == 1)
        #expect(h.backend(.aire).loginCalls.count == 1, "the next push waits for the budget")
    }

    @Test("A quick drop is still counted after a relaunch within 5 minutes of the automatic sign-in")
    func quickRedropSurvivesRelaunch() async throws {
        let root = try TemporaryProjectRoot()
        defer { root.remove() }
        // One strike earlier: the next push may go at 09:15.
        var state = AutoConnectState()
        state.budget.pushUnanswered(at: at(2026, 12, 1, 9, 0))
        let first = try ReconnectHarness(away: true, root: root, state: state, start: at(2026, 12, 1, 10, 0))
        try await first.start()
        try await first.drop(.aire)
        try await waitUntil("signed in again") { first.backend(.aire).loginCalls.count == 1 && first.session(.aire).isLoggedIn }
        try await waitUntil("its success saved") {
            AutoConnectStore(projectRoot: root.path).load().provisionalSuccesses["aire"] != nil
        }
        #expect(AutoConnectStore(projectRoot: root.path).load().budget == PushBudget())
        first.stop()
        // Two minutes later, after a relaunch, the session is gone.
        let second = try ReconnectHarness(
            away: true,
            root: root,
            state: AutoConnectStore(projectRoot: root.path).load(),
            start: at(2026, 12, 1, 10, 2),
            live: false
        )
        defer { second.stop() }
        try await second.start(expectLive: false)
        try await waitUntil("the quick drop counted") { second.model.autoReconnect.budget.unansweredInARow == 2 }
        #expect(second.backend(.aire).loginCalls.isEmpty, "the next push waits for the budget")
    }

    @Test("Asleep for 15 minutes while the old session is checked, before any helper: no strike on wake, and the sign-in goes ahead")
    func sleepDuringTheOldSessionCheck() async throws {
        let h = try ReconnectHarness(away: false, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        h.presence.value = true
        try await h.start()
        h.backend(.aire).holdMasterChecks(true)
        try await h.drop(.aire)
        try await waitUntil("checking the old session") { h.backend(.aire).heldMasterChecks == 1 }
        // Asleep, then awake: the app looks again.
        h.model.systemWillSleep()
        h.sleepMac(15 * 60)
        h.model.systemDidWake()
        h.model.considerAutomaticSignIn()
        await settle()
        #expect(h.model.autoReconnect.budget == PushBudget(), "no helper ran: no strike, nothing stopped")
        h.backend(.aire).releaseMasterChecks()
        try await waitUntil("signed in") { h.backend(.aire).loginCalls.count == 1 && h.session(.aire).isLoggedIn }
    }

    @Test("Clusters queued behind a push-free failure wait as long as it does, instead of repeating it at once")
    func notAttemptedTakeTheFailedWait() async throws {
        let h = try ReconnectHarness(away: true, start: at(2027, 6, 2, 3, 0), route: .rashJump)
        defer { h.stop() }
        try await h.start()
        try await h.drop(.aire)
        try await h.drop(.calder)
        h.backend(.aire).enqueueLogin(.failure(LoginFailure(error: .jumpHostFailed("rash refused"), duo: DuoPush.none)))
        h.clock.advance(5 * 3600)
        h.model.considerAutomaticSignIn()
        try await waitUntil("AIRE tried") { h.backend(.aire).loginCalls.count == 1 }
        try await h.waitForChain()
        #expect(h.backend(.calder).loginCalls.isEmpty)
        guard case .pending(let aireWait)? = h.model.autoReconnect.plan(of: .aire)?.stage else {
            Issue.record("AIRE is not waiting")
            return
        }
        #expect(aireWait > h.clock.now)
        #expect(h.model.autoReconnect.plan(of: .calder)?.stage == .pending(notBefore: aireWait))
        h.model.considerAutomaticSignIn()
        await settle()
        #expect(h.backend(.calder).loginCalls.isEmpty, "not at once")
    }

    @Test("A read that finds no saved password holds the cluster instead of reading again at once")
    func missingPasswordHolds() async throws {
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        try await h.start()
        // The existence check still says "saved"; every read finds nothing.
        h.credentials.setReadsFindNothing(true)
        let reads = h.credentials.reads.count
        try await h.drop(.aire)
        try await waitUntil("one read") { h.credentials.reads.count > reads }
        try await waitUntil("held") { h.model.reconnectNext(for: .aire) == .waiting(.passwordMissing) }
        let afterFirst = h.credentials.reads.count
        for _ in 0..<3 {
            h.clock.advance(600)
            h.model.considerAutomaticSignIn()
            await settle()
        }
        #expect(h.credentials.reads.count == afterFirst, "no read again by itself")
        #expect(h.backend(.aire).loginCalls.isEmpty)
        #expect(h.model.reconnectNext(for: .aire) == .waiting(.passwordMissing))
    }

    @Test("A clock change posted off the main thread is handled on it, and quiet hours move with the clock")
    func clockChangeOffMainThread() async throws {
        // A date no real timer reaches during the test: only the
        // notification can make the model look again.
        let h = try ReconnectHarness(away: true, start: at(2027, 6, 2, 3, 0))
        defer { h.stop() }
        try await h.start()
        try await h.drop(.calder)
        #expect(h.backend(.calder).loginCalls.isEmpty, "quiet hours")
        h.clock.advance(5 * 3600)
        await Task.detached {
            NotificationCenter.default.post(name: .NSSystemClockDidChange, object: nil)
        }.value
        try await waitUntil("signed in once the clock says quiet hours are over") { h.backend(.calder).loginCalls.count == 1 }
    }

    @Test("While away: a drop in quiet hours waits until they end, and the notification says when")
    func awayQuietHours() async throws {
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 2, 3, 0))
        defer { h.stop() }
        try await h.start()
        try await h.drop(.calder)
        await settle()
        #expect(h.backend(.calder).loginCalls.isEmpty)
        #expect(h.model.reconnectNext(for: .calder) == .quietHoursUntil(at(2026, 12, 2, 8, 0)))
        // Visible without the window: the menu bar's line says it too.
        #expect(MenuBarDigest(model: h.model).awaySignIn?.text == "Away sign-in: Calder signs in again at 08:00 (quiet hours)")
        try await waitUntil("drop notification") { h.poster.posted.contains { $0.title == "Calder session dropped" } }
        let note = try #require(h.poster.posted.last { $0.title == "Calder session dropped" })
        #expect(note.body.hasPrefix("Signs in again at "))
        #expect(note.body.hasSuffix("(quiet hours)."))
        h.clock.advance(5 * 3600 + 1)
        h.model.considerAutomaticSignIn()
        try await waitUntil("signed in at 08:00") { h.backend(.calder).loginCalls.count == 1 && h.session(.calder).isLoggedIn }
    }

    @Test("While away: one unanswered push holds every cluster back for 15 minutes; then both go")
    func unansweredSpacing() async throws {
        let start = at(2026, 12, 1, 10, 0)
        let h = try ReconnectHarness(away: true, start: start)
        defer { h.stop() }
        try await h.start()
        h.backend(.aire).holdLogins(true)
        h.backend(.aire).enqueueLogin(.failure(LoginFailure(error: .duoNotApproved("not approved"), duo: .unanswered)))
        try await h.drop(.aire)
        try await waitUntil("AIRE pushing") { h.backend(.aire).loginCalls.count == 1 }
        // Calder drops while AIRE's push waits for an answer.
        try await h.drop(.calder)
        h.clock.advance(180)
        h.backend(.aire).releaseLogins()
        try await h.waitForChain()
        #expect(h.backend(.calder).loginCalls.isEmpty, "Calder must not push right after AIRE's went unanswered")
        let next = start.addingTimeInterval(180 + 15 * 60)
        #expect(h.model.reconnectNext(for: .calder) == .nextTry(next, .pushUnanswered))
        #expect(h.model.reconnectNext(for: .aire) == .nextTry(next, .pushUnanswered))
        h.clock.advance(10 * 60)
        h.model.considerAutomaticSignIn()
        await settle()
        #expect(h.backend(.calder).loginCalls.isEmpty)
        #expect(h.backend(.aire).loginCalls.count == 1)
        h.clock.advance(5 * 60)
        h.model.considerAutomaticSignIn()
        try await waitUntil("both signed in") { h.session(.aire).isLoggedIn && h.session(.calder).isLoggedIn }
        #expect(h.backend(.aire).loginCalls.count == 2)
        #expect(h.backend(.calder).loginCalls.count == 1)
        #expect(h.model.autoReconnect.budget == PushBudget(), "an approved push that got a session resets the count")
    }

    @Test("While away: a declined push stops every cluster until the user signs one in")
    func declinedStops() async throws {
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        try await h.start()
        h.backend(.aire).enqueueLogin(.failure(LoginFailure(error: .duoNotApproved("declined"), duo: .declined)))
        try await h.drop(.aire)
        try await h.waitForChain()
        try await h.drop(.calder)
        h.clock.advance(6 * 3600)
        h.model.considerAutomaticSignIn()
        await settle()
        #expect(h.backend(.calder).loginCalls.isEmpty)
        #expect(h.backend(.aire).loginCalls.count == 1)
        #expect(h.model.reconnectNext(for: .aire) == .waiting(.pushDeclined))
        #expect(h.model.reconnectNext(for: .calder) == .waiting(.pushDeclined))
        // The user connects Calder: the budget starts over and AIRE follows.
        h.model.connect(.calder)
        try await waitUntil("both signed in") { h.session(.aire).isLoggedIn && h.session(.calder).isLoggedIn }
        #expect(h.backend(.aire).loginCalls.count == 2)
    }

    @Test("Every successful sign-in runs a sharing pass at once, so ssh aire works again without waiting")
    func sharingAfterSignIn() async throws {
        let h = try ReconnectHarness(away: false, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        try await h.start()
        try await waitUntil("startup pass") { h.sharing.passCount > 0 }
        try await Task.sleep(for: .milliseconds(600))
        let before = h.sharing.passCount
        // A confirmed Reconnect keeps the same identity: isLoggedIn and
        // activeConnection do not change, so none of the debounced triggers
        // fire and the 30 s timer is far off. A pass now can only come from
        // the sign-in itself.
        h.model.reconnect([.aire])
        try await waitUntil("reconnected") { h.backend(.aire).loginCalls.count == 1 && !h.session(.aire).isLoggingIn }
        try await waitUntil("a sharing pass right after the sign-in", timeout: .seconds(2)) { h.sharing.passCount > before }
        #expect(h.sharing.lastMasters.contains { $0.name == "aire" })
    }

    @Test("A drop keeps the cluster's master in the sharing pass (it may still answer); a sign-out takes it out at once")
    func sharingKeepsDroppedMaster() async throws {
        let h = try ReconnectHarness(away: false, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        try await h.start()
        try await waitUntil("startup pass lists AIRE") { h.sharing.lastMasters.contains { $0.name == "aire" } }
        let socket = try #require(h.sharing.lastMasters.first { $0.name == "aire" }?.socketPath)
        // Past the 400 ms debounce: the next pass is the drop's.
        try await Task.sleep(for: .milliseconds(600))
        let before = h.sharing.passCount
        try await h.drop(.aire)
        #expect(!h.session(.aire).isLoggedIn)
        #expect(h.backend(.aire).loginCalls.isEmpty, "nobody at the Mac: nothing signs in")
        try await waitUntil("a sharing pass after the drop") { h.sharing.passCount > before }
        #expect(
            h.sharing.lastMasters.first { $0.name == "aire" }?.socketPath == socket,
            "the identity that dropped is still offered: its links stay while its master answers"
        )
        #expect(h.sharing.lastMasters.contains { $0.name == "calder" })
        // Signing out is the user's own: its links go with the next pass,
        // which runs at once, not with the 30 s timer.
        let beforeSignOut = h.sharing.passCount
        h.model.disconnect(.aire)
        try await waitUntil("a sharing pass without AIRE", timeout: .seconds(3)) {
            h.sharing.passCount > beforeSignOut && !h.sharing.lastMasters.contains { $0.name == "aire" }
        }
        #expect(h.sharing.lastMasters.contains { $0.name == "calder" })
    }

    @Test("Switching a cluster off takes its master out of the sharing pass at once, dropped or live")
    func sharingDropsDisabledCluster() async throws {
        let h = try ReconnectHarness(away: false, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        try await h.start()
        try await h.drop(.aire)
        try await waitUntil("AIRE offered after its drop") { h.sharing.lastMasters.contains { $0.name == "aire" } && !h.session(.aire).isLoggedIn }
        try await Task.sleep(for: .milliseconds(600))
        let before = h.sharing.passCount
        h.session(.aire).isEnabled = false
        try await waitUntil("a sharing pass without AIRE", timeout: .seconds(3)) {
            h.sharing.passCount > before && !h.sharing.lastMasters.contains { $0.name == "aire" }
        }
    }

    @Test("Before the Mac sleeps, the trend points waiting in memory are written")
    func historyWrittenBeforeSleep() async throws {
        let h = try ReconnectHarness(away: false, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        try await h.start()
        let log = h.root.clusterDirectory(.aire).appendingPathComponent("snapshot_history.jsonl").path
        h.session(.aire).flushCacheWrites()
        #expect(!FileManager.default.fileExists(atPath: log), "the startup probe's point waits")
        h.model.systemWillSleep()
        h.session(.aire).flushCacheWrites()
        #expect(FileManager.default.fileExists(atPath: log))
        h.model.systemDidWake()
    }

    @Test("Signing in while away keeps sharing on: on with the mode, and locked on meanwhile")
    func sharingLocked() throws {
        let h = try ReconnectHarness(away: false, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        h.model.shareSessions = false
        h.model.reconnectWhileAway = true
        #expect(h.model.isAwayModeOn)
        #expect(h.model.shareSessions, "turning the mode on turns sharing on")
        h.model.shareSessions = false
        #expect(h.model.shareSessions, "sharing cannot be switched off while the mode is on")
        h.model.reconnectWhileAway = false
        #expect(h.model.shareSessions)
        h.model.shareSessions = false
        #expect(!h.model.shareSessions)
        // The sub-option means nothing with "Sign in again after a drop" off.
        h.model.reconnectAutomatically = false
        h.model.reconnectWhileAway = true
        #expect(!h.model.isAwayModeOn)
        #expect(!h.model.shareSessions)
        h.model.reconnectAutomatically = true
        #expect(h.model.shareSessions)
    }

    @Test("Relaunch: clusters left signed in, with no session at launch, count as drops and sign in again")
    func relaunchDrop() async throws {
        let root = try TemporaryProjectRoot()
        defer { root.remove() }
        let first = try ReconnectHarness(away: true, root: root, start: at(2026, 12, 1, 10, 0))
        try await first.start()
        try await waitUntil("intents written") { AutoConnectStore(projectRoot: root.path).load().intents.count == 2 }
        first.stop()

        let second = try ReconnectHarness(
            away: true,
            root: root,
            state: AutoConnectStore(projectRoot: root.path).load(),
            start: at(2026, 12, 1, 11, 0),
            live: false
        )
        defer { second.stop() }
        try await second.start(expectLive: false)
        try await waitUntil("both signed in again") {
            second.backend(.aire).loginCalls.count == 1 && second.backend(.calder).loginCalls.count == 1
        }
        try await waitUntil("relaunch drop notification") {
            second.poster.posted.contains { $0.subtitle == "The SSH session ended while the app was not running" }
        }
    }

    @Test("Asleep or in a dark wake nothing automatic starts; the full wake lets it go")
    func sleepAndDarkWake() async throws {
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        try await h.start()
        h.model.systemWillSleep()
        // A network change in a dark wake: the session drops, nothing pushes.
        try await h.drop(.aire)
        await settle()
        #expect(h.backend(.aire).loginCalls.isEmpty)
        #expect(h.model.reconnectNext(for: .aire) == .whenAwake)
        h.model.systemDidWake()
        try await waitUntil("signed in after the full wake") { h.backend(.aire).loginCalls.count == 1 }
    }

    @Test("An automatic attempt the Mac slept through before any Duo prompt is interrupted, not a strike")
    func sleepInterruptsAttempt() async throws {
        // (what the helper reported, whether the app saw a Duo prompt, strikes)
        for (duo, prompted, strikes) in [(DuoPush.unproven, false, 0), (.unanswered, false, 1), (.unanswered, true, 1),
                                         // An unknown exit status after a push: still a push.
                                         (.unproven, true, 1)] {
            let h = try ReconnectHarness(away: true, start: at(2026, 12, 1, 10, 0))
            defer { h.stop() }
            try await h.start()
            h.backend(.aire).setPromptsDuo(prompted)
            h.backend(.aire).holdLogins(true)
            try await h.drop(.aire)
            try await waitUntil("pushing") { h.backend(.aire).loginCalls.count == 1 }
            h.model.systemWillSleep()
            h.backend(.aire).enqueueLogin(.failure(LoginFailure(error: .loginTimedOut("given up"), duo: duo)))
            h.backend(.aire).releaseLogins()
            try await h.waitForChain()
            h.model.systemDidWake()
            #expect(h.model.autoReconnect.budget.unansweredInARow == strikes, "\(duo), prompt seen: \(prompted)")
        }
    }

    @Test("The push budget is kept per user: a launch from another checkout finds the same strikes")
    func budgetIsPerUser() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("hpc-user-state-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 1, 10, 0), appStateDirectory: folder)
        h.backend(.aire).enqueueLogin(.failure(LoginFailure(error: .loginTimedOut("no answer"), duo: .unanswered)))
        try await h.start()
        try await h.drop(.aire)
        try await waitUntil("tried") { h.backend(.aire).loginCalls.count == 1 }
        try await h.waitForChain()
        try await waitUntil("saved per user") { AutoConnectStore(userDirectory: folder).load().budget.unansweredInARow == 1 }
        #expect(AutoConnectStore(userDirectory: folder).load().intents.isEmpty)
        h.stop()
        // Another checkout, with no record of its own.
        let other = try TemporaryProjectRoot()
        defer { other.remove() }
        let loaded = AutoConnectStore.merged(
            root: AutoConnectStore(projectRoot: other.path).load(),
            user: AutoConnectStore(userDirectory: folder).load()
        )
        #expect(loaded.budget.unansweredInARow == 1)
    }

    @Test("A Keychain prompt the user denied is not shown again by itself after a relaunch either")
    func deniedKeychainSurvivesRelaunch() async throws {
        let root = try TemporaryProjectRoot()
        defer { root.remove() }
        let first = try ReconnectHarness(away: true, root: root, start: at(2026, 12, 1, 10, 0))
        try await first.start()
        first.presence.value = true
        first.credentials.failInteractiveReads(with: .accessDenied(errSecUserCanceled))
        try await first.drop(.aire)
        try await waitUntil("held after the deny") { first.model.reconnectNext(for: .aire) == .waiting(.keychain) }
        try await waitUntil("saved") { AutoConnectStore(projectRoot: root.path).load().keychainDenied }
        first.stop()

        let second = try ReconnectHarness(
            away: true,
            root: root,
            state: AutoConnectStore(projectRoot: root.path).load(),
            start: at(2026, 12, 1, 11, 0),
            live: false
        )
        defer { second.stop() }
        // As after a real deny, reading without a prompt needs the user too.
        second.credentials.failNonInteractiveReads(with: .needsUser)
        second.presence.value = true
        try await second.start(expectLive: false)
        await settle()
        try await waitUntil("a drop at launch") { second.model.lastDrops[.aire] != nil }
        await settle()
        #expect(second.backend(.aire).loginCalls.isEmpty)
        #expect(!second.credentials.promptAllowed.contains(true), "no read that could show the prompt again")
        #expect(second.model.reconnectNext(for: .aire) == .waiting(.keychain))
    }

    @Test("Clusters left signed in before another build ran here (a rollback) count as no drop")
    func staleIntentsAfterRollback() async throws {
        let root = try TemporaryProjectRoot()
        defer { root.remove() }
        let first = try ReconnectHarness(away: true, root: root, start: at(2026, 12, 1, 10, 0))
        try await first.start()
        try await waitUntil("intents written") { AutoConnectStore(projectRoot: root.path).load().intents.count == 2 }
        first.stop()
        var state = AutoConnectStore(projectRoot: root.path).load()
        #expect(state.lastRunAt != nil, "this build's heartbeat")
        // An older build ran here since this one last did: it refreshed, and
        // only the app writes a cluster's history log.
        state.lastRunAt = Date().addingTimeInterval(-3600)
        try AutoConnectStore(projectRoot: root.path).save(state)
        let history = root.clusterDirectory(.aire).appendingPathComponent("snapshot_history.jsonl").path
        #expect(FileManager.default.fileExists(atPath: history))
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: history)

        let second = try ReconnectHarness(
            away: true,
            root: root,
            state: AutoConnectStore(projectRoot: root.path).load(),
            start: at(2026, 12, 1, 11, 0),
            live: false
        )
        defer { second.stop() }
        try await second.start(expectLive: false)
        await settle()
        #expect(second.model.lastDrops.isEmpty, "no drop counted at launch")
        #expect(second.backend(.aire).loginCalls.isEmpty)
        #expect(second.backend(.calder).loginCalls.isEmpty)
    }

    @Test("Relaunch: no drop for a cluster the user disconnected, or with signing in while away off")
    func relaunchNoDrop() async throws {
        let root = try TemporaryProjectRoot()
        defer { root.remove() }
        let first = try ReconnectHarness(away: true, root: root, start: at(2026, 12, 1, 10, 0))
        try await first.start()
        first.model.disconnect(.aire)
        try await waitUntil("AIRE's intent gone, Calder's kept") {
            let intents = AutoConnectStore(projectRoot: root.path).load().intents
            return intents["aire"] == nil && intents["calder"] != nil
        }
        try await waitUntil("signed out") { !first.session(.aire).isLoggedIn && !first.session(.aire).isLoggingIn }
        first.stop()

        let second = try ReconnectHarness(
            away: true, root: root, state: AutoConnectStore(projectRoot: root.path).load(),
            start: at(2026, 12, 1, 11, 0), live: false
        )
        try await second.start(expectLive: false)
        try await waitUntil("Calder signed in again") { second.backend(.calder).loginCalls.count == 1 }
        await settle()
        #expect(second.backend(.aire).loginCalls.isEmpty)
        #expect(second.model.lastDrops[.aire] == nil)
        second.stop()

        let third = try ReconnectHarness(
            away: false, root: root, state: AutoConnectStore(projectRoot: root.path).load(),
            start: at(2026, 12, 1, 12, 0), live: false
        )
        defer { third.stop() }
        third.presence.value = true
        try await third.start(expectLive: false)
        await settle()
        #expect(third.model.lastDrops.isEmpty, "the relaunch rule belongs to the away mode")
        #expect(third.backend(.calder).loginCalls.isEmpty)
    }

    @Test("A record with intents but no run heartbeat (an older build wrote it) counts no drop at launch")
    func intentsWithoutHeartbeat() async throws {
        let root = try TemporaryProjectRoot()
        defer { root.remove() }
        let first = try ReconnectHarness(away: true, root: root, start: at(2026, 12, 1, 10, 0))
        try await first.start()
        try await waitUntil("intents written") { AutoConnectStore(projectRoot: root.path).load().intents.count == 2 }
        first.stop()
        // As a build from before the heartbeat writes it.
        var state = AutoConnectStore(projectRoot: root.path).load()
        state.lastRunAt = nil
        let second = try ReconnectHarness(away: true, root: root, state: state, start: at(2026, 12, 1, 11, 0), live: false)
        defer { second.stop() }
        try await second.start(expectLive: false)
        await settle()
        #expect(second.model.lastDrops.isEmpty, "no drop counted at launch")
        #expect(second.backend(.aire).loginCalls.isEmpty && second.backend(.calder).loginCalls.isEmpty)
        try await waitUntil("the stale intents gone from the record, the heartbeat written") {
            let saved = AutoConnectStore(projectRoot: root.path).load()
            return saved.intents.isEmpty && saved.lastRunAt != nil
        }
    }

    @Test("Relaunch: a route changed since then means no drop")
    func relaunchOtherRoute() async throws {
        let root = try TemporaryProjectRoot()
        defer { root.remove() }
        var state = AutoConnectState()
        state.intents["aire"] = .init(route: .rashJump, username: testUsername, signedInAt: at(2026, 12, 1, 9, 0), droppedAt: nil)
        state.intents["calder"] = .init(route: .directVPN, username: "someone-else", signedInAt: at(2026, 12, 1, 9, 0), droppedAt: nil)
        // Trusted (this build's heartbeat): the route alone rules it out.
        state.lastRunAt = Date()
        let h = try ReconnectHarness(away: true, root: root, state: state, start: at(2026, 12, 1, 10, 0), route: .directVPN, live: false)
        defer { h.stop() }
        try await h.start(expectLive: false)
        await settle()
        #expect(h.model.lastDrops.isEmpty)
        #expect(h.backend(.aire).loginCalls.isEmpty && h.backend(.calder).loginCalls.isEmpty)
    }

    @Test("The push budget survives a relaunch")
    func budgetPersists() async throws {
        let root = try TemporaryProjectRoot()
        defer { root.remove() }
        let start = at(2026, 12, 1, 10, 0)
        let first = try ReconnectHarness(away: true, root: root, start: start)
        try await first.start()
        first.backend(.aire).enqueueLogin(.failure(LoginFailure(error: .duoNotApproved("not approved"), duo: .unanswered)))
        try await first.drop(.aire)
        try await first.waitForChain()
        #expect(first.model.autoReconnect.budget.unansweredInARow == 1)
        first.stop()
        #expect(AutoConnectStore(projectRoot: root.path).load().budget.unansweredInARow == 1)

        let second = try ReconnectHarness(
            away: true, root: root, state: AutoConnectStore(projectRoot: root.path).load(),
            start: start.addingTimeInterval(5 * 60), live: false
        )
        defer { second.stop() }
        try await second.start(expectLive: false)
        try await waitUntil("relaunch drops") { second.model.lastDrops.count == 2 }
        await settle()
        #expect(second.backend(.aire).loginCalls.isEmpty, "a relaunch does not refill the budget")
        // AIRE's drop was seen (and announced) by the first run: it keeps its
        // time, and is not announced again as one found at launch.
        #expect(second.model.lastDrops[.aire]?.at == start)
        #expect(second.model.lastDrops[.aire]?.whileAppClosed == false)
        try await waitUntil("Calder's launch drop announced") { second.poster.posted.contains { $0.title == "Calder session dropped" } }
        #expect(!second.poster.posted.contains { $0.title == "AIRE session dropped" })
        // Calder's was found at launch: its time is written down, so the
        // day-long limit counts from it at the next launch too.
        #expect(AutoConnectStore(projectRoot: root.path).load().intents["calder"]?.droppedAt == start.addingTimeInterval(5 * 60))
        second.clock.advance(11 * 60)
        second.model.considerAutomaticSignIn()
        try await waitUntil("signed in once the wait is over") { second.backend(.aire).loginCalls.count == 1 }
    }

    @Test("While away a Keychain read never shows a prompt; one that needs the user waits for them and sends nothing")
    func keychainNeedsUser() async throws {
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        try await h.start()
        h.credentials.failNonInteractiveReads(with: .needsUser)
        try await h.drop(.aire)
        try await waitUntil("waiting for Keychain access") { h.model.reconnectNext(for: .aire) == .waiting(.keychain) }
        #expect(h.backend(.aire).loginCalls.isEmpty)
        #expect(h.credentials.promptAllowed.last == false)
        #expect(h.model.autoReconnect.budget == PushBudget())
        h.presence.value = true
        h.model.considerAutomaticSignIn()
        try await waitUntil("signed in with the user there") { h.backend(.aire).loginCalls.count == 1 }
        // That read could ask (a silent check of whether it would still need
        // to follows it).
        #expect(h.credentials.promptAllowed.contains(true))
    }

    @Test("A password a late read found is used by the next automatic sign-in: 'Allow' never prompts twice")
    func latePasswordReused() async throws {
        let h = try ReconnectHarness(away: false, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        h.model.keychainTimeouts = (attended: 0.3, unattended: 0.3)
        try await h.start()
        h.presence.value = true
        h.credentials.holdReads()
        try await h.drop(.aire)
        try await waitUntil("the read gave up waiting") { h.model.keychainNeedsUser }
        #expect(h.backend(.aire).loginCalls.isEmpty)
        // The user answers the prompt late, with "Allow".
        h.credentials.releaseReads()
        try await waitUntil("signed in with what the late read found") { h.backend(.aire).loginCalls.count == 1 }
        #expect(h.backend(.aire).loginCalls.first?.password == ReconnectHarness.saved)
        #expect(h.credentials.promptAllowed.filter { $0 }.count == 1, "no second read that could prompt")
    }

    /// A late read's password, held: the read gave up waiting, the user
    /// then answered with "Allow", and nobody is at the Mac to sign in.
    private func holdingALatePassword(away: Bool = false) async throws -> ReconnectHarness {
        let h = try ReconnectHarness(away: away, start: at(2026, 12, 1, 10, 0))
        h.model.keychainTimeouts = (attended: 0.3, unattended: 0.3)
        try await h.start()
        h.presence.value = true
        h.credentials.holdReads()
        try await h.drop(.aire)
        try await waitUntil("the read gave up waiting") { h.model.keychainNeedsUser }
        h.presence.value = false
        h.credentials.releaseReads()
        try await waitUntil("held") { h.model.holdsLatePassword }
        return h
    }

    @Test("A late read's password is dropped by its own 2-minute timer, when a password is forgotten, at a sign-in and at quit")
    func latePasswordDropped() async throws {
        do {
            let h = try await holdingALatePassword()
            defer { h.stop() }
            let dropsAt = try #require(h.model.latePasswordDropsAt)
            #expect(abs(dropsAt.timeIntervalSinceNow - AppModel.latePasswordLifetime) < 5, "a timer of its own, 2 minutes")
            #expect(h.backend(.aire).loginCalls.isEmpty)
        }
        do {
            let h = try await holdingALatePassword()
            defer { h.stop() }
            h.model.forgetSavedPassword()
            #expect(!h.model.holdsLatePassword)
            #expect(h.model.latePasswordDropsAt == nil)
        }
        do {
            let h = try await holdingALatePassword()
            defer { h.stop() }
            // The user's own sign-in, typed.
            h.model.password = "typed"
            h.model.signIn([.calder])
            try await waitUntil("signed in") { h.backend(.calder).loginCalls.count == 1 }
            #expect(!h.model.holdsLatePassword)
        }
        do {
            let h = try await holdingALatePassword()
            h.stop()
            #expect(!h.model.holdsLatePassword, "gone at quit")
        }
    }

    @Test("A late read that returns after the user signed in with a new password keeps nothing: the old password is never sent")
    func lateReadAfterANewPassword() async throws {
        let h = try ReconnectHarness(away: false, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        h.model.keychainTimeouts = (attended: 0.3, unattended: 0.3)
        try await h.start()
        h.presence.value = true
        h.credentials.holdReads()
        try await h.drop(.aire)
        try await waitUntil("the read gave up waiting") { h.model.keychainNeedsUser }
        // Nobody signs in by themselves meanwhile; the user signs Calder in
        // with a new password (its save waits behind the read).
        h.presence.value = false
        h.model.password = "new-password"
        h.model.signIn([.calder])
        try await waitUntil("signed in with the new one") { h.backend(.calder).loginCalls.count == 1 && h.session(.calder).isLoggedIn }
        // Now the prompt is answered: the read finds the old one.
        h.credentials.releaseReads()
        try await waitUntil("the late read came back") { !h.model.keychainNeedsUser }
        await settle()
        #expect(!h.model.holdsLatePassword, "what may be the old password is not kept")
        #expect(h.backend(.aire).loginCalls.isEmpty)
    }

    @Test("A Keychain prompt nobody answers never holds up a sign-in the user starts")
    func keychainPromptNeverBlocks() async throws {
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        h.model.keychainTimeouts = (attended: 0.3, unattended: 0.3)
        try await h.start()
        h.credentials.holdReads()
        try await h.drop(.aire)
        try await waitUntil("gave up on the read") { h.model.reconnectNext(for: .aire) == .waiting(.keychain) }
        h.model.password = "typed"
        h.model.signIn([.aire])
        try await waitUntil("the typed sign-in ran") { h.backend(.aire).loginCalls.count == 1 }
        #expect(h.backend(.aire).loginCalls.first?.password == "typed")
        h.credentials.releaseReads()
        try await waitUntil("the late read cleared the flag") { !h.model.keychainNeedsUser }
    }

    @Test("Cancelling a queued automatic sign-in stops automatic sign-in, even when the one ahead of it then succeeds")
    func cancelQueued() async throws {
        let h = try ReconnectHarness(away: false, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        try await h.start()
        try await h.drop(.aire)
        try await h.drop(.calder)
        h.backend(.aire).holdLogins(true)
        h.presence.value = true
        h.model.considerAutomaticSignIn()
        try await waitUntil("both queued") { h.backend(.aire).loginCalls.count == 1 && h.session(.calder).isLoginQueued }
        h.session(.calder).cancelLogin()
        h.backend(.aire).releaseLogins()
        try await h.waitForChain()
        h.clock.advance(3600)
        h.model.considerAutomaticSignIn()
        await settle()
        #expect(h.backend(.calder).loginCalls.isEmpty)
        #expect(h.model.reconnectNext(for: .calder) == .waiting(.cancelled))
    }
}

/// The drop is published only once the session reads as signed out.
/// Before this change (3bcda58 up to and including 0936e3b) `droppedAt` was
/// set while `isLoggedIn` was still true, so the coordinator — which reacts
/// inside that assignment — took the cluster for one that had come back and
/// forgot it: "Sign in again after a drop" never fired.
@MainActor
@Suite("Drop ordering")
struct DropOrderingTests {
    @Test("droppedAt observers see the session already signed out, for a vanished master and for three failures")
    func droppedAfterSignedOut() async throws {
        for failure in [missingMaster, MonitorError.processFailed("Command failed with exit 255: snapshot collection")] {
            let harness = try SessionHarness()
            try await harness.startAndSettle()
            #expect(harness.session.isLoggedIn)
            var seenLoggedIn: [Bool] = []
            let session = harness.session
            let observer = session.$droppedAt
                .dropFirst()
                .compactMap { $0 }
                .sink { _ in
                    MainActor.assumeIsolated {
                        seenLoggedIn.append(session.isLoggedIn)
                    }
                }
            harness.backend.setFallback(.failure(failure))
            for _ in 0..<3 where session.isLoggedIn {
                try await harness.tick()
            }
            observer.cancel()
            #expect(seenLoggedIn == [false], "\(failure): droppedAt was published while the session still read as live")
        }
    }
}

@MainActor
@Suite("Automatic sign-in that cannot start")
struct AutoReconnectCannotStartTests {
    @Test("A sign-in that cannot even be queued (no jump host on the rash route) waits 150 s instead of looping")
    func noBusyLoop() async throws {
        // Outside the default quiet hours, so the attempt really starts.
        let start = at(2026, 12, 1, 10, 0)
        let h = try ReconnectHarness(away: true, start: start, route: .rashJump)
        defer { h.stop() }
        h.model.jumpHostname = ""
        try await h.start()
        try await h.drop(.aire)
        try await Task.sleep(for: .milliseconds(300))
        await settle()
        #expect(h.backend(.aire).loginCalls.isEmpty)
        #expect(h.backend(.aire).masterChecks == 1, "one look at the old master, then a pause — not a loop")
        #expect(h.model.autoReconnect.state(of: .aire) == .pending(attempts: 0, notBefore: start.addingTimeInterval(150)))
    }
}

@MainActor
@Suite("Automatic sign-in: review regressions", .serialized)
struct AutoReconnectReviewTests {
    @Test("While away with someone at the Mac, a Keychain prompt they deny is not shown again by itself")
    func keychainDenyHolds() async throws {
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        try await h.start()
        h.presence.value = true
        h.credentials.failInteractiveReads(with: .accessDenied(errSecUserCanceled))
        try await h.drop(.aire)
        try await waitUntil("held") { h.model.reconnectNext(for: .aire) == .waiting(.keychain) }
        let reads = h.credentials.promptAllowed.count
        for _ in 0..<3 {
            h.clock.advance(700)
            h.model.considerAutomaticSignIn()
            await settle()
        }
        #expect(h.credentials.promptAllowed.count == reads, "no second prompt")
        #expect(h.backend(.aire).loginCalls.isEmpty)
        #expect(h.model.autoReconnect.state(of: .aire) == .suspended)
        // The user signs in themselves (allowing access): it goes.
        h.credentials.failInteractiveReads(with: nil)
        h.model.connect(.aire)
        try await waitUntil("signed in") { h.session(.aire).isLoggedIn && h.backend(.aire).loginCalls.count == 1 }
    }

    @Test("Quitting while an automatic sign-in waits on Duo, with another queued, is one strike, not a cancel")
    func quitIsNotACancel() async throws {
        let root = try TemporaryProjectRoot()
        defer { root.remove() }
        let h = try ReconnectHarness(away: true, root: root, start: at(2026, 12, 2, 3, 0))
        try await h.start()
        try await h.drop(.aire)
        try await h.drop(.calder)
        h.backend(.aire).holdLogins(true)
        h.clock.advance(5 * 3600)
        h.model.considerAutomaticSignIn()
        try await waitUntil("AIRE pushing, Calder queued") {
            h.backend(.aire).loginCalls.count == 1 && h.session(.calder).isLoginQueued
        }
        #expect(AutoConnectStore(projectRoot: root.path).load().automaticSignInSince != nil, "recorded before the helper could push")
        h.stop()
        let saved = AutoConnectStore(projectRoot: root.path).load()
        #expect(saved.budget.stop == nil)
        #expect(saved.budget.unansweredInARow == 1)
        #expect(saved.automaticSignInSince == nil)
    }

    @Test("A plan ends with the identity it dropped under: account, host or jump host edits, before or after the drop, sign nothing in")
    func identityEdits() async throws {
        // After the drop (quiet hours keep it waiting): the account.
        do {
            let h = try ReconnectHarness(away: true, start: at(2026, 12, 2, 3, 0))
            defer { h.stop() }
            try await h.start()
            try await h.drop(.aire)
            #expect(h.model.autoReconnect.plan(of: .aire) != nil, "precondition: a plan")
            h.model.username = "someone-else"
            await settle()
            let reads = h.credentials.reads.count
            h.clock.advance(5 * 3600)
            h.model.considerAutomaticSignIn()
            await settle()
            #expect(h.backend(.aire).loginCalls.isEmpty)
            #expect(h.credentials.reads.count == reads, "no password read for it")
            #expect(h.model.autoReconnect.plan(of: .aire) == nil)
            #expect(h.model.reconnectNext(for: .aire) == .signInToContinue)
        }
        // Before the drop, while still live: the cluster's host.
        do {
            let h = try ReconnectHarness(away: true, start: at(2026, 12, 2, 10, 0))
            defer { h.stop() }
            try await h.start()
            h.session(.aire).hostname = "login2.aire.example"
            await settle()
            try await h.drop(.aire)
            await settle()
            #expect(h.model.lastDrops[.aire] != nil, "precondition: it dropped")
            #expect(h.backend(.aire).loginCalls.isEmpty)
            #expect(h.model.autoReconnect.plan(of: .aire) == nil)
        }
        // The jump host, on the rash route.
        do {
            let h = try ReconnectHarness(away: true, start: at(2026, 12, 2, 3, 0), route: .rashJump)
            defer { h.stop() }
            try await h.start()
            try await h.drop(.calder)
            #expect(h.model.autoReconnect.plan(of: .calder) != nil, "precondition: a plan")
            h.model.jumpHostname = "jump.example"
            await settle()
            h.clock.advance(5 * 3600)
            h.model.considerAutomaticSignIn()
            await settle()
            #expect(h.backend(.calder).loginCalls.isEmpty)
            #expect(h.model.autoReconnect.plan(of: .calder) == nil)
        }
        // Nothing edited: signed in as usual.
        do {
            let h = try ReconnectHarness(away: true, start: at(2026, 12, 2, 3, 0))
            defer { h.stop() }
            try await h.start()
            try await h.drop(.aire)
            h.clock.advance(5 * 3600)
            h.model.considerAutomaticSignIn()
            try await waitUntil("signed in") { h.backend(.aire).loginCalls.count == 1 }
        }
    }

    @Test("At the Mac, a crash or a quit during an automatic sign-in stops everything, as an unanswered push does there")
    func presentLostAttemptsStop() async throws {
        var state = AutoConnectState()
        state.automaticSignInSince = at(2026, 12, 1, 9, 50)
        let h = try ReconnectHarness(away: false, state: state, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        #expect(h.model.autoReconnect.budget.unansweredInARow == 1)
        #expect(h.model.autoReconnect.budget.stop == .unanswered)

        let root = try TemporaryProjectRoot()
        defer { root.remove() }
        let g = try ReconnectHarness(away: false, root: root, start: at(2026, 12, 1, 10, 0))
        try await g.start()
        g.presence.value = true
        g.backend(.aire).holdLogins(true)
        try await g.drop(.aire)
        try await waitUntil("AIRE pushing") { g.backend(.aire).loginCalls.count == 1 }
        g.stop()
        let saved = AutoConnectStore(projectRoot: root.path).load()
        #expect(saved.budget.unansweredInARow == 1)
        #expect(saved.budget.stop == .unanswered)
    }

    @Test("An automatic sign-in still recorded as running at launch (a crash) counts as one strike")
    func crashCountsAStrike() async throws {
        var state = AutoConnectState()
        let crashed = at(2026, 12, 1, 9, 50)
        state.automaticSignInSince = crashed
        let h = try ReconnectHarness(away: true, state: state, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        #expect(h.model.autoReconnect.budget.unansweredInARow == 1)
        #expect(h.model.autoReconnect.budget.nextPushNotBefore == crashed.addingTimeInterval(15 * 60))
        try await h.start()
        try await waitUntil("marker cleared on disk") {
            let saved = AutoConnectStore(projectRoot: h.root.path).load()
            return saved.automaticSignInSince == nil && saved.budget.unansweredInARow == 1
        }
    }

    @Test("A Renew all that stops at the first cluster's push signs the rest out without a drop, and nothing pushes on its own")
    func renewalStoppedEarly() async throws {
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 1, 22, 0), route: .rashJump)
        defer { h.stop() }
        try await h.start()
        h.backend(.aire).enqueueLogin(.failure(LoginFailure(error: .duoNotApproved("declined"), duo: .declined)))
        // Renewing the jump master took Calder's master with it.
        h.backend(.calder).setFallback(.failure(missingMaster))
        h.model.renew([.aire, .calder])
        try await h.waitForChain()
        try await waitUntil("Calder signed out") { !h.session(.calder).isLoggedIn && !h.session(.calder).refreshInFlight }
        h.clock.advance(3600)
        h.model.considerAutomaticSignIn()
        await settle()
        #expect(h.model.lastDrops[.calder] == nil, "the user's own Renew ended it, not a drop")
        #expect(h.backend(.calder).loginCalls.isEmpty)
        #expect(h.backend(.aire).loginCalls.count == 1)
        #expect(h.model.autoReconnect.budget.stop == .declined, "the user's own declined push stops automatic sign-in too")
        let intents = AutoConnectStore(projectRoot: h.root.path).load().intents
        #expect(intents["aire"] == nil && intents["calder"] == nil, "neither counts as a drop at the next launch")
        #expect(!h.poster.posted.contains { $0.title == "Calder session dropped" })
    }

    @Test("Two clusters in one automatic sign-in: a push that ended for no known reason stops the second before it pushes")
    func chainStopsAfterAPush() async throws {
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 2, 3, 0))
        defer { h.stop() }
        try await h.start()
        try await h.drop(.aire)
        try await h.drop(.calder)
        h.backend(.aire).enqueueLogin(.failure(LoginFailure(error: .processFailed("ssh exited 255"), duo: .unknown)))
        h.clock.advance(5 * 3600)
        h.model.considerAutomaticSignIn()
        try await h.waitForChain()
        await settle()
        #expect(h.backend(.aire).loginCalls.count == 1)
        #expect(h.backend(.calder).loginCalls.isEmpty, "Calder never pushed after AIRE's unknown push")
        #expect(h.model.reconnectNext(for: .calder) == .waiting(.pushDeclined))
    }

    @Test("Relaunch: a first probe that cannot tell (a timeout) is no drop; a later one that finds the master gone is")
    func relaunchWaitsForAClearProbe() async throws {
        let root = try TemporaryProjectRoot()
        defer { root.remove() }
        let first = try ReconnectHarness(away: true, root: root, start: at(2026, 12, 1, 10, 0))
        try await first.start()
        try await waitUntil("intents written") { AutoConnectStore(projectRoot: root.path).load().intents.count == 2 }
        first.stop()

        let second = try ReconnectHarness(
            away: true, root: root, state: AutoConnectStore(projectRoot: root.path).load(),
            start: at(2026, 12, 1, 11, 0)
        )
        defer { second.stop() }
        // AIRE's startup probe times out; Calder is live.
        second.backend(.aire).enqueueCollect(.failure(MonitorError.processFailed("Command failed with exit 255: Connection timed out")))
        try await second.start(expectLive: false)
        await settle()
        #expect(second.model.lastDrops[.aire] == nil)
        #expect(second.backend(.aire).loginCalls.isEmpty)
        // The next probe finds the master gone: now it is a drop.
        second.backend(.aire).enqueueCollect(.failure(missingMaster))
        second.schedulers[.aire]!.fire()
        // Counted as a drop (and so signed in again at once: 11:00 is
        // outside quiet hours), and announced as one found at launch.
        try await waitUntil("AIRE counted once a probe finds the master gone", timeout: .seconds(5)) {
            second.backend(.aire).loginCalls.count == 1
                && second.poster.posted.contains { $0.title == "AIRE session dropped" && $0.subtitle == "The SSH session ended while the app was not running" }
        }
    }

    @Test("Relaunch: a host or account edited since (another control socket) is no drop")
    func relaunchOtherSocket() async throws {
        let root = try TemporaryProjectRoot()
        defer { root.remove() }
        var state = AutoConnectState()
        state.intents["aire"] = .init(route: .directVPN, username: testUsername, signedInAt: at(2026, 12, 1, 9, 0), droppedAt: nil, controlPath: "/elsewhere/aire.sock")
        // Trusted (this build's heartbeat): the socket alone rules it out.
        state.lastRunAt = Date()
        let h = try ReconnectHarness(away: true, root: root, state: state, start: at(2026, 12, 1, 10, 0), live: false)
        defer { h.stop() }
        try await h.start(expectLive: false)
        await settle()
        #expect(h.model.lastDrops.isEmpty)
        #expect(h.backend(.aire).loginCalls.isEmpty)
    }

    @Test("A drop found at launch shows in the menu bar too: a Dropped section, its next step and the badge")
    func relaunchDropInMenu() async throws {
        let root = try TemporaryProjectRoot()
        defer { root.remove() }
        let first = try ReconnectHarness(away: true, root: root, start: at(2026, 12, 1, 10, 0))
        try await first.start()
        try await waitUntil("intents written") { AutoConnectStore(projectRoot: root.path).load().intents.count == 2 }
        first.stop()
        // Relaunch inside quiet hours, so nothing signs in meanwhile.
        let second = try ReconnectHarness(
            away: true, root: root, state: AutoConnectStore(projectRoot: root.path).load(),
            start: at(2026, 12, 2, 3, 0), live: false
        )
        defer { second.stop() }
        try await second.start(expectLive: false)
        try await waitUntil("relaunch drops") { second.model.lastDrops.count == 2 }
        let digest = MenuBarDigest(model: second.model)
        let aire = try #require(digest.clusters.first { $0.profile.id == .aire })
        #expect(aire.drop != nil)
        #expect(digest.attention.contains { if case .dropped = $0.kind { return true }; return false })
        #expect(aire.drop?.note.menuText == "Signs in again at 08:00 (quiet hours)")
    }

    @Test("The drop notification waits for the old-master check, so it never asks for a push that does not come")
    func notificationAfterCheck() async throws {
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        try await h.start()
        h.backend(.aire).setMasterAlive(true)
        try await h.drop(.aire)
        try await waitUntil("notified") { h.poster.posted.contains { $0.title == "AIRE session dropped" } }
        let note = try #require(h.poster.posted.last { $0.title == "AIRE session dropped" })
        #expect(note.body == "Signs in again once the old session has closed.")
    }

    @Test("A paused cluster that drops is not signed in again (that would resume it)")
    func pausedNotSignedIn() async throws {
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        try await h.start()
        h.session(.aire).pauseMonitoring()
        // A manual Refresh is allowed while paused, and finds the master gone.
        let before = h.backend(.aire).completedCollections
        h.backend(.aire).enqueueCollect(.failure(missingMaster))
        h.session(.aire).refresh()
        try await waitUntil("the refresh") { h.backend(.aire).completedCollections > before && !h.session(.aire).refreshInFlight }
        await settle()
        #expect(h.model.lastDrops[.aire] != nil, "a drop all the same")
        #expect(h.backend(.aire).loginCalls.isEmpty)
        #expect(h.model.autoReconnect.plan(of: .aire) == nil)
        #expect(h.session(.aire).isPaused)
    }

    @Test("App Nap is held off only near an automatic attempt, never through a long wait")
    func activityOnlyWhileUseful() async throws {
        let h = try ReconnectHarness(away: true, start: at(2027, 6, 2, 3, 0))
        defer { h.stop() }
        try await h.start()
        try await h.drop(.aire)
        await settle()
        // Quiet hours until 08:00: a long wait holds nothing, and the timer
        // wakes the app two minutes before the attempt.
        #expect(!h.model.isHoldingReconnectActivity, "five hours of quiet hours")
        #expect(h.model.reconnectTimerFireDate == at(2027, 6, 2, 7, 58))
        h.clock.advance(4 * 3600 + 58 * 60)
        h.model.considerAutomaticSignIn()
        #expect(h.model.isHoldingReconnectActivity, "two minutes before the attempt")
        #expect(h.model.reconnectTimerFireDate == at(2027, 6, 2, 8, 0))
        // Declined: nothing happens until the user signs in.
        h.clock.advance(2 * 60)
        h.backend(.aire).enqueueLogin(.failure(LoginFailure(error: .duoNotApproved("declined"), duo: .declined)))
        h.model.considerAutomaticSignIn()
        try await h.waitForChain()
        h.model.considerAutomaticSignIn()
        #expect(h.model.autoReconnect.budget.stop == .declined)
        #expect(!h.model.isHoldingReconnectActivity)
    }

    @Test("The old session's 30 s looks hold no App Nap activity")
    func oldSessionLoopHoldsNoActivity() async throws {
        let h = try ReconnectHarness(away: true, start: at(2027, 6, 2, 10, 0))
        defer { h.stop() }
        try await h.start()
        h.backend(.aire).setMasterAlive(true)
        try await h.drop(.aire)
        try await waitUntil("waiting for the old session") { h.model.reconnectNext(for: .aire) == .oldSessionClosing }
        await settle()
        h.model.considerAutomaticSignIn()
        #expect(!h.model.isHoldingReconnectActivity)
        #expect(h.model.reconnectTimerFireDate != nil, "it still looks again by itself")
    }

    @Test("Switching \"Also while I'm away\" off after a declined push sends nothing, with the user right there")
    func modeSwitchAfterDecline() async throws {
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        try await h.start()
        h.backend(.aire).enqueueLogin(.failure(LoginFailure(error: .duoNotApproved("declined"), duo: .declined)))
        try await h.drop(.aire)
        try await h.waitForChain()
        h.presence.value = true
        h.model.reconnectWhileAway = false
        h.clock.advance(20 * 60)
        h.model.considerAutomaticSignIn()
        await settle()
        #expect(h.backend(.aire).loginCalls.count == 1)
        #expect(h.model.reconnectNext(for: .aire) == .waiting(.pushDeclined))
    }

    @Test("The user's own sign-in clears a Keychain flag a drop left behind")
    func manualSignInClearsKeychainFlag() async throws {
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        try await h.start()
        h.credentials.failNonInteractiveReads(with: .needsUser)
        try await h.drop(.aire)
        try await waitUntil("waiting for Keychain access") { h.model.keychainNeedsUser }
        // Typing the password saves it again, from this build: readable
        // without a prompt from now on, as the silent check that follows
        // the save confirms.
        h.credentials.failNonInteractiveReads(with: nil)
        h.model.password = "typed"
        h.model.connect(.aire)
        try await waitUntil("signed in") { h.session(.aire).isLoggedIn }
        try await waitUntil("flag cleared and confirmed") { !h.model.keychainNeedsUser && h.model.keychainProbe == .readable }
    }
}
