import HPCCore
import Foundation
import OSLog
import Testing
@testable import AIREMonitorApp

// Phase 2b through the coordinator: the retry wait, coming back to the Mac,
// "armed" and "Allow now", "Sign In Now", the paused and not-ready
// notifications, and `hpc-session reconnect` / `auto-connect` through the
// local channel (a temporary folder, never the real Application Support).

private let london: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Europe/London")!
    calendar.locale = Locale(identifier: "en_GB")
    return calendar
}()

private func at(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
    london.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
}

/// A folder standing in for ~/Library/Application Support/LeedsHPCMonitor.
/// This process's notice-level lines from the app's subsystem since
/// `date`: the level macOS keeps on disk.
private func noticeLines(since date: Date) throws -> [String] {
    let store = try OSLogStore(scope: .currentProcessIdentifier)
    let entries = try store.getEntries(at: store.position(date: date), matching: NSPredicate(format: "subsystem == %@", Log.subsystem))
    return entries.compactMap { $0 as? OSLogEntryLog }.filter { $0.level == .notice }.map(\.composedMessage)
}

private func stateFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("hpc-app-state-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    TemporaryFolders.track(url)
    return url
}

/// Whether anything (a file, a FIFO, a link, dangling or not) is at `path`.
private func entryExists(_ path: String) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0
}

/// Writes a request the way `hpc-session` does and waits for the answer.
@MainActor
private func ask(_ h: ReconnectHarness, folder: URL, _ request: [String: Any]) async throws -> [String: Any] {
    let id = UUID().uuidString
    var body = request
    if body["version"] == nil {
        body["version"] = AppStateChannel.Request.currentVersion
    }
    // These tests stand for the user's own request (they run in quiet
    // hours to keep automatic sign-in out of the way); the refusal without
    // the flag has a test of its own.
    if body["kind"] as? String == "reconnect", body["nowInQuietHours"] == nil {
        body["nowInQuietHours"] = true
    }
    body["id"] = id
    body["createdEpoch"] = h.clock.now.timeIntervalSince1970
    let data = try JSONSerialization.data(withJSONObject: body)
    let temp = folder.appendingPathComponent(".tmp-request")
    try data.write(to: temp)
    // Atomically, as the command does: the app never reads half a request.
    #expect(rename(temp.path, folder.appendingPathComponent("request.json").path) == 0)
    var answer: [String: Any]?
    try await waitUntil("the app's answer", timeout: .seconds(10)) {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("response.json")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["id"] as? String == id else {
            return false
        }
        answer = json
        return true
    }
    return answer ?? [:]
}

@MainActor
@Suite("Away extras (coordinator)", .serialized)
struct AutoConnectAwayExtrasModelTests {
    @Test("hpc-session reconnect signs a dropped cluster in with the saved password, unattended, and says so")
    func reconnectAccepted() async throws {
        let folder = try stateFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        // Quiet hours: nothing automatic, yet a request is a Connect.
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 2, 3, 0), appStateDirectory: folder)
        defer { h.stop() }
        try await h.start()
        try await waitUntil("armed") { h.model.autoConnectReadiness == .armed }
        try await h.drop(.calder)
        #expect(h.backend(.calder).loginCalls.isEmpty)
        h.model.password = "typed-but-never-sent"
        let answer = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": [String]()])
        #expect(answer["result"] as? String == "accepted")
        #expect((answer["message"] as? String)?.contains("approve the Duo push on your phone") == true)
        try await waitUntil("signed in") { h.session(.calder).isLoggedIn && h.backend(.calder).loginCalls.count == 1 }
        // The status file says how the request went, for --wait.
        let report = try #require(h.model.autoConnectStatus().request)
        #expect(report.id == answer["id"] as? String)
        #expect(report.clusters == ["calder": "signed-in"])
        #expect(h.backend(.calder).loginCalls.first?.password == ReconnectHarness.saved)
        #expect(h.backend(.calder).keepLiveMastersCalls == [true], "unattended: never closes a master that is not proven gone")
        #expect(h.credentials.promptAllowed.last == false, "read without a prompt")
        // The status file: settings, readiness, each cluster, nothing private.
        h.model.publishAutoConnectStatus()
        let status = try String(contentsOf: folder.appendingPathComponent("auto-connect-status.json"), encoding: .utf8)
        #expect(status.contains("\"armed\" : true"))
        #expect(!status.contains(testUsername))
        #expect(!status.contains("leeds.ac.uk"))
        #expect(!status.contains("/"), "no path of any kind")
        let attributes = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent("auto-connect-status.json").path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let folderAttributes = try FileManager.default.attributesOfItem(atPath: folder.path)
        #expect((folderAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o700, "only the user may write a request")
    }

    @Test("hpc-session reconnect: a live cluster is already signed in; requests too soon, during a sign-in or without silent Keychain access are refused")
    func reconnectRefusals() async throws {
        let folder = try stateFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 2, 3, 0), appStateDirectory: folder)
        defer { h.stop() }
        try await h.start()
        try await waitUntil("armed") { h.model.autoConnectReadiness == .armed }
        let live = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": ["aire"]])
        #expect(live["result"] as? String == "already-up")
        #expect(h.backend(.aire).loginCalls.isEmpty)
        let nothing = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": [String]()])
        #expect(nothing["result"] as? String == "nothing-to-do")
        // Accepted once, then refused for two minutes.
        try await h.drop(.calder)
        h.backend(.calder).holdLogins(true)
        let first = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": ["calder"]])
        #expect(first["result"] as? String == "accepted")
        try await waitUntil("Calder pushing") { h.backend(.calder).loginCalls.count == 1 }
        let busy = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": ["calder"]])
        #expect(busy["result"] as? String == "refused")
        #expect((busy["message"] as? String)?.contains("already running") == true)
        h.backend(.calder).enqueueLogin(.failure(LoginFailure(error: .duoNotApproved("not approved"), duo: .unanswered)))
        h.backend(.calder).releaseLogins()
        try await h.waitForChain()
        let soon = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": ["calder"]])
        #expect(soon["result"] as? String == "refused")
        #expect((soon["message"] as? String)?.contains("less than 2 minutes ago") == true)
        #expect(h.model.autoReconnect.budget.unansweredInARow == 1, "the requested push counts")
        // Without silent Keychain access: refused, and nothing is read with a prompt.
        h.clock.advance(180)
        h.credentials.failNonInteractiveReads(with: .needsUser)
        h.model.probeKeychainSilently()
        try await waitUntil("not armed") { h.model.autoConnectReadiness.missing == [.keychainAccess] }
        let reads = h.credentials.promptAllowed.count
        #expect(h.model.requestHint(now: h.clock.now) == "allow Keychain access in Leeds HPC Monitor")
        let locked = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": ["calder"]])
        #expect(locked["result"] as? String == "refused")
        #expect((locked["message"] as? String)?.contains("Allow now") == true)
        #expect(h.credentials.promptAllowed.count == reads)
    }

    @Test("hpc-session reconnect never signs in over an old master that cannot be told gone, and says so")
    func reconnectUnchecked() async throws {
        let folder = try stateFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        // Quiet hours: nothing automatic runs alongside the request.
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 2, 3, 0), appStateDirectory: folder)
        defer { h.stop() }
        try await h.start()
        try await waitUntil("armed") { h.model.autoConnectReadiness == .armed }
        try await h.drop(.calder)
        h.backend(.calder).setMasterState(.unknown("config: line 3: Bad configuration option: controlpersistt"))
        let reads = h.credentials.reads.count
        let answer = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": ["calder"]])
        #expect(answer["result"] as? String == "refused")
        #expect((answer["message"] as? String)?.contains("could not be checked") == true)
        #expect((answer["clusters"] as? [String: String])?["calder"] == "unchecked")
        #expect(h.backend(.calder).loginCalls.isEmpty)
        #expect(h.credentials.reads.count == reads, "the saved password is not read for a master that may be live")
        // Proven gone: the same request is accepted (the refusal started no
        // two-minute wait).
        h.backend(.calder).setMasterState(.gone)
        let again = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": ["calder"]])
        #expect(again["result"] as? String == "accepted")
        try await waitUntil("signed in") { h.backend(.calder).loginCalls.count == 1 }
    }

    @Test("A requested sign-in is on record before its helper runs; quitting during it counts its push and later requests wait for the user")
    func requestLostToQuit() async throws {
        let folder = try stateFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = try TemporaryProjectRoot()
        defer { root.remove() }
        let first = try ReconnectHarness(away: true, root: root, start: at(2026, 12, 2, 3, 0), appStateDirectory: folder)
        try await first.start()
        try await waitUntil("armed") { first.model.autoConnectReadiness == .armed }
        try await first.drop(.calder)
        first.backend(.calder).holdLogins(true)
        let accepted = try await ask(first, folder: folder, ["kind": "reconnect", "clusters": ["calder"]])
        #expect(accepted["result"] as? String == "accepted")
        try await waitUntil("pushing") { first.backend(.calder).loginCalls.count == 1 }
        // On record in both copies before the helper ran.
        #expect(AutoConnectStore(userDirectory: folder).load().requestedSignInSince == at(2026, 12, 2, 3, 0))
        #expect(AutoConnectStore(projectRoot: root.path).load().requestedSignInSince == at(2026, 12, 2, 3, 0))
        #expect(AutoConnectStore(userDirectory: folder).load().lastRequestAcceptedAt == at(2026, 12, 2, 3, 0))
        // Quit while Duo waits: nobody will see how that push ends.
        first.stop()
        let saved = AutoConnectStore(userDirectory: folder).load()
        #expect(saved.requestedSignInSince == nil)
        #expect(saved.budget.unansweredInARow == 1)
        #expect(saved.budget.requestsBlocked)

        let second = try ReconnectHarness(
            away: true,
            root: root,
            state: AutoConnectStore.merged(root: AutoConnectStore(projectRoot: root.path).load(), user: AutoConnectStore(userDirectory: folder).load()),
            start: at(2026, 12, 2, 3, 30),
            live: false,
            appStateDirectory: folder
        )
        defer { second.stop() }
        try await second.start(expectLive: false)
        try await waitUntil("armed") { second.model.autoConnectReadiness == .armed }
        let refused = try await ask(second, folder: folder, ["kind": "reconnect", "clusters": ["calder"]])
        #expect(refused["result"] as? String == "refused")
        #expect((refused["message"] as? String)?.contains("sign in from Leeds HPC Monitor first") == true)
        #expect(second.backend(.calder).loginCalls.isEmpty)
    }

    @Test("A requested sign-in found still marked at launch (a crash) counts as unanswered; requests wait for the user")
    func requestLostToCrash() async throws {
        let folder = try stateFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var state = AutoConnectState()
        state.requestedSignInSince = at(2026, 12, 2, 2, 50)
        state.lastRequestAcceptedAt = at(2026, 12, 2, 2, 50)
        let h = try ReconnectHarness(away: true, state: state, start: at(2026, 12, 2, 3, 0), appStateDirectory: folder)
        defer { h.stop() }
        try await h.start()
        #expect(h.model.autoReconnect.budget.unansweredInARow == 1)
        #expect(h.model.autoReconnect.budget.requestsBlocked)
        try await waitUntil("armed") { h.model.autoConnectReadiness == .armed }
        try await h.drop(.calder)
        let refused = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": ["calder"]])
        #expect(refused["result"] as? String == "refused")
        #expect(h.backend(.calder).loginCalls.isEmpty)
        try await waitUntil("saved: the marker gone, the strike kept") {
            let saved = AutoConnectStore(userDirectory: folder).load()
            return saved.requestedSignInSince == nil && saved.budget.requestsBlocked && saved.budget.unansweredInARow == 1
        }
    }

    @Test("The two minutes between requests hold across a relaunch")
    func requestSpacingSurvivesRelaunch() async throws {
        let folder = try stateFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        // Outside quiet hours, paused (so nothing automatic runs).
        var state = AutoConnectState()
        for minutes in [0.0, 15, 60] {
            state.budget.pushUnanswered(at: at(2026, 12, 2, 8, 0).addingTimeInterval(minutes * 60))
        }
        state.lastRequestAcceptedAt = at(2026, 12, 2, 9, 59)
        let h = try ReconnectHarness(away: true, state: state, start: at(2026, 12, 2, 10, 0), appStateDirectory: folder)
        defer { h.stop() }
        try await h.start()
        try await waitUntil("armed") { h.model.autoConnectReadiness == .armed }
        try await h.drop(.calder)
        #expect(h.model.requestHint(now: h.clock.now) == "run hpc-session reconnect after 10:01")
        let soon = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": ["calder"]])
        #expect(soon["result"] as? String == "refused")
        #expect((soon["message"] as? String)?.contains("less than 2 minutes ago") == true)
        h.clock.advance(60)
        let later = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": ["calder"]])
        #expect(later["result"] as? String == "accepted")
    }

    @Test("A request whose record cannot be saved is refused before anything runs; a save that works lets the next one through")
    func requestUnsaved() async throws {
        let folder = try stateFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 2, 3, 0), appStateDirectory: folder)
        defer { h.stop() }
        try await h.start()
        try await waitUntil("armed") { h.model.autoConnectReadiness == .armed }
        try await h.drop(.calder)
        // A directory where the file goes: every save fails.
        let file = URL(fileURLWithPath: h.root.path).appendingPathComponent(".runtime/auto_connect.json")
        try? FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        let reads = h.credentials.reads.count
        let first = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": ["calder"]])
        #expect(first["result"] as? String == "refused")
        #expect((first["message"] as? String)?.contains("cannot save") == true)
        await settle()
        #expect(h.backend(.calder).loginCalls.isEmpty)
        #expect(h.credentials.reads.count == reads, "not even the password is read")
        #expect(h.model.isAutoConnectStateUnsaved)
        #expect(h.model.autoReconnect.lastRequestAcceptedAt == nil, "the refused request started no 2 minutes")
        let still = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": ["calder"]])
        #expect(still["result"] as? String == "refused")
        #expect((still["message"] as? String)?.contains("cannot save") == true)
        try FileManager.default.removeItem(at: file)
        // At once, with no wait: none of the refused ones counted.
        let again = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": ["calder"]])
        #expect(again["result"] as? String == "accepted", "\(again["message"] ?? "")")
        try await waitUntil("signed in") { h.backend(.calder).loginCalls.count == 1 && h.session(.calder).isLoggedIn }
    }

    @Test("After a declined push or a cancel, hpc-session reconnect is refused until the user signs in at the Mac, and says so")
    func reconnectNeverOverridesNo() async throws {
        let folder = try stateFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 2, 10, 0), appStateDirectory: folder)
        defer { h.stop() }
        try await h.start()
        try await waitUntil("armed") { h.model.autoConnectReadiness == .armed }
        h.backend(.calder).enqueueLogin(.failure(LoginFailure(error: .duoNotApproved("declined"), duo: .declined)))
        try await h.drop(.calder)
        try await waitUntil("declined") { h.backend(.calder).loginCalls.count == 1 && h.model.autoReconnect.budget.stop == .declined }
        try await h.waitForChain()
        #expect(h.model.autoConnectStatus().clusters["calder"]?.cli == "paused: push declined, sign in at the Mac")
        let declined = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": ["calder"]])
        #expect(declined["result"] as? String == "refused")
        #expect((declined["message"] as? String)?.contains("declined") == true)
        #expect((declined["message"] as? String)?.contains("at the Mac") == true)
        let unnamed = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": [String]()])
        #expect(unnamed["result"] as? String == "refused")
        #expect(h.backend(.calder).loginCalls.count == 1, "no second push")
        // The user signs in at the Mac: requests work again (tried in
        // quiet hours, so nothing automatic runs alongside).
        h.model.connect(.calder)
        try await waitUntil("signed in") { h.session(.calder).isLoggedIn }
        try await h.waitForChain()
        #expect(h.model.autoReconnect.budget.stop == nil)
        h.clock.advance(17 * 3600)
        try await h.drop(.calder)
        #expect(h.backend(.calder).loginCalls.count == 2)
        h.backend(.calder).holdLogins(true)
        let accepted = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": ["calder"]])
        #expect(accepted["result"] as? String == "accepted")
        // The user cancels it: refused again, until they sign in.
        try await waitUntil("pushing") { h.backend(.calder).loginCalls.count == 3 }
        h.model.cancelLogins()
        h.backend(.calder).releaseLogins()
        try await h.waitForChain()
        #expect(h.model.autoReconnect.budget.stop == .cancelled)
        #expect(h.model.autoConnectStatus().request?.clusters == ["calder": "cancelled"])
        h.clock.advance(180)
        let cancelled = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": ["calder"]])
        #expect(cancelled["result"] as? String == "refused")
        #expect((cancelled["message"] as? String)?.contains("cancelled") == true)
        #expect(h.backend(.calder).loginCalls.count == 3)
    }

    @Test("hpc-session status offers hpc-session reconnect only while the app would take it, otherwise what only the user can do")
    func statusHint() async throws {
        let folder = try stateFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        // Paused after three unanswered pushes: a request is still taken.
        var state = AutoConnectState()
        for minutes in [0.0, 15, 60] {
            state.budget.pushUnanswered(at: at(2026, 12, 2, 1, 0).addingTimeInterval(minutes * 60))
        }
        #expect(state.budget.stop == .unanswered)
        // Outside quiet hours; the pause keeps automatic sign-in away.
        let h = try ReconnectHarness(away: true, state: state, start: at(2026, 12, 2, 10, 0), appStateDirectory: folder)
        defer { h.stop() }
        try await h.start()
        try await waitUntil("armed") { h.model.autoConnectReadiness == .armed }
        try await h.drop(.calder)
        let paused = try #require(h.model.autoConnectStatus().clusters["calder"]?.cli)
        #expect(paused.hasPrefix("paused: ") && paused.hasSuffix(", run hpc-session reconnect"), "\(paused)")
        // Accepted; while it runs, later; its push unanswered while paused:
        // requests are blocked, and the line says so.
        h.backend(.calder).holdLogins(true)
        h.backend(.calder).enqueueLogin(.failure(LoginFailure(error: .loginTimedOut("no answer"), duo: .unanswered)))
        let accepted = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": ["calder"]])
        #expect(accepted["result"] as? String == "accepted")
        try await waitUntil("pushing") { h.backend(.calder).loginCalls.count == 1 }
        #expect(h.model.requestHint(now: h.clock.now) == "run hpc-session reconnect once the sign-in running now ends")
        h.backend(.calder).releaseLogins()
        try await h.waitForChain()
        #expect(h.model.requestHint(now: h.clock.now) == "sign in at the Mac")
        let blocked = try #require(h.model.autoConnectStatus().clusters["calder"]?.cli)
        #expect(blocked.hasPrefix("paused: ") && blocked.hasSuffix(", sign in at the Mac"), "\(blocked)")
        #expect(!blocked.contains("hpc-session reconnect"))
        // Without silent Keychain access as well: the blocked requests,
        // which only the user lifts, are still what the line names.
        h.clock.advance(180)
        h.credentials.failNonInteractiveReads(with: .needsUser)
        h.model.probeKeychainSilently()
        try await waitUntil("not armed") { h.model.autoConnectReadiness.missing == [.keychainAccess] }
        #expect(h.model.requestHint(now: h.clock.now) == "sign in at the Mac")
    }

    @Test("A request for two clusters stops after a sign-in that may have pushed without ending in a session: one request, at most one push that can go unanswered")
    func requestStopsAfterFailedPush() async throws {
        for duo in [DuoPush.unproven, .approved] {
            let folder = try stateFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let h = try ReconnectHarness(away: true, start: at(2026, 12, 2, 3, 0), appStateDirectory: folder)
            defer { h.stop() }
            try await h.start()
            try await waitUntil("armed") { h.model.autoConnectReadiness == .armed }
            try await h.drop(.aire)
            try await h.drop(.calder)
            h.backend(.aire).enqueueLogin(.failure(LoginFailure(error: .processFailed("ssh exited 255"), duo: duo)))
            let answer = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": [String]()])
            #expect(answer["result"] as? String == "accepted")
            try await h.waitForChain()
            #expect(h.backend(.aire).loginCalls.count == 1)
            #expect(h.backend(.calder).loginCalls.isEmpty, "no second push for one request (\(duo))")
            #expect(!h.session(.calder).isLoginQueued)
            #expect(h.model.autoConnectStatus().request?.clusters == ["aire": "failed", "calder": "not-attempted"])
            #expect(h.model.autoReconnect.budget.unansweredInARow == 1)
        }
        // A push-free failure goes on to the next cluster.
        let folder = try stateFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 2, 3, 0), appStateDirectory: folder)
        defer { h.stop() }
        try await h.start()
        try await waitUntil("armed") { h.model.autoConnectReadiness == .armed }
        try await h.drop(.aire)
        try await h.drop(.calder)
        h.backend(.aire).enqueueLogin(.failure(LoginFailure(error: .processFailed("no route to host"), duo: DuoPush.none)))
        let answer = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": [String]()])
        #expect(answer["result"] as? String == "accepted")
        try await waitUntil("Calder signed in") { h.session(.calder).isLoggedIn }
        #expect(h.backend(.aire).loginCalls.count == 1)
    }

    @Test("Whether automatic sign-in was stopped is judged as each cluster's helper starts, not when the request was accepted")
    func requestWhileStoppedPerCluster() async throws {
        let folder = try stateFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        // Paused after three unanswered pushes when the request comes.
        var state = AutoConnectState()
        for minutes in [0.0, 15, 60] {
            state.budget.pushUnanswered(at: at(2026, 12, 2, 1, 0).addingTimeInterval(minutes * 60))
        }
        let h = try ReconnectHarness(away: true, state: state, start: at(2026, 12, 2, 3, 0), appStateDirectory: folder)
        defer { h.stop() }
        try await h.start()
        try await waitUntil("armed") { h.model.autoConnectReadiness == .armed }
        try await h.drop(.aire)
        try await h.drop(.calder)
        // AIRE's push is approved: the count starts over. Calder's then goes
        // unanswered with nothing stopped: a strike, requests not blocked.
        h.backend(.calder).enqueueLogin(.failure(LoginFailure(error: .loginTimedOut("no answer"), duo: .unanswered)))
        let answer = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": [String]()])
        #expect(answer["result"] as? String == "accepted")
        try await h.waitForChain()
        #expect(h.session(.aire).isLoggedIn)
        #expect(h.backend(.calder).loginCalls.count == 1)
        #expect(h.model.autoReconnect.budget.unansweredInARow == 1)
        #expect(!h.model.autoReconnect.budget.requestsBlocked)
        h.clock.advance(180)
        let next = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": ["calder"]])
        #expect(next["result"] as? String == "accepted")
    }

    @Test("hpc-session reconnect signs in again only what dropped, as it was: never a cluster the user signed out, paused or switched off, nor another account")
    func reconnectOnlyWhatDropped() async throws {
        // Signed out by the user.
        do {
            let folder = try stateFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let h = try ReconnectHarness(away: true, start: at(2026, 12, 2, 3, 0), appStateDirectory: folder)
            defer { h.stop() }
            try await h.start()
            try await waitUntil("armed") { h.model.autoConnectReadiness == .armed }
            h.model.disconnect(.calder)
            try await waitUntil("signed out") { !h.session(.calder).isLoggedIn }
            await settle()
            let named = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": ["calder"]])
            #expect(named["result"] as? String == "refused")
            #expect((named["message"] as? String)?.contains("signed out by you") == true)
            #expect((named["clusters"] as? [String: String])?["calder"] == "signed-out")
            let unnamed = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": [String]()])
            #expect(unnamed["result"] as? String == "nothing-to-do")
            #expect(h.backend(.calder).loginCalls.isEmpty)
        }
        // Paused after it dropped: not signed in, and still paused.
        do {
            let folder = try stateFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let h = try ReconnectHarness(away: true, start: at(2026, 12, 2, 3, 0), appStateDirectory: folder)
            defer { h.stop() }
            try await h.start()
            try await waitUntil("armed") { h.model.autoConnectReadiness == .armed }
            try await h.drop(.calder)
            h.session(.calder).pauseMonitoring()
            let answer = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": [String]()])
            #expect(answer["result"] as? String == "refused")
            #expect((answer["message"] as? String)?.contains("is paused") == true)
            await settle()
            #expect(h.backend(.calder).loginCalls.isEmpty)
            #expect(h.session(.calder).isPaused)
        }
        // Paused while queued behind another cluster: skipped, still paused.
        do {
            let folder = try stateFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let h = try ReconnectHarness(away: true, start: at(2026, 12, 2, 3, 0), appStateDirectory: folder)
            defer { h.stop() }
            try await h.start()
            try await waitUntil("armed") { h.model.autoConnectReadiness == .armed }
            try await h.drop(.aire)
            try await h.drop(.calder)
            h.backend(.aire).holdLogins(true)
            let answer = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": [String]()])
            #expect(answer["result"] as? String == "accepted")
            try await waitUntil("AIRE pushing") { h.backend(.aire).loginCalls.count == 1 }
            h.session(.calder).pauseMonitoring()
            h.backend(.aire).releaseLogins()
            try await h.waitForChain()
            #expect(h.session(.aire).isLoggedIn)
            #expect(h.backend(.calder).loginCalls.isEmpty)
            #expect(h.session(.calder).isPaused)
        }
        // The account changed since the drop: nothing read, nothing signed in.
        do {
            let folder = try stateFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let h = try ReconnectHarness(away: true, start: at(2026, 12, 2, 3, 0), appStateDirectory: folder)
            defer { h.stop() }
            try await h.start()
            try await waitUntil("armed") { h.model.autoConnectReadiness == .armed }
            try await h.drop(.aire)
            h.model.username = "someone-else"
            await settle()
            let reads = h.credentials.reads.count
            let answer = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": ["aire"]])
            #expect(answer["result"] as? String == "refused")
            #expect((answer["message"] as? String)?.contains("sign in at the Mac") == true, "\(answer["message"] ?? "")")
            await settle()
            #expect(h.backend(.aire).loginCalls.isEmpty)
            #expect(h.credentials.reads.count == reads)
        }
        // Switched off.
        do {
            let folder = try stateFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let h = try ReconnectHarness(away: true, start: at(2026, 12, 2, 3, 0), appStateDirectory: folder)
            defer { h.stop() }
            try await h.start()
            try await waitUntil("armed") { h.model.autoConnectReadiness == .armed }
            try await h.drop(.calder)
            h.session(.calder).isEnabled = false
            await settle()
            let answer = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": ["calder"]])
            #expect(answer["result"] as? String == "refused")
            #expect((answer["message"] as? String)?.contains("switched off") == true)
            #expect(h.backend(.calder).loginCalls.isEmpty)
        }
    }

    @Test("A preferences file with away mode on and sharing off loads with sharing on")
    func awayImpliesSharingAtLoad() throws {
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 2, 10, 0), shareSessions: false)
        defer { h.stop() }
        #expect(h.model.isAwayModeOn)
        #expect(h.model.shareSessions)
        let present = try ReconnectHarness(away: false, start: at(2026, 12, 2, 10, 0), shareSessions: false)
        defer { present.stop() }
        #expect(!present.model.shareSessions, "only away mode forces it")
    }

    @Test("In quiet hours hpc-session reconnect is refused, naming when they end, unless the user asked for it now")
    func reconnectInQuietHours() async throws {
        do {
            let folder = try stateFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let h = try ReconnectHarness(away: true, start: at(2026, 12, 2, 3, 0), appStateDirectory: folder)
            defer { h.stop() }
            try await h.start()
            try await waitUntil("armed") { h.model.autoConnectReadiness == .armed }
            try await h.drop(.calder)
            let reads = h.credentials.reads.count
            let asleep = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": ["calder"], "nowInQuietHours": false])
            #expect(asleep["result"] as? String == "refused")
            #expect((asleep["message"] as? String)?.contains("until 08:00") == true)
            #expect((asleep["message"] as? String)?.contains("--now-in-quiet-hours") == true)
            await settle()
            #expect(h.backend(.calder).loginCalls.isEmpty)
            #expect(h.credentials.reads.count == reads, "not even the password is read")
            #expect(h.model.requestHint(now: h.clock.now) == "run hpc-session reconnect after 08:00 (quiet hours)")
            // It started no two-minute wait; the user asking now is taken.
            let asked = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": ["calder"], "nowInQuietHours": true])
            #expect(asked["result"] as? String == "accepted")
            try await waitUntil("signed in") { h.backend(.calder).loginCalls.count == 1 }
        }
        // In the 10 minutes before quiet hours: refused too. A request made
        // before them stops there.
        do {
            let folder = try stateFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            // Paused, so nothing automatic runs alongside; a request may pass that.
            var state = AutoConnectState()
            for minutes in [0.0, 15, 60] {
                state.budget.pushUnanswered(at: at(2026, 12, 1, 20, 0).addingTimeInterval(minutes * 60))
            }
            let h = try ReconnectHarness(away: true, state: state, start: at(2026, 12, 1, 23, 40), appStateDirectory: folder)
            defer { h.stop() }
            try await h.start()
            try await waitUntil("armed") { h.model.autoConnectReadiness == .armed }
            try await h.drop(.aire)
            try await h.drop(.calder)
            h.backend(.aire).holdLogins(true)
            let answer = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": [String](), "nowInQuietHours": false])
            #expect(answer["result"] as? String == "accepted")
            try await waitUntil("AIRE pushing") { h.backend(.aire).loginCalls.count == 1 }
            // AIRE's sign-in takes until 23:52: Calder's would start within
            // 10 minutes of quiet hours.
            h.clock.advance(12 * 60)
            h.backend(.aire).releaseLogins()
            try await h.waitForChain()
            #expect(h.session(.aire).isLoggedIn)
            #expect(h.backend(.calder).loginCalls.isEmpty, "23:52 is too close to quiet hours: Calder waits")
            #expect(h.model.autoConnectStatus().request?.clusters["calder"] == "not-attempted")
            // A new request now, without the flag: refused.
            h.clock.advance(3 * 60)
            let late = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": ["calder"], "nowInQuietHours": false])
            #expect(late["result"] as? String == "refused")
            #expect((late["message"] as? String)?.contains("10 minutes before them") == true)
        }
    }

    @Test("At the Mac, paused by an unanswered push: a request the user then cancels leaves requests refused (the Cancel is kept)")
    func cancelWhilePausedIsKept() async throws {
        let folder = try stateFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let h = try ReconnectHarness(away: false, start: at(2026, 12, 2, 10, 0), appStateDirectory: folder)
        defer { h.stop() }
        h.presence.value = true
        try await h.start()
        h.backend(.aire).enqueueLogin(.failure(LoginFailure(error: .loginTimedOut("no answer"), duo: .unanswered)))
        try await h.drop(.aire)
        try await waitUntil("paused") { h.model.autoReconnect.budget.stop == .unanswered }
        try await h.waitForChain()
        h.backend(.aire).holdLogins(true)
        h.backend(.aire).setPromptsDuo(false)
        // The old session stays gone at every look after the cancel.
        h.backend(.aire).setFallback(.failure(MonitorError.processFailed("connection lost: SSH control master is not running (log in again from the app)")))
        let accepted = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": ["aire"]])
        #expect(accepted["result"] as? String == "accepted")
        try await waitUntil("signing in") { h.backend(.aire).loginCalls.count == 2 }
        h.model.cancelLogins()
        h.backend(.aire).releaseLogins()
        try await h.waitForChain()
        #expect(h.model.autoReconnect.budget.stop == .cancelled)
        h.clock.advance(180)
        let refused = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": ["aire"]])
        #expect(refused["result"] as? String == "refused")
        #expect((refused["message"] as? String)?.contains("cancelled") == true)
        let line = h.model.autoConnectStatus().clusters["aire"]?.cli ?? ""
        #expect(line.hasSuffix("sign in at the Mac"), "\(line)")
        #expect(h.backend(.aire).loginCalls.count == 2)
    }

    @Test("hpc-session status offers reconnect per cluster: never for one paused or changed since its drop, nor while requests are blocked behind a running sign-in")
    func statusHintPerCluster() async throws {
        // Paused after the drop (quiet hours keep automatic sign-in away).
        do {
            let folder = try stateFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let h = try ReconnectHarness(away: true, start: at(2026, 12, 2, 3, 0), appStateDirectory: folder)
            defer { h.stop() }
            try await h.start()
            try await waitUntil("armed") { h.model.autoConnectReadiness == .armed }
            h.backend(.aire).setFallback(.failure(MonitorError.processFailed("connection lost: SSH control master is not running (log in again from the app)")))
            try await h.drop(.aire)
            h.session(.aire).pauseMonitoring()
            h.model.considerAutomaticSignIn()
            await settle()
            let line = h.model.autoConnectStatus().clusters["aire"]?.cli ?? ""
            #expect(line.hasSuffix("sign in at the Mac") && !line.contains("hpc-session reconnect"), "\(line)")
        }
        // Requests blocked (a crash during one), while a sign-in runs.
        do {
            let folder = try stateFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            var state = AutoConnectState()
            state.requestedSignInSince = at(2026, 12, 2, 2, 50)
            let h = try ReconnectHarness(away: true, state: state, start: at(2026, 12, 2, 3, 0), appStateDirectory: folder)
            defer { h.stop() }
            try await h.start()
            try await h.drop(.aire)
            try await h.drop(.calder)
            h.backend(.aire).holdLogins(true)
            h.model.signIn([.aire])
            try await waitUntil("AIRE signing in") { h.backend(.aire).loginCalls.count == 1 }
            #expect(h.model.requestHint(now: h.clock.now) == "sign in at the Mac", "not 'once the sign-in running now ends'")
            h.backend(.aire).releaseLogins()
            try await h.waitForChain()
        }
    }

    @Test("A request whose password cannot be read without asking ends at once in the status file, not 'queued' until --wait gives up")
    func requestReportWhenThePasswordCannotBeRead() async throws {
        let folder = try stateFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 2, 3, 0), appStateDirectory: folder)
        defer { h.stop() }
        try await h.start()
        try await waitUntil("armed") { h.model.autoConnectReadiness == .armed }
        try await h.drop(.calder)
        // Armed when it was checked; the read now needs the user.
        h.credentials.failNonInteractiveReads(with: .needsUser)
        let answer = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": ["calder"]])
        #expect(answer["result"] as? String == "accepted")
        try await waitUntil("ended in the report") {
            h.model.autoConnectStatus().request?.clusters["calder"] == "password-unreadable"
        }
        #expect(h.backend(.calder).loginCalls.isEmpty)
    }

    @Test("What has to be explained later is logged at notice level: start, settings with their source, drops, sign-ins, readiness")
    func persistedLogLines() async throws {
        let since = Date()
        let folder = try stateFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let h = try ReconnectHarness(away: false, start: at(2026, 12, 1, 10, 0), appStateDirectory: folder)
        defer { h.stop() }
        try await h.start()
        // The Settings > Sessions control.
        h.model.retryWaitMinutes = 30
        // A request from hpc-session auto-connect.
        let answer = try await ask(h, folder: folder, ["kind": "settings", "settings": ["reconnectWhileAway": true]])
        #expect(answer["result"] as? String == "accepted")
        try await waitUntil("armed") { h.model.autoConnectReadiness.isArmed }
        h.model.publishAutoConnectStatus()
        // A drop, signed in again by itself.
        h.presence.value = true
        try await h.drop(.aire)
        try await waitUntil("signed in again") { h.session(.aire).isLoggedIn && h.backend(.aire).loginCalls.count == 1 }
        await settle()

        let lines = try noticeLines(since: since)
        func has(_ text: String) -> Bool {
            lines.contains { $0.contains(text) }
        }
        #expect(has("Leeds HPC Monitor started: version "))
        #expect(has("Settings loaded from the preferences file: Sign in again after a drop on, Also while I'm away off, quiet hours 00:00-08:00, try again after 15 min, sharing on"))
        #expect(has("Setting \"Try again after\": 15 min -> 30 min, from Settings > Sessions"))
        #expect(has("Setting \"Also while I'm away\": off -> on, from hpc-session auto-connect"))
        #expect(has("Signing in while away: armed (was "))
        #expect(has("aire: dropped after "))
        #expect(has("Sign-in of aire starting (automatic)"))
        #expect(has("Sign-in of aire (automatic) ended: succeeded"))
        #expect(!lines.contains { $0.contains(ReconnectHarness.saved) }, "never the password")
        #expect(!lines.contains { $0.contains(testUsername) }, "never the account name")
    }

    @Test("The start line names the build from Info.plist, and says unknown outside a bundle")
    func buildSummary() {
        let info: [String: Any] = [
            "CFBundleShortVersionString": "1.4", "CFBundleVersion": "512",
            "HPCSourceRevision": "v1.4-3-gabc1234", "HPCBuildStamp": "stamp1"
        ]
        #expect(BuildInfo.summary(info) == "version 1.4 (build 512), revision v1.4-3-gabc1234, stamp stamp1")
        #expect(BuildInfo.summary(nil) == "version unknown (build unknown), revision unknown, stamp unknown")
        #expect(AppModel.describe(QuietHours(isEnabled: false, start: 23 * 60 + 30, end: 7 * 60)) == "off (23:30-07:00)")
    }

    @Test("hpc-session auto-connect: settings applied, saved at once and answered; bad values refused")
    func settingsRequest() async throws {
        let folder = try stateFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let h = try ReconnectHarness(away: false, start: at(2026, 12, 1, 10, 0), appStateDirectory: folder)
        defer { h.stop() }
        h.model.shareSessions = false
        try await h.start()
        let answer = try await ask(h, folder: folder, ["kind": "settings", "settings": [
            "reconnectAutomatically": true, "reconnectWhileAway": true, "shareSessions": true,
            "quietHours": ["isEnabled": true, "start": 23 * 60, "end": 7 * 60], "retryWaitMinutes": 30
        ]])
        #expect(answer["result"] as? String == "accepted")
        #expect(h.model.isAwayModeOn)
        #expect(h.model.shareSessions)
        #expect(h.model.quietHours == QuietHours(isEnabled: true, start: 23 * 60, end: 7 * 60))
        #expect(h.model.retryWaitMinutes == 30)
        let saved = PreferencesStore(projectRoot: h.root.path).load()
        #expect(saved.reconnectWhileAway && saved.retryWaitMinutes == 30 && saved.quietHours.start == 23 * 60)
        let settings = try #require(answer["settings"] as? [String: Any])
        #expect(settings["retryWaitMinutes"] as? Int == 30)
        let bad = try await ask(h, folder: folder, ["kind": "settings", "settings": ["retryWaitMinutes": 7]])
        #expect(bad["result"] as? String == "refused")
        #expect(h.model.retryWaitMinutes == 30)
        let night = try await ask(h, folder: folder, ["kind": "settings", "settings": ["quietHours": ["start": 1440]]])
        #expect(night["result"] as? String == "refused")
    }

    @Test("A stale request (written while the app was not running) is never acted on, and is answered 'refused'")
    func staleRequest() async throws {
        let folder = try stateFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let request: [String: Any] = [
            "version": 1, "id": "old", "kind": "settings", "settings": ["retryWaitMinutes": 60],
            "createdEpoch": at(2026, 12, 1, 9, 0).timeIntervalSince1970
        ]
        try JSONSerialization.data(withJSONObject: request).write(to: folder.appendingPathComponent("request.json"))
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 1, 10, 0), appStateDirectory: folder)
        defer { h.stop() }
        try await h.start()
        try await waitUntil("answered") { FileManager.default.fileExists(atPath: folder.appendingPathComponent("response.json").path) }
        #expect(h.model.retryWaitMinutes == 15)
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("request.json").path))
        // Answered, so a command still waiting for it is told.
        let data = try Data(contentsOf: folder.appendingPathComponent("response.json"))
        let answer = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(answer["id"] as? String == "old")
        #expect(answer["result"] as? String == "refused")
        #expect((answer["message"] as? String)?.contains("too old") == true)
    }

    @Test("request.json is read without trusting it: a FIFO, a link to /dev/zero or a huge file never hangs or kills the app, and is removed")
    func hostileRequestFiles() async throws {
        let folder = try stateFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 2, 3, 0), appStateDirectory: folder)
        defer { h.stop() }
        try await h.start()
        let request = folder.appendingPathComponent("request.json").path
        // A FIFO nobody writes to: a plain open for reading would block.
        #expect(mkfifo(request, 0o600) == 0)
        try await waitUntil("the FIFO removed") { !entryExists(request) }
        // A link to /dev/zero: a plain read would never end.
        try FileManager.default.createSymbolicLink(atPath: request, withDestinationPath: "/dev/zero")
        try await waitUntil("the link removed") { !entryExists(request) }
        #expect(FileManager.default.fileExists(atPath: "/dev/zero"), "the link's target is left alone")
        // Larger than the limit.
        try Data(repeating: 0x20, count: AppStateChannel.requestSizeLimit + 1).write(to: URL(fileURLWithPath: request))
        try await waitUntil("the big file removed") { !entryExists(request) }
        // Still answering, and nothing left behind under a private name.
        let answer = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": [String]()])
        #expect(answer["result"] as? String == "nothing-to-do")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(".request-") }
        #expect(leftovers.isEmpty)
    }

    @Test("Requests the command would never write cannot crash the app: a cluster named twice, an impossible time")
    func oddRequestsDoNotCrash() async throws {
        let folder = try stateFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 2, 3, 0), appStateDirectory: folder)
        defer { h.stop() }
        try await h.start()
        try await waitUntil("armed") { h.model.autoConnectReadiness == .armed }
        try await h.drop(.calder)
        let twice = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": ["calder", "calder"]])
        #expect(twice["result"] as? String == "accepted")
        try await waitUntil("signed in once") { h.backend(.calder).loginCalls.count == 1 && h.session(.calder).isLoggedIn }
        await settle()
        #expect(h.backend(.calder).loginCalls.count == 1)
        // Written "in the future" or "in the past" beyond any Int.
        for created in [1e300, -1e300] {
            let id = UUID().uuidString
            let body: [String: Any] = ["version": 1, "id": id, "kind": "reconnect", "clusters": ["aire"], "createdEpoch": created]
            let temp = folder.appendingPathComponent(".tmp-request")
            try JSONSerialization.data(withJSONObject: body).write(to: temp)
            #expect(rename(temp.path, folder.appendingPathComponent("request.json").path) == 0)
            try await waitUntil("answered") {
                guard let data = try? Data(contentsOf: folder.appendingPathComponent("response.json")),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    return false
                }
                return json["id"] as? String == id && json["result"] as? String == "refused"
            }
        }
    }

    @Test("A request in another format (or with none) is refused with an answer, and nothing is done")
    func requestVersion() async throws {
        let folder = try stateFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 2, 3, 0), appStateDirectory: folder)
        defer { h.stop() }
        try await h.start()
        try await waitUntil("armed") { h.model.autoConnectReadiness == .armed }
        try await h.drop(.calder)
        for version in [2 as Any, NSNull()] {
            let answer = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": ["calder"], "version": version])
            #expect(answer["result"] as? String == "refused")
            #expect((answer["message"] as? String)?.contains("another version") == true)
        }
        let settings = try await ask(h, folder: folder, ["kind": "settings", "settings": ["retryWaitMinutes": 60], "version": 2])
        #expect(settings["result"] as? String == "refused")
        await settle()
        #expect(h.backend(.calder).loginCalls.isEmpty)
        #expect(h.model.retryWaitMinutes == 15)
        // An unknown kind in the current format: refused, not ignored.
        let odd = try await ask(h, folder: folder, ["kind": "reboot"])
        #expect(odd["result"] as? String == "refused")
    }

    @Test("A request whose checks run past the deadline starts nothing, and says so")
    func requestPastDeadline() async throws {
        let folder = try stateFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 2, 3, 0), appStateDirectory: folder)
        defer { h.stop() }
        try await h.start()
        try await waitUntil("armed") { h.model.autoConnectReadiness == .armed }
        try await h.drop(.calder)
        // The old session's check takes past the deadline.
        let clock = h.clock
        let pastTheDeadline = AppStateChannel.requestDeadline + 1
        h.backend(.calder).onMasterCheck { clock.advance(pastTheDeadline) }
        let reads = h.credentials.reads.count
        let late = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": ["calder"]])
        #expect(late["result"] as? String == "refused")
        #expect((late["message"] as? String)?.contains("took too long") == true)
        await settle()
        #expect(h.backend(.calder).loginCalls.isEmpty)
        #expect(h.credentials.reads.count == reads, "not even the password is read")
        // It started no two-minute wait: a prompt request is taken.
        h.backend(.calder).onMasterCheck(nil)
        let again = try await ask(h, folder: folder, ["kind": "reconnect", "clusters": ["calder"]])
        #expect(again["result"] as? String == "accepted")
        try await waitUntil("signed in") { h.backend(.calder).loginCalls.count == 1 }
    }

    @Test("Not armed after a rebuild: one notification with Allow Now; Allow without Always Allow leaves a hint; Always Allow arms it")
    func readinessAndAllow() async throws {
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        h.credentials.failNonInteractiveReads(with: .needsUser)
        try await h.start()
        try await waitUntil("not ready") { h.model.autoConnectReadiness == .notReady([.keychainAccess]) }
        try await waitUntil("announced") { h.poster.posted.contains { $0.title == "Auto-connect is not ready" } }
        let note = try #require(h.poster.posted.first { $0.title == "Auto-connect is not ready" })
        #expect(note.category == JobNotificationService.keychainCategory)
        #expect(h.poster.categories.contains { $0.actions.contains { $0.title == "Allow Now" } })
        h.model.considerAutomaticSignIn()
        await settle()
        #expect(h.poster.posted.filter { $0.title == "Auto-connect is not ready" }.count == 1, "once per launch")
        #expect(MenuBarDigest(model: h.model).offersKeychainAllow)
        #expect(h.credentials.promptAllowed.allSatisfy { !$0 }, "nothing ever asked with nobody there")
        // "Allow" (once): read with the prompt, but still not silently.
        h.model.allowKeychainAccessNow()
        try await waitUntil("hint") { h.model.keychainAllowHint != nil }
        #expect(h.credentials.promptAllowed.contains(true))
        #expect(h.model.autoConnectReadiness == .notReady([.keychainAccess]))
        // "Always Allow".
        h.credentials.failNonInteractiveReads(with: nil)
        h.model.allowKeychainAccessNow()
        try await waitUntil("armed") { h.model.autoConnectReadiness == .armed }
        #expect(h.model.keychainAllowHint == nil)
        #expect(!MenuBarDigest(model: h.model).offersKeychainAllow)
    }

    @Test("Paused: one notification with Sign In Now; the menu offers it too; Sign In Now uses the saved password only")
    func pausedAndSignInNow() async throws {
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        try await h.start()
        h.backend(.aire).enqueueLogin(.failure(LoginFailure(error: .duoNotApproved("declined"), duo: .declined)))
        try await h.drop(.aire)
        try await h.waitForChain()
        try await waitUntil("paused") { h.poster.posted.contains { $0.title == "Automatic sign-in paused" } }
        let paused = try #require(h.poster.posted.first { $0.title == "Automatic sign-in paused" })
        #expect(paused.subtitle == "Push declined")
        #expect(paused.category == JobNotificationService.signInCategory)
        h.model.considerAutomaticSignIn()
        await settle()
        #expect(h.poster.posted.filter { $0.title == "Automatic sign-in paused" }.count == 1)
        let digest = MenuBarDigest(model: h.model)
        #expect(digest.offersSignInNow)
        #expect(MenuBarMenuLayout.build(digest: digest, now: h.clock.now).contains { $0.id == "away.signInNow" })
        // The notification's button: the saved password, never the field.
        h.model.password = "typed-but-never-sent"
        h.model.notificationService.onAction?(JobNotificationService.signInNowAction)
        try await waitUntil("signed in") { h.session(.aire).isLoggedIn && h.backend(.aire).loginCalls.count == 2 }
        #expect(h.backend(.aire).loginCalls.last?.password == ReconnectHarness.saved)
        #expect(h.model.autoReconnect.budget == PushBudget(), "the user's own sign-in starts automatic sign-in over")
    }

    @Test("Back at the Mac during a retry wait: the next push goes at once (hardware input after 5 minutes without)")
    func backAtTheMac() async throws {
        let start = at(2026, 12, 1, 10, 0)
        let h = try ReconnectHarness(away: true, start: start)
        defer { h.stop() }
        try await h.start()
        h.backend(.aire).enqueueLogin(.failure(LoginFailure(error: .duoNotApproved("not approved"), duo: .unanswered)))
        h.idle.value = 600
        try await h.drop(.aire)
        try await h.waitForChain()
        #expect(h.backend(.aire).loginCalls.count == 1)
        h.clock.advance(120)
        h.model.considerAutomaticSignIn()
        await settle()
        #expect(h.backend(.aire).loginCalls.count == 1, "still waiting out R")
        // Input from the hardware: a return, and someone at the Mac.
        h.idle.value = 2
        h.presence.value = true
        h.model.considerAutomaticSignIn()
        try await waitUntil("pushed on return") { h.backend(.aire).loginCalls.count == 2 && h.session(.aire).isLoggedIn }
    }

    @Test("A return is not banked: once the user has left, the next push waits out R even when what held it back clears")
    func returnNotBanked() async throws {
        let h = try ReconnectHarness(away: true, start: at(2026, 12, 1, 10, 0))
        defer { h.stop() }
        try await h.start()
        h.backend(.aire).enqueueLogin(.failure(LoginFailure(error: .duoNotApproved("not approved"), duo: .unanswered)))
        h.idle.value = 600
        try await h.drop(.aire)
        try await h.waitForChain()
        #expect(h.backend(.aire).loginCalls.count == 1)
        // Back at the Mac 2 minutes later, but the old session still
        // answers its check (as a network that is down would hold it too):
        // no helper runs.
        h.clock.advance(120)
        h.backend(.aire).setMasterState(.answers)
        h.idle.value = 2
        h.presence.value = true
        h.model.considerAutomaticSignIn()
        try await waitUntil("looked at the old session") { h.backend(.aire).masterChecks > 0 && !h.model.isAnyLoginActive }
        await settle()
        #expect(h.backend(.aire).loginCalls.count == 1, "the old session answers: nothing signed in yet")
        #expect(h.model.autoReconnect.returnWaiver)
        // They leave; a minute later the old session is gone.
        h.idle.value = 600
        h.presence.value = false
        h.backend(.aire).setMasterState(.gone)
        h.clock.advance(60)
        h.model.considerAutomaticSignIn()
        await settle()
        #expect(h.backend(.aire).loginCalls.count == 1, "nobody there: R stands")
        // At the end of R it goes, as it would have anyway.
        h.clock.advance(15 * 60)
        h.model.considerAutomaticSignIn()
        try await waitUntil("pushed after R") { h.backend(.aire).loginCalls.count == 2 }
    }

    @Test("The retry wait chosen on the card spaces the pushes")
    func retryWaitSpacing() async throws {
        let start = at(2026, 12, 1, 10, 0)
        let h = try ReconnectHarness(away: true, start: start)
        defer { h.stop() }
        h.model.retryWaitMinutes = 5
        try await h.start()
        h.backend(.aire).enqueueLogin(.failure(LoginFailure(error: .duoNotApproved("not approved"), duo: .unanswered)))
        try await h.drop(.aire)
        try await h.waitForChain()
        #expect(h.model.reconnectNext(for: .aire) == .nextTry(start.addingTimeInterval(5 * 60), .pushUnanswered))
        h.clock.advance(5 * 60 + 1)
        h.model.considerAutomaticSignIn()
        try await waitUntil("second push after R") { h.backend(.aire).loginCalls.count == 2 }
    }
}
