import HPCCore
import Foundation
import Testing
@testable import AIREMonitorApp

// The automatic sign-in's policy, as a pure value: quiet hours, the push
// budget, the one gate (`mayStartAutomaticPush`), its transitions and its
// wording — and a long simulated timeline that checks no sequence of
// drops, unanswered and declined pushes, quiet hours, network outages,
// relaunches and manual sign-ins ever lets more pushes through than the
// budget allows.

private let london: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Europe/London")!
    return calendar
}()

/// A wall-clock time in London.
private func at(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, second: Int = 0) -> Date {
    london.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))!
}

/// An instant in UTC (for the DST days, where wall clocks repeat or skip).
private func utc(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
}

private func away(_ now: Date, quiet: QuietHours = .standard, present: Bool = false, network: Bool = true,
                  password: AutoReconnectPolicy.Context.SavedPassword = .usable, keychain: Bool = false,
                  readInFlight: Bool = false, busy: Bool = false) -> AutoReconnectPolicy.Context {
    AutoReconnectPolicy.Context(
        now: now, mode: .alsoWhileAway, quietHours: quiet, calendar: london,
        isUserPresent: present, isNetworkAvailable: network, savedPassword: password,
        keychainNeedsUser: keychain, isKeychainReadInFlight: readInFlight, isAnyLoginActive: busy
    )
}

private func present(_ now: Date, present: Bool = true, network: Bool = true, busy: Bool = false) -> AutoReconnectPolicy.Context {
    AutoReconnectPolicy.Context(now: now, mode: .whilePresent, calendar: london, isUserPresent: present, isNetworkAvailable: network, isAnyLoginActive: busy)
}

@Suite("Quiet hours")
struct QuietHoursTests {
    @Test("00:00 to 08:00: in from midnight, out from 08:00")
    func plainWindow() {
        let quiet = QuietHours.standard
        #expect(quiet.contains(at(2026, 12, 1, 0, 0), calendar: london))
        #expect(quiet.contains(at(2026, 12, 1, 7, 59), calendar: london))
        #expect(!quiet.contains(at(2026, 12, 1, 8, 0), calendar: london))
        #expect(!quiet.contains(at(2026, 12, 1, 23, 59), calendar: london))
        #expect(quiet.end(after: at(2026, 12, 1, 3, 0), calendar: london) == at(2026, 12, 1, 8, 0))
        #expect(quiet.end(after: at(2026, 12, 1, 9, 0), calendar: london) == nil)
    }

    @Test("A window across midnight (23:30 to 07:00) ends the next morning")
    func wrappingWindow() {
        let quiet = QuietHours(isEnabled: true, start: 23 * 60 + 30, end: 7 * 60)
        #expect(!quiet.contains(at(2026, 12, 1, 23, 29), calendar: london))
        #expect(quiet.contains(at(2026, 12, 1, 23, 30), calendar: london))
        #expect(quiet.contains(at(2026, 12, 2, 3, 0), calendar: london))
        #expect(quiet.contains(at(2026, 12, 2, 6, 59), calendar: london))
        #expect(!quiet.contains(at(2026, 12, 2, 7, 0), calendar: london))
        #expect(!quiet.contains(at(2026, 12, 2, 12, 0), calendar: london))
        #expect(quiet.end(after: at(2026, 12, 1, 23, 45), calendar: london) == at(2026, 12, 2, 7, 0))
        #expect(quiet.end(after: at(2026, 12, 2, 3, 0), calendar: london) == at(2026, 12, 2, 7, 0))
    }

    @Test("Equal ends, or switched off, mean no quiet time at all")
    func emptyWindows() {
        let equal = QuietHours(isEnabled: true, start: 8 * 60, end: 8 * 60)
        let off = QuietHours(isEnabled: false, start: 0, end: 8 * 60)
        for quiet in [equal, off] {
            #expect(!quiet.isEffective)
            for hour in 0..<24 {
                #expect(!quiet.contains(at(2026, 12, 1, hour, 0), calendar: london))
            }
            #expect(quiet.end(after: at(2026, 12, 1, 8, 0), calendar: london) == nil)
        }
    }

    @Test("Out-of-range minutes wrap into the day")
    func clamping() {
        let quiet = QuietHours(isEnabled: true, start: -30, end: 24 * 60 + 60)
        #expect(quiet.start == 23 * 60 + 30)
        #expect(quiet.end == 60)
        #expect(QuietHours.clockText(7 * 60 + 5) == "07:05")
    }

    @Test("Spring forward: 00:00 to 08:00 lasts seven hours, and a skipped end time ends at the next real one")
    func springForward() {
        // 29 March 2026: London goes from 01:00 GMT straight to 02:00 BST.
        let quiet = QuietHours.standard
        #expect(quiet.contains(utc(2026, 3, 29, 0, 30), calendar: london))
        #expect(quiet.end(after: utc(2026, 3, 29, 0, 30), calendar: london) == utc(2026, 3, 29, 7, 0))
        #expect(quiet.contains(utc(2026, 3, 29, 6, 59), calendar: london))
        #expect(!quiet.contains(utc(2026, 3, 29, 7, 0), calendar: london))
        // 01:30 does not exist that day: the window ends at 02:00 BST.
        let skipped = QuietHours(isEnabled: true, start: 0, end: 90)
        #expect(skipped.end(after: utc(2026, 3, 29, 0, 30), calendar: london) == utc(2026, 3, 29, 1, 0))
    }

    @Test("Fall back: 00:00 to 08:00 lasts nine hours, and a repeated end time ends at its first occurrence after now")
    func fallBack() {
        // 25 October 2026: London goes from 02:00 BST back to 01:00 GMT.
        let quiet = QuietHours.standard
        #expect(quiet.contains(utc(2026, 10, 24, 23, 0)))
        #expect(quiet.end(after: utc(2026, 10, 24, 23, 30), calendar: london) == utc(2026, 10, 25, 8, 0))
        #expect(quiet.contains(utc(2026, 10, 25, 7, 59), calendar: london))
        #expect(!quiet.contains(utc(2026, 10, 25, 8, 0), calendar: london))
        // 01:30 happens twice: in the first 01:xx (BST) it ends at the first
        // 01:30, in the second (GMT) at the second, never a day later.
        let repeated = QuietHours(isEnabled: true, start: 0, end: 90)
        #expect(repeated.end(after: utc(2026, 10, 25, 0, 10), calendar: london) == utc(2026, 10, 25, 0, 30))
        #expect(repeated.end(after: utc(2026, 10, 25, 1, 10), calendar: london) == utc(2026, 10, 25, 1, 30))
    }

    @Test("Quiet-hours clock strings come from a plain type, usable off the main actor (the menu's away line is built there)")
    func clockStrings() {
        // Deliberately not on the main actor: Swift 6.1 rejects a call to a
        // SwiftUI view's static from here, which CI's compiler enforces.
        #expect(QuietHours.localClock(7 * 60 + 5, calendar: londonEnGB) == "07:05")
        #expect(london.component(.hour, from: QuietHours.date(forMinute: 23 * 60 + 30, calendar: london)) == 23)
        let line = MenuBarAwaySignIn(budget: PushBudget(), quietHours: .standard, waiting: [], now: at(2026, 12, 1, 12, 0), calendar: londonEnGB)
        #expect(line.text == "Away sign-in on · quiet hours 00:00–08:00")
    }

    @Test("Preferences without quiet hours, or with odd ones, decode to the default")
    func decoding() throws {
        let old = try JSONDecoder().decode(AppPreferences.self, from: Data(#"{"username":"u"}"#.utf8))
        #expect(old.quietHours == .standard)
        #expect(!old.reconnectWhileAway)
        #expect(old.reconnectAutomatically)
        let partial = try JSONDecoder().decode(AppPreferences.self, from: Data(#"{"quietHours":{"start":1410,"end":"x"}}"#.utf8))
        #expect(partial.quietHours == QuietHours(isEnabled: true, start: 1410, end: 8 * 60))
        var changed = AppPreferences()
        changed.reconnectWhileAway = true
        changed.quietHours = QuietHours(isEnabled: false, start: 23 * 60 + 30, end: 7 * 60)
        let roundTrip = try JSONDecoder().decode(AppPreferences.self, from: JSONEncoder().encode(changed))
        #expect(roundTrip.reconnectWhileAway)
        #expect(roundTrip.quietHours == changed.quietHours)
    }
}

private extension QuietHours {
    func contains(_ date: Date) -> Bool { contains(date, calendar: london) }
}

@Suite("Push budget")
struct PushBudgetTests {
    private let t0 = at(2026, 12, 1, 10, 0)

    @Test("Unanswered pushes wait 15 min, then 45 min; the third stops; a reset starts over")
    func spacing() {
        var budget = PushBudget()
        #expect(budget.nextPushNotBefore == .distantPast)
        budget.pushUnanswered(at: t0)
        #expect(budget.nextPushNotBefore == t0.addingTimeInterval(15 * 60))
        budget.pushUnanswered(at: t0.addingTimeInterval(20 * 60))
        #expect(budget.nextPushNotBefore == t0.addingTimeInterval(65 * 60))
        budget.pushUnanswered(at: t0.addingTimeInterval(70 * 60))
        #expect(budget.stop == .unanswered)
        #expect(budget.nextPushNotBefore == nil)
        budget.reset()
        #expect(budget == PushBudget())
    }

    @Test("Declined stops at once; a later unanswered push changes nothing")
    func declined() {
        var budget = PushBudget()
        budget.stop(.declined)
        budget.pushUnanswered(at: t0)
        #expect(budget.stop == .declined)
        #expect(budget.unansweredInARow == 0)
    }

    @Test("It survives a relaunch, and odd files still stop")
    func persistence() throws {
        var budget = PushBudget()
        budget.pushUnanswered(at: t0)
        let decoded = try JSONDecoder().decode(PushBudget.self, from: JSONEncoder().encode(budget))
        #expect(decoded == budget)
        let unknownStop = try JSONDecoder().decode(PushBudget.self, from: Data(#"{"stop":"something-new"}"#.utf8))
        #expect(unknownStop.stop == .declined)
        let countOnly = try JSONDecoder().decode(PushBudget.self, from: Data(#"{"unansweredInARow":7}"#.utf8))
        #expect(countOnly.stop == .unanswered)
        let empty = try JSONDecoder().decode(PushBudget.self, from: Data("{}".utf8))
        #expect(empty == PushBudget())
        var approved = PushBudget()
        approved.pushUnanswered(at: t0, approved: true)
        #expect(try JSONDecoder().decode(PushBudget.self, from: JSONEncoder().encode(approved)) == approved)
        // More approved strikes than strikes, or a "last" without any: clamped.
        let odd = try JSONDecoder().decode(PushBudget.self, from: Data(#"{"unansweredInARow":1,"lastUnansweredAt":0,"approvedButFailed":5,"lastStrikeApproved":true}"#.utf8))
        #expect(odd.approvedButFailed == 1)
        #expect(odd.lastStrikeApproved)
        let none = try JSONDecoder().decode(PushBudget.self, from: Data(#"{"lastStrikeApproved":true}"#.utf8))
        #expect(!none.lastStrikeApproved)
    }

    @Test("A budget field of the wrong shape makes the record unreadable; the stricter of two budgets wins")
    func strictBudget() throws {
        for json in [
            #"{"unansweredInARow":"x"}"#,
            #"{"stop":5}"#,
            #"{"lastUnansweredAt":"yesterday"}"#,
            #"{"approvedButFailed":true}"#,
            #"{"lastStrikeApproved":"yes"}"#,
            "7",
        ] {
            #expect(throws: (any Error).self, "\(json)") {
                _ = try JSONDecoder().decode(PushBudget.self, from: Data(json.utf8))
            }
        }
        var one = PushBudget()
        one.pushUnanswered(at: t0)
        var two = PushBudget()
        two.pushUnanswered(at: t0)
        two.pushUnanswered(at: t0.addingTimeInterval(60))
        var stopped = PushBudget()
        stopped.stop(.cancelled)
        var later = PushBudget()
        later.pushUnanswered(at: t0.addingTimeInterval(600))
        #expect(PushBudget.stricter(one, two) == two)
        #expect(PushBudget.stricter(two, one) == two)
        // A stop and the other's strikes: both kept.
        let stoppedTwo = PushBudget.stricter(two, stopped)
        #expect(stoppedTwo.stop == .cancelled && stoppedTwo.unansweredInARow == 2)
        #expect(PushBudget.stricter(stopped, PushBudget()) == stopped)
        #expect(PushBudget.stricter(PushBudget(), one) == one)
        #expect(PushBudget.stricter(one, later) == later)
        #expect(PushBudget.unreadable.stop == .stateUnreadable)
        #expect(PushBudget.unreadable.nextPushNotBefore == nil)
        var policy = AutoReconnectPolicy(budget: one)
        policy.adoptStricterBudget(stopped)
        #expect(policy.budget.stop == .cancelled && policy.budget.unansweredInARow == 1)
    }

    @Test("The state file keeps the budget, the intents and an automatic sign-in in flight; unreadable intents mean no relaunch drop")
    func stateFile() throws {
        var state = AutoConnectState()
        state.budget.pushUnanswered(at: t0)
        state.intents["aire"] = .init(route: .rashJump, username: "u", signedInAt: t0, droppedAt: nil, controlPath: "/tmp/ctl/aire.sock")
        state.automaticSignInSince = t0
        let decoded = try JSONDecoder().decode(AutoConnectState.self, from: JSONEncoder().encode(state))
        #expect(decoded == state)
        let broken = try JSONDecoder().decode(AutoConnectState.self, from: Data(#"{"intents":{"aire":{"route":42}}}"#.utf8))
        #expect(broken.intents.isEmpty)
        // A file from before the socket was recorded: the intent reads, with
        // no socket (so it never counts as a drop at launch).
        let older = try JSONDecoder().decode(
            AutoConnectState.self,
            from: Data(#"{"intents":{"aire":{"route":"rashJump","username":"u","signedInAt":0}}}"#.utf8)
        )
        #expect(older.intents["aire"]?.controlPath == nil)
        #expect(older.intents["aire"]?.username == "u")
        #expect(older.automaticSignInSince == nil)
    }
}

@Suite("Automatic sign-in record on disk")
struct AutoConnectStoreTests {
    private let t0 = at(2026, 12, 1, 10, 0)

    private func temporaryRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hpc-auto-connect-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("No file loads fresh; a file that is there but cannot be read loads stopped, never refilled")
    func failsClosed() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AutoConnectStore(projectRoot: root.path)
        #expect(store.load() == AutoConnectState())
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".runtime"), withIntermediateDirectories: true)
        for contents in ["", "{", "[1,2]", #"{"budget": 5}"#, #"{"budget": {"unansweredInARow": "x"}}"#, #"{"automaticSignInSince": "soon"}"#] {
            try Data(contents.utf8).write(to: store.url)
            let loaded = store.load()
            #expect(loaded.budget.stop == .stateUnreadable, "\(contents)")
            #expect(loaded.intents.isEmpty)
            #expect(FileManager.default.fileExists(atPath: store.url.path), "left in place, so a relaunch reads the same")
        }
        // A file that cannot be read at all.
        try Data("{}".utf8).write(to: store.url)
        chmod(store.url.path, 0)
        #expect(store.load().budget.stop == .stateUnreadable)
        // A save replaces it.
        var state = AutoConnectState()
        state.budget.pushUnanswered(at: t0)
        try store.save(state)
        #expect(store.load() == state)
        // Intents of the wrong shape only mean "no drop at launch".
        try Data(#"{"intents": 7}"#.utf8).write(to: store.url)
        #expect(store.load() == AutoConnectState())
    }

    @Test("Two records merge field by field: any stop (the stricter reason), the most strikes, the latest strike, requests blocked if either")
    func mergeFieldByField() {
        // The review's example: per user {2 strikes, 10:00}, the checkout
        // {1 strike, 12:00}; a launch at 12:05 waits 3R from 12:00.
        var user = PushBudget()
        user.pushUnanswered(at: at(2026, 12, 2, 9, 30))
        user.pushUnanswered(at: at(2026, 12, 2, 10, 0))
        var checkout = PushBudget()
        checkout.pushUnanswered(at: at(2026, 12, 2, 12, 0))
        for merged in [PushBudget.stricter(user, checkout), PushBudget.stricter(checkout, user)] {
            #expect(merged.unansweredInARow == 2)
            #expect(merged.lastUnansweredAt == at(2026, 12, 2, 12, 0))
            #expect(merged.nextPushNotBefore(retryWait: 15 * 60) == at(2026, 12, 2, 12, 45))
            var policy = AutoReconnectPolicy(budget: merged)
            policy.sessionDropped(.aire, at: at(2026, 12, 2, 12, 5))
            #expect(policy.mayStartAutomaticPush(for: .aire, in: away(at(2026, 12, 2, 12, 5))) == .blocked(.pushBudget, until: at(2026, 12, 2, 12, 45)))
            #expect(policy.mayStartAutomaticPush(for: .aire, in: away(at(2026, 12, 2, 12, 44))) != .allowed)
            #expect(policy.mayStartAutomaticPush(for: .aire, in: away(at(2026, 12, 2, 12, 45))) == .allowed)
        }
        // The same through the two records at launch.
        var userState = AutoConnectState()
        userState.budget = user
        var rootState = AutoConnectState()
        rootState.budget = checkout
        let launched = AutoConnectStore.merged(root: rootState, user: userState).budget
        #expect(launched.unansweredInARow == 2 && launched.lastUnansweredAt == at(2026, 12, 2, 12, 0))
        // Stops: the stricter reason, whichever side.
        let reasons: [PushBudget.Stop] = [.unanswered, .stateUnreadable, .cancelled, .declined]
        for first in reasons {
            for second in reasons {
                var a = PushBudget()
                a.stop(first)
                var b = PushBudget()
                b.stop(second)
                b.blockRequests()
                let merged = PushBudget.stricter(a, b)
                #expect(merged.stop == (first.strictness >= second.strictness ? first : second))
                #expect(merged.requestsBlocked)
            }
        }
        // Random records: never less strict than either, in any field.
        var rng = LCG(state: 99)
        for _ in 0..<500 {
            func random() -> PushBudget {
                var budget = PushBudget()
                for _ in 0..<rng.int(0...3) {
                    budget.pushUnanswered(at: t0.addingTimeInterval(TimeInterval(rng.int(0...7200))), approved: rng.chance(30))
                }
                if rng.chance(25) {
                    budget.stop(reasons[rng.int(0...3)])
                }
                if rng.chance(20) {
                    budget.blockRequests()
                }
                return budget
            }
            let a = random(), b = random()
            let merged = PushBudget.stricter(a, b)
            for side in [a, b] {
                #expect(merged.unansweredInARow >= side.unansweredInARow)
                #expect((merged.lastUnansweredAt ?? .distantPast) >= (side.lastUnansweredAt ?? .distantPast))
                if let stop = side.stop {
                    #expect((merged.stop?.strictness ?? -1) >= stop.strictness)
                }
                #expect(!side.requestsBlocked || merged.requestsBlocked)
                for minutes in PushBudget.retryWaitChoices {
                    let wait = TimeInterval(minutes * 60)
                    switch (merged.nextPushNotBefore(retryWait: wait), side.nextPushNotBefore(retryWait: wait)) {
                    case (nil, _):
                        break
                    case (let mine?, let theirs?):
                        #expect(mine >= theirs)
                    case (_?, nil):
                        Issue.record("the merge may push where \(side) may not")
                    }
                }
            }
        }
    }

    @Test("The per-user record and the checkout's merge to the stricter: a checkout never refills the budget")
    func mergedRecords() throws {
        var requested = AutoConnectState()
        requested.requestedSignInSince = t0
        requested.lastRequestAcceptedAt = t0
        let decoded = try JSONDecoder().decode(AutoConnectState.self, from: JSONEncoder().encode(requested))
        #expect(decoded == requested)
        var later = AutoConnectState()
        later.lastRequestAcceptedAt = t0.addingTimeInterval(60)
        let both = AutoConnectStore.merged(root: requested, user: later)
        #expect(both.lastRequestAcceptedAt == t0.addingTimeInterval(60))
        #expect(both.requestedSignInSince == t0)
        var root = AutoConnectState()
        root.intents["aire"] = .init(route: .directVPN, username: "u", signedInAt: t0, droppedAt: nil, controlPath: "/tmp/ctl/a.sock")
        var user = AutoConnectState()
        user.budget.stop(.declined)
        user.keychainDenied = true
        user.automaticSignInSince = t0
        let merged = AutoConnectStore.merged(root: root, user: user)
        #expect(merged.budget.stop == .declined)
        #expect(merged.keychainDenied)
        #expect(merged.automaticSignInSince == t0)
        #expect(merged.intents == root.intents, "intents belong to the checkout")
        var strike = AutoConnectState()
        strike.budget.pushUnanswered(at: t0)
        #expect(AutoConnectStore.merged(root: strike, user: AutoConnectState()).budget.unansweredInARow == 1)
        #expect(AutoConnectStore.merged(root: AutoConnectState(), user: strike).budget.unansweredInARow == 1)
        let folder = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(AutoConnectStore(userDirectory: folder).url.lastPathComponent == "push_budget.json")
    }

    @Test("The per-user folder is 0700 before the per-user record is written into it, whoever made it first")
    func privateFolderMode() throws {
        let parent = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: parent) }
        // Made by an older build's instance guard, with the default mode.
        let existing = parent.appendingPathComponent("existing", isDirectory: true)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try AutoConnectStore(userDirectory: existing).save(AutoConnectState())
        #expect(try FileManager.default.attributesOfItem(atPath: existing.path)[.posixPermissions] as? Int == 0o700)
        let record = existing.appendingPathComponent("push_budget.json").path
        #expect(try FileManager.default.attributesOfItem(atPath: record)[.posixPermissions] as? Int == 0o600)
        // Not there yet: made 0700.
        let fresh = parent.appendingPathComponent("fresh/LeedsHPCMonitor", isDirectory: true)
        try AutoConnectStore(userDirectory: fresh).save(AutoConnectState())
        #expect(try FileManager.default.attributesOfItem(atPath: fresh.path)[.posixPermissions] as? Int == 0o700)
        // Every store answers the no-prompt read itself (no default).
        #expect(EmptyCredentialStore().password(for: "x", allowingUI: false) == .success(nil))
    }

    @Test("The app creates .runtime 0700 and writes the record 0600, leaving no temporary file")
    func modes() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AutoConnectStore(projectRoot: root.path)
        try store.save(AutoConnectState())
        try store.save(AutoConnectState())
        let runtime = root.appendingPathComponent(".runtime").path
        #expect(try FileManager.default.attributesOfItem(atPath: runtime)[.posixPermissions] as? Int == 0o700)
        #expect(try FileManager.default.attributesOfItem(atPath: store.url.path)[.posixPermissions] as? Int == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: runtime).filter { $0.hasSuffix(".tmp") }.isEmpty)
    }
}

@Suite("Duo push evidence")
struct DuoPushTests {
    @Test("The last HPC-DUO line of a helper's output is its report")
    func parsing() {
        let output = "HPC-STATUS: starting\nHPC-DUO: none (jump host)\nauth_ok|x\nHPC-DUO: declined (AIRE)\n"
        #expect(DuoPush.reported(in: output) == .declined)
        #expect(DuoPush.reported(in: "HPC-DUO: unanswered (Calder)") == .unanswered)
        #expect(DuoPush.reported(in: "HPC-DUO: banana (Calder)") == .unknown)
        #expect(DuoPush.reported(in: "HPC-STATUS: connected") == nil)
    }

    @Test("Legs combine: a refusal over a missed push over an approval over none")
    func combining() {
        #expect(DuoPush.combined([.approved, .unanswered]) == .unanswered)
        #expect(DuoPush.combined([.none, .approved]) == .approved)
        #expect(DuoPush.combined([.unanswered, .declined]) == .declined)
        #expect(DuoPush.combined([.none, .unproven]) == .unproven)
        #expect(DuoPush.combined([.none, .none]) == .none)
        #expect(DuoPush.combined([]) == .none)
    }

    @Test("Without a report, only exits that precede Duo prove no push; exit 15 is unknown")
    func inference() {
        for code: Int32 in [2, 3, 4, 13] {
            #expect(DuoPush.inferred(exitCode: code, isJumpLeg: false, sawDuoPrompt: true) == .none, "\(code)")
        }
        #expect(DuoPush.inferred(exitCode: 5, isJumpLeg: false, sawDuoPrompt: false) == .none)
        #expect(DuoPush.inferred(exitCode: 5, isJumpLeg: true, sawDuoPrompt: false) == .unproven)
        #expect(DuoPush.inferred(exitCode: 15, isJumpLeg: false, sawDuoPrompt: false) == .unknown)
        #expect(DuoPush.inferred(exitCode: 124, isJumpLeg: false, sawDuoPrompt: true) == .unanswered)
        #expect(DuoPush.inferred(exitCode: 124, isJumpLeg: false, sawDuoPrompt: false) == .unproven)
        #expect(DuoPush.inferred(exitCode: 255, isJumpLeg: false, sawDuoPrompt: false) == .unproven)
        #expect(DuoPush.inferred(exitCode: 143, isJumpLeg: false, sawDuoPrompt: true) == .unproven)
        #expect(DuoPush.inferred(from: .duoNotApproved("x"), sawDuoPrompt: true) == .unknown)
        #expect(DuoPush.inferred(from: .passwordRejected("x"), sawDuoPrompt: false) == .none)
        #expect(DuoPush.inferred(from: .loginTimedOut("x"), sawDuoPrompt: true) == .unanswered)
    }

    @Test("A leg's result: its report, else its exit and progress")
    func legResult() {
        let reported = ProcessResult(stdout: "HPC-STATUS: password sent (AIRE)\nHPC-DUO: unanswered (AIRE)", stderr: "", exitCode: 15)
        #expect(MonitorService.duoPush(of: reported, isJumpLeg: false, sawDuoPrompt: true) == .unanswered)
        let oldSuccess = ProcessResult(stdout: "HPC-STATUS: password sent (AIRE)\nHPC-STATUS: connected to AIRE", stderr: "", exitCode: 0)
        #expect(MonitorService.duoPush(of: oldSuccess, isJumpLeg: false, sawDuoPrompt: true) == .approved)
        let reused = ProcessResult(stdout: "HPC-STATUS: reusing the existing AIRE session", stderr: "", exitCode: 0)
        #expect(MonitorService.duoPush(of: reused, isJumpLeg: false, sawDuoPrompt: false) == .none)
        let oldFifteen = ProcessResult(stdout: "", stderr: "declined", exitCode: 15)
        #expect(MonitorService.duoPush(of: oldFifteen, isJumpLeg: true, sawDuoPrompt: true) == .unknown)
    }

    @Test("The master's pid comes from ssh -O check's answer")
    func masterPID() {
        #expect(MonitorService.masterPID(inCheckOutput: "Master running (pid=4242)\r\n") == 4242)
        #expect(MonitorService.masterPID(inCheckOutput: "Control socket connect: No such file") == nil)
        #expect(MonitorService.masterPID(inCheckOutput: "Master running (pid=1)") == nil)
    }
}

@Suite("Automatic sign-in gate")
struct AutoReconnectGateTests {
    private let t0 = at(2026, 12, 1, 10, 0)

    private func dropped(_ id: ClusterID = .aire, at date: Date? = nil) -> AutoReconnectPolicy {
        var policy = AutoReconnectPolicy()
        policy.sessionDropped(id, at: date ?? t0)
        return policy
    }

    @Test("While away: a drop outside quiet hours signs in at once, with nobody at the Mac")
    func awayAllowed() {
        #expect(dropped().mayStartAutomaticPush(for: .aire, in: away(t0)) == .allowed)
        #expect(dropped().mayStartAutomaticPush(for: .aire, in: away(t0, present: true)) == .allowed)
    }

    @Test("While away: never in quiet hours, even with someone at the Mac; due when they end")
    func quietHours() {
        let night = at(2026, 12, 1, 3, 0)
        let policy = dropped(at: night)
        #expect(policy.mayStartAutomaticPush(for: .aire, in: away(night, present: true)) == .blocked(.quietHours, until: at(2026, 12, 1, 8, 0)))
        #expect(policy.decide(away(night)) == .init(start: [], nextCheck: at(2026, 12, 1, 8, 0), nextAttempt: at(2026, 12, 1, 8, 0)))
        #expect(policy.mayStartAutomaticPush(for: .aire, in: away(at(2026, 12, 1, 8, 0))) == .allowed)
        let off = QuietHours(isEnabled: false, start: 0, end: 8 * 60)
        #expect(policy.mayStartAutomaticPush(for: .aire, in: away(night, quiet: off)) == .allowed)
    }

    @Test("While present: only with someone at the Mac and a network, quiet hours or not")
    func presentGate() {
        let night = at(2026, 12, 1, 3, 0)
        let policy = dropped(at: night)
        #expect(policy.mayStartAutomaticPush(for: .aire, in: present(night)) == .allowed)
        #expect(policy.mayStartAutomaticPush(for: .aire, in: present(night, present: false)) == .blocked(.away, until: nil))
        #expect(policy.mayStartAutomaticPush(for: .aire, in: present(night, network: false)) == .blocked(.network, until: nil))
    }

    @Test("Table: what blocks a push, and until when")
    func table() {
        let policy = dropped()
        let cases: [(String, AutoReconnectPolicy.Context, AutoReconnectPolicy.Gate)] = [
            ("another sign-in runs", away(t0, busy: true), .blocked(.signingIn, until: nil)),
            ("no saved password", away(t0, password: .missing), .blocked(.noSavedPassword, until: nil)),
            ("saved password rejected", away(t0, password: .rejected), .blocked(.passwordRejected, until: nil)),
            ("no network", away(t0, network: false), .blocked(.network, until: nil)),
            ("Keychain needs the user, nobody there", away(t0, keychain: true), .blocked(.keychain, until: nil)),
            ("Keychain needs the user, who is there", away(t0, present: true, keychain: true), .allowed),
            ("a Keychain read is still out, someone there", away(t0, present: true, readInFlight: true), .blocked(.keychain, until: nil)),
            ("24 h after the drop", away(t0.addingTimeInterval(24 * 3600)), .blocked(.gaveUp, until: nil))
        ]
        for (name, context, gate) in cases {
            #expect(policy.mayStartAutomaticPush(for: .aire, in: context) == gate, "\(name)")
        }
        #expect(policy.mayStartAutomaticPush(for: .calder, in: away(t0)) == .blocked(.notDropped, until: nil))
    }

    @Test("A budget wait that ends in quiet hours runs on until they end")
    func budgetIntoQuietHours() {
        var policy = AutoReconnectPolicy()
        let late = at(2026, 12, 1, 23, 50)
        policy.sessionDropped(.aire, at: late)
        policy.attemptStarted(.aire, at: late)
        policy.record(.duoNotApproved, for: .aire, automatic: true, at: late, duo: .unanswered, mode: .alsoWhileAway)
        // +15 min is 00:05: inside 00:00-08:00.
        #expect(policy.mayStartAutomaticPush(for: .aire, in: away(late)) == .blocked(.quietHours, until: at(2026, 12, 2, 8, 0)))
        #expect(policy.nextStep(for: .aire, in: away(late), isSigningIn: false) == .quietHoursUntil(at(2026, 12, 2, 8, 0)))
    }
}

@Suite("Automatic sign-in transitions")
struct AutoReconnectTransitionTests {
    private let t0 = at(2026, 12, 1, 10, 0)

    private func attempt(_ policy: inout AutoReconnectPolicy, _ id: ClusterID, at date: Date, outcome: LoginOutcome, duo: DuoPush,
                         mode: AutoReconnectPolicy.Mode = .alsoWhileAway) {
        policy.attemptStarted(id, at: date)
        policy.record(outcome, for: id, automatic: true, at: date, duo: duo, mode: mode)
    }

    /// An automatic attempt of `id` charged with `outcome`/`duo`, as the app
    /// records it for a late success.
    private func charged(_ policy: inout AutoReconnectPolicy, _ id: ClusterID, at date: Date, outcome: LoginOutcome = .failed,
                         duo: DuoPush = .approved, identity: String = "aire-socket") -> AutoReconnectPolicy.ChargedAttempt {
        policy.attemptStarted(id, at: date)
        let before = policy.budget
        policy.record(outcome, for: id, automatic: true, at: date, duo: duo, mode: .alsoWhileAway)
        return AutoReconnectPolicy.ChargedAttempt(at: date, identity: identity, budgetBefore: before, budgetAfter: policy.budget)
    }

    @Test("A late success takes back exactly its attempt's charge, for the identity it signed in, and nothing once anything changed since")
    func lateSuccessTakesBackOnlyItsCharge() {
        var policy = AutoReconnectPolicy()
        policy.sessionDropped(.aire, at: t0)
        let charge = charged(&policy, .aire, at: t0)
        #expect(policy.budget.unansweredInARow == 1)
        // Another identity (an edited account, a terminal's own sign-in):
        // nothing.
        var other = policy
        let took1 = other.lateSuccess(.aire, of: charge, identity: "someone-else", at: t0.addingTimeInterval(60))
        #expect(!took1)
        #expect(other.budget == charge.budgetAfter)
        // Nothing since: exactly the charge comes off; a quick drop puts it back.
        var same = policy
        let took2 = same.lateSuccess(.aire, of: charge, identity: "aire-socket", at: t0.addingTimeInterval(60))
        #expect(took2)
        #expect(same.budget == charge.budgetBefore)
        same.sessionDropped(.aire, at: t0.addingTimeInterval(120))
        #expect(same.budget.unansweredInARow == 1)
        // A cancel since: it stands, nothing taken back.
        var cancelled = policy
        cancelled.userCancelledEverything(at: t0.addingTimeInterval(30))
        let took3 = cancelled.lateSuccess(.aire, of: charge, identity: "aire-socket", at: t0.addingTimeInterval(60))
        #expect(!took3)
        #expect(cancelled.budget.stop == .cancelled)
        #expect(cancelled.budget.unansweredInARow == 1)
        // Another strike since: neither comes off.
        var twice = policy
        twice.sessionDropped(.calder, at: t0)
        _ = charged(&twice, .calder, at: t0.addingTimeInterval(300), duo: .unanswered)
        let took4 = twice.lateSuccess(.aire, of: charge, identity: "aire-socket", at: t0.addingTimeInterval(360))
        #expect(!took4)
        #expect(twice.budget.unansweredInARow == 2)
        // The pause the charge alone caused (the third strike) goes with it.
        var paused = AutoReconnectPolicy()
        paused.sessionDropped(.aire, at: t0)
        unansweredAt(&paused, t0)
        unansweredAt(&paused, t0.addingTimeInterval(900))
        let third = charged(&paused, .aire, at: t0.addingTimeInterval(3600), duo: .unanswered)
        #expect(paused.budget.stop == .unanswered)
        let took5 = paused.lateSuccess(.aire, of: third, identity: "aire-socket", at: t0.addingTimeInterval(3660))
        #expect(took5)
        #expect(paused.budget.stop == nil)
        #expect(paused.budget.unansweredInARow == 2)
    }

    @Test("The review's sequence (away, R = 5): AIRE charged at 14:04, Calder declined at 14:09, AIRE found live at 14:11: the decline stands and Calder gets no push")
    func lateSuccessNeverLiftsALaterDecline() {
        let start = at(2026, 12, 1, 14, 0)
        func ctx(_ minutes: Double) -> AutoReconnectPolicy.Context {
            var context = away(start.addingTimeInterval(minutes * 60))
            context.retryWait = 5 * 60
            return context
        }
        var policy = AutoReconnectPolicy()
        policy.sessionDropped(.aire, at: start)
        let aire = charged(&policy, .aire, at: start.addingTimeInterval(4 * 60))
        policy.sessionDropped(.calder, at: start.addingTimeInterval(4 * 60))
        #expect(policy.mayStartAutomaticPush(for: .calder, in: ctx(9)) == .allowed)
        attempt(&policy, .calder, at: start.addingTimeInterval(9 * 60), outcome: .duoNotApproved, duo: .declined)
        #expect(policy.budget.stop == .declined)
        let took6 = policy.lateSuccess(.aire, of: aire, identity: "aire-socket", at: start.addingTimeInterval(11 * 60))
        #expect(!took6)
        #expect(policy.budget.stop == .declined)
        for minutes: Double in [11, 12.5, 60, 1440] {
            #expect(policy.mayStartAutomaticPush(for: .calder, in: ctx(minutes)) == .blocked(.budgetStopped(.declined), until: nil))
        }
    }

    private func unansweredAt(_ policy: inout AutoReconnectPolicy, _ date: Date) {
        attempt(&policy, .aire, at: date, outcome: .duoNotApproved, duo: .unanswered)
    }

    @Test("A declined push (or one that ended for no known reason) stops every cluster until the user signs in")
    func declinedStops() {
        for evidence in [DuoPush.declined, .unknown] {
            var policy = AutoReconnectPolicy()
            policy.sessionDropped(.aire, at: t0)
            policy.sessionDropped(.calder, at: t0)
            attempt(&policy, .aire, at: t0, outcome: .duoNotApproved, duo: evidence)
            #expect(policy.budget.stop == .declined, "\(evidence)")
            for id in [ClusterID.aire, .calder] {
                #expect(policy.mayStartAutomaticPush(for: id, in: away(t0.addingTimeInterval(86_000))) == .blocked(.budgetStopped(.declined), until: nil))
                #expect(policy.nextStep(for: id, in: away(t0), isSigningIn: false) == .waiting(.pushDeclined))
            }
            // The user signs Calder in: the budget starts over, AIRE may go.
            policy.record(.succeeded(passwordVerified: true), for: .calder, automatic: false, at: t0, mode: .alsoWhileAway)
            #expect(policy.budget == PushBudget())
            #expect(policy.mayStartAutomaticPush(for: .aire, in: away(t0)) == .allowed)
        }
    }

    @Test("Unanswered, unprovable and approved-but-failed pushes each spend one of the three")
    func strikes() {
        var policy = AutoReconnectPolicy()
        policy.sessionDropped(.aire, at: t0)
        attempt(&policy, .aire, at: t0, outcome: .duoNotApproved, duo: .unanswered)
        #expect(policy.mayStartAutomaticPush(for: .aire, in: away(t0)) == .blocked(.pushBudget, until: t0.addingTimeInterval(15 * 60)))
        #expect(policy.nextStep(for: .aire, in: away(t0), isSigningIn: false) == .nextTry(t0.addingTimeInterval(15 * 60), .pushUnanswered))
        let t1 = t0.addingTimeInterval(15 * 60)
        attempt(&policy, .aire, at: t1, outcome: .timedOut, duo: .unproven)
        #expect(policy.mayStartAutomaticPush(for: .aire, in: away(t1)) == .blocked(.pushBudget, until: t1.addingTimeInterval(45 * 60)))
        let t2 = t1.addingTimeInterval(45 * 60)
        attempt(&policy, .aire, at: t2, outcome: .failed, duo: .approved)
        #expect(policy.budget.stop == .unanswered)
        // One of the three was approved: not "unanswered" in the wording.
        #expect(policy.nextStep(for: .aire, in: away(t2), isSigningIn: false) == .waiting(.pushesWithoutSession(3)))
    }

    @Test("While away, an approved push after which the sign-in failed is a strike, worded as what it was")
    func approvedButFailedAway() {
        var policy = AutoReconnectPolicy()
        policy.sessionDropped(.aire, at: t0)
        attempt(&policy, .aire, at: t0, outcome: .failed, duo: .approved)
        #expect(policy.budget.unansweredInARow == 1)
        #expect(policy.budget.lastStrikeApproved)
        #expect(policy.plan(of: .aire)?.lastSetback == .failedAfterApproval)
        #expect(policy.nextStep(for: .aire, in: away(t0), isSigningIn: false) == .nextTry(t0.addingTimeInterval(15 * 60), .failedAfterApproval))
        // The next strike, unanswered, is worded as that.
        let t1 = t0.addingTimeInterval(15 * 60)
        attempt(&policy, .aire, at: t1, outcome: .duoNotApproved, duo: .unanswered)
        #expect(policy.nextStep(for: .aire, in: away(t1), isSigningIn: false) == .nextTry(t1.addingTimeInterval(45 * 60), .pushUnanswered))
    }

    @Test("Only a sign-in that got a push approved, or a manual one, resets the count")
    func resets() {
        var policy = AutoReconnectPolicy()
        policy.sessionDropped(.aire, at: t0)
        policy.sessionDropped(.calder, at: t0)
        attempt(&policy, .aire, at: t0, outcome: .duoNotApproved, duo: .unanswered)
        // Calder reused a master that survived: no push, no reset.
        let later = t0.addingTimeInterval(15 * 60)
        attempt(&policy, .calder, at: later, outcome: .succeeded(passwordVerified: false), duo: .none)
        #expect(policy.budget.unansweredInARow == 1)
        attempt(&policy, .aire, at: later, outcome: .succeeded(passwordVerified: true), duo: .approved)
        #expect(policy.budget == PushBudget())
    }

    @Test("Push-free failures back off 150 s, 5, 10, 20, then 30 min, for a day; wake retries at once")
    func pushFreeBackoff() {
        var policy = AutoReconnectPolicy()
        policy.sessionDropped(.aire, at: t0)
        var now = t0
        for wait in [150.0, 300, 600, 1200, 1800, 1800] {
            attempt(&policy, .aire, at: now, outcome: .failed, duo: .none)
            #expect(policy.budget == PushBudget())
            #expect(policy.mayStartAutomaticPush(for: .aire, in: away(now)) == .blocked(.retryLater(.noConnection), until: now.addingTimeInterval(wait)))
            now = now.addingTimeInterval(wait)
        }
        // A wake: brought forward, but to no less than 2 minutes after the
        // last attempt started.
        attempt(&policy, .aire, at: now, outcome: .failed, duo: .none)
        policy.connectivityChanged(at: now.addingTimeInterval(60), mode: .alsoWhileAway)
        #expect(policy.mayStartAutomaticPush(for: .aire, in: away(now.addingTimeInterval(60))) == .blocked(.retryLater(.noConnection), until: now.addingTimeInterval(120)))
        #expect(policy.mayStartAutomaticPush(for: .aire, in: away(now.addingTimeInterval(120))) == .allowed)
        // A day after the drop it waits for the user.
        policy.expire(at: t0.addingTimeInterval(24 * 3600), mode: .alsoWhileAway)
        #expect(policy.state(of: .aire) == .suspended)
        #expect(policy.nextStep(for: .aire, in: away(t0.addingTimeInterval(24 * 3600)), isSigningIn: false) == .waiting(.gaveUp))
    }

    @Test("A flapping network brings retries forward at most 3 times an hour, never within 2 minutes of the last")
    func flappingNetwork() {
        func run(flapping: Bool) -> [Date] {
            var policy = AutoReconnectPolicy()
            policy.sessionDropped(.aire, at: t0)
            var starts: [Date] = []
            var now = t0
            while now < t0.addingTimeInterval(3600) {
                if flapping {
                    // A VPN reconnecting in a loop: a change every 10 s.
                    policy.connectivityChanged(at: now, mode: .alsoWhileAway)
                }
                if policy.mayStartAutomaticPush(for: .aire, in: away(now)) == .allowed {
                    starts.append(now)
                    attempt(&policy, .aire, at: now, outcome: .failed, duo: .none)
                }
                now = now.addingTimeInterval(10)
            }
            return starts
        }
        let calm = run(flapping: false)
        let flapping = run(flapping: true)
        #expect(flapping.count <= calm.count + AutoReconnectPolicy.earlyRetriesPerHour, "\(flapping.count) attempts vs \(calm.count)")
        for (first, second) in zip(flapping, flapping.dropFirst()) {
            #expect(second.timeIntervalSince(first) >= AutoReconnectPolicy.earlyRetrySpacing)
        }
        #expect(flapping.count < 20, "not several a minute")
    }

    @Test("Clusters queued behind a push that went unanswered never push on their own later")
    func queuedBehind() {
        // Both dropped at once; AIRE's push goes unanswered; Calder was
        // queued behind it and never ran.
        var policy = AutoReconnectPolicy()
        policy.sessionDropped(.aire, at: t0)
        policy.sessionDropped(.calder, at: t0)
        policy.attemptStarted(.aire, at: t0)
        policy.attemptStarted(.calder, at: t0)
        let end = t0.addingTimeInterval(180)
        policy.record(.duoNotApproved, for: .aire, automatic: true, at: end, duo: .unanswered, mode: .alsoWhileAway)
        policy.notAttempted(.calder, at: end, mode: .alsoWhileAway)
        // Ten minutes later (where the old sweep sent Calder off) nothing
        // may start; the next push of either waits for the budget.
        let tenMinutes = end.addingTimeInterval(600)
        policy.sweepLostAttempts(at: tenMinutes, uptime: 600, mode: .alsoWhileAway)
        #expect(policy.decide(away(tenMinutes)) == .init(start: [], nextCheck: end.addingTimeInterval(15 * 60), nextAttempt: end.addingTimeInterval(15 * 60)))
        #expect(policy.decide(away(end.addingTimeInterval(15 * 60))).start == [.aire, .calder])
        #expect(policy.plan(of: .calder)?.attempts == 0, "Calder never ran, so no attempt is spent")
    }

    @Test("While present: a push problem stops every cluster, the ones queued behind included, until the user signs in")
    func presentHoldsAll() {
        for (evidence, stop) in [(DuoPush.unanswered, PushBudget.Stop.unanswered), (.unproven, .unanswered), (.declined, .declined), (.unknown, .declined)] {
            var policy = AutoReconnectPolicy()
            policy.sessionDropped(.aire, at: t0)
            policy.sessionDropped(.calder, at: t0)
            policy.attemptStarted(.aire, at: t0)
            policy.attemptStarted(.calder, at: t0)
            policy.record(.duoNotApproved, for: .aire, automatic: true, at: t0, duo: evidence)
            policy.notAttempted(.calder, at: t0)
            #expect(policy.budget.stop == stop, "\(evidence)")
            let later = t0.addingTimeInterval(3600)
            policy.sweepLostAttempts(at: later, uptime: 3600)
            #expect(policy.decide(present(later)).start.isEmpty, "\(evidence)")
            for id in [ClusterID.aire, .calder] {
                #expect(policy.mayStartAutomaticPush(for: id, in: present(later)) == .blocked(.budgetStopped(stop), until: nil))
            }
            let expected: ReconnectNext = stop == .declined ? .waiting(.pushDeclined) : .waiting(.pushUnanswered)
            #expect(policy.nextStep(for: .calder, in: present(later), isSigningIn: false) == expected, "\(evidence)")
            // The user signs AIRE in: the budget starts over, Calder may go.
            policy.record(.succeeded(passwordVerified: true), for: .aire, automatic: false, at: later)
            #expect(policy.decide(present(later)).start == [.calder])
        }
    }

    @Test("Switching \"Also while I'm away\" off never lets a push through that the budget holds (and on again keeps a present-mode stop)")
    func modeSwitchKeepsTheBudget() {
        // Declined while away, then the mode goes off with the user there.
        var declined = AutoReconnectPolicy()
        declined.sessionDropped(.aire, at: t0)
        attempt(&declined, .aire, at: t0, outcome: .duoNotApproved, duo: .declined)
        #expect(declined.mayStartAutomaticPush(for: .aire, in: present(t0.addingTimeInterval(1200))) == .blocked(.budgetStopped(.declined), until: nil))
        // One unanswered while away: at the Mac the 15-minute wait still holds.
        var waiting = AutoReconnectPolicy()
        waiting.sessionDropped(.aire, at: t0)
        attempt(&waiting, .aire, at: t0, outcome: .duoNotApproved, duo: .unanswered)
        let fiveMinutes = t0.addingTimeInterval(300)
        #expect(waiting.mayStartAutomaticPush(for: .aire, in: present(fiveMinutes)) == .blocked(.pushBudget, until: t0.addingTimeInterval(15 * 60)))
        #expect(waiting.nextStep(for: .aire, in: present(fiveMinutes), isSigningIn: false) == .nextTry(t0.addingTimeInterval(15 * 60), .pushUnanswered))
        #expect(waiting.nextStep(for: .aire, in: present(fiveMinutes, present: false), isSigningIn: false) == .whenYouAreBack)
        #expect(waiting.decide(present(fiveMinutes)).nextCheck == t0.addingTimeInterval(15 * 60))
        // Unanswered at the Mac, then the mode goes on (and the app
        // relaunches): still stopped.
        var stopped = AutoReconnectPolicy()
        stopped.sessionDropped(.aire, at: t0)
        attempt(&stopped, .aire, at: t0, outcome: .duoNotApproved, duo: .unanswered, mode: .whilePresent)
        let relaunched = AutoReconnectPolicy(budget: try! JSONDecoder().decode(PushBudget.self, from: JSONEncoder().encode(stopped.budget)))
        var again = relaunched
        again.sessionDropped(.aire, at: t0)
        #expect(again.mayStartAutomaticPush(for: .aire, in: away(t0.addingTimeInterval(3600))) == .blocked(.budgetStopped(.unanswered), until: nil))
    }

    @Test("While present: an approved push after which the sign-in failed is retried, a few times, for that cluster only")
    func approvedButFailedPresent() {
        var policy = AutoReconnectPolicy()
        policy.sessionDropped(.aire, at: t0)
        policy.sessionDropped(.calder, at: t0)
        attempt(&policy, .aire, at: t0, outcome: .failed, duo: .approved, mode: .whilePresent)
        #expect(policy.budget == PushBudget())
        #expect(policy.state(of: .aire) == .pending(attempts: 1, notBefore: t0.addingTimeInterval(150)))
        #expect(policy.state(of: .calder) == .pending(attempts: 0, notBefore: t0))
        #expect(policy.nextStep(for: .aire, in: present(t0), isSigningIn: false) == .nextTry(t0.addingTimeInterval(150), .failedAfterApproval))
        #expect(policy.nextStep(for: .aire, in: present(t0, present: false), isSigningIn: false) == .whenYouAreBack)
        var now = t0
        for _ in 0..<2 {
            now = now.addingTimeInterval(150)
            attempt(&policy, .aire, at: now, outcome: .failed, duo: .approved, mode: .whilePresent)
        }
        #expect(policy.state(of: .aire) == .suspended)
        #expect(policy.nextStep(for: .aire, in: present(now), isSigningIn: false) == .waiting(.attemptsUsedUp))
        // A jump leg approved, then its own check failed: the same.
        var jump = AutoReconnectPolicy()
        jump.sessionDropped(.aire, at: t0)
        attempt(&jump, .aire, at: t0, outcome: .jumpHostFailed, duo: .approved, mode: .whilePresent)
        #expect(jump.state(of: .aire) == .pending(attempts: 1, notBefore: t0.addingTimeInterval(150)))
    }

    @Test("While present: a timed retry says when it comes while someone is there, and \"when you're back\" otherwise")
    func presentRetryWording() {
        var policy = AutoReconnectPolicy()
        policy.sessionDropped(.aire, at: t0)
        attempt(&policy, .aire, at: t0, outcome: .failed, duo: .none, mode: .whilePresent)
        #expect(policy.nextStep(for: .aire, in: present(t0), isSigningIn: false) == .nextTry(t0.addingTimeInterval(150), .noConnection))
        #expect(policy.nextStep(for: .aire, in: present(t0, present: false), isSigningIn: false) == .whenYouAreBack)
        var old = AutoReconnectPolicy()
        old.sessionDropped(.aire, at: t0)
        old.attemptStarted(.aire, at: t0)
        old.oldSessionStillOpen(.aire, at: t0)
        #expect(old.nextStep(for: .aire, in: present(t0), isSigningIn: false) == .oldSessionClosing)
        var queued = AutoReconnectPolicy()
        queued.sessionDropped(.aire, at: t0)
        queued.attemptStarted(.aire, at: t0)
        queued.notAttempted(.aire, at: t0)
        #expect(queued.nextStep(for: .aire, in: present(t0), isSigningIn: false) == .nextTry(t0.addingTimeInterval(150), nil))
    }

    @Test("A sign-in the user started is what the card says, even for a cluster that waits for them")
    func userSignInWording() {
        var policy = AutoReconnectPolicy()
        policy.sessionDropped(.aire, at: t0)
        attempt(&policy, .aire, at: t0, outcome: .duoNotApproved, duo: .declined, mode: .whilePresent)
        #expect(policy.nextStep(for: .aire, in: present(t0), isSigningIn: false) == .waiting(.pushDeclined))
        var busy = present(t0)
        busy.isAnyLoginActive = true
        #expect(policy.nextStep(for: .aire, in: busy, isSigningIn: true) == .signingIn)
        var held = AutoReconnectPolicy()
        held.sessionDropped(.aire, at: t0)
        held.attemptStarted(.aire, at: t0)
        held.keychainUnavailable(.aire, at: t0, mode: .whilePresent, denied: true)
        #expect(held.nextStep(for: .aire, in: busy, isSigningIn: true) == .signingIn)
        #expect(held.nextStep(for: .aire, in: present(t0), isSigningIn: false) == .waiting(.keychain))
    }

    @Test("The next cluster of a running automatic sign-in is asked again: a stop, quiet hours or presence since hold it back")
    func continueGate() {
        var policy = AutoReconnectPolicy()
        policy.sessionDropped(.aire, at: t0)
        policy.sessionDropped(.calder, at: t0)
        policy.attemptStarted(.aire, at: t0)
        policy.attemptStarted(.calder, at: t0)
        // Nothing changed: Calder goes, even though the chain itself counts
        // as a sign-in under way and the Keychain wait is over for it.
        var busy = away(t0, keychain: true, readInFlight: true, busy: true)
        busy.isUserPresent = false
        #expect(policy.mayContinueAutomaticSignIn(of: .calder, in: busy) == .allowed)
        // AIRE's push ended for no known reason: everything stops.
        var stopped = policy
        stopped.record(.failed, for: .aire, automatic: true, at: t0, duo: .unknown, mode: .alsoWhileAway)
        #expect(stopped.mayContinueAutomaticSignIn(of: .calder, in: away(t0, busy: true)) == .blocked(.budgetStopped(.declined), until: nil))
        // AIRE took until midnight: quiet hours began.
        let midnight = at(2026, 12, 2, 0, 1)
        var late = AutoReconnectPolicy()
        late.sessionDropped(.aire, at: at(2026, 12, 1, 23, 55))
        late.sessionDropped(.calder, at: at(2026, 12, 1, 23, 55))
        late.attemptStarted(.aire, at: at(2026, 12, 1, 23, 55))
        late.attemptStarted(.calder, at: at(2026, 12, 1, 23, 55))
        late.record(.failed, for: .aire, automatic: true, at: midnight, duo: DuoPush.none, mode: .alsoWhileAway)
        #expect(late.mayContinueAutomaticSignIn(of: .calder, in: away(midnight, busy: true)) == .blocked(.quietHours, until: at(2026, 12, 2, 8, 0)))
        // At the Mac: the user left meanwhile.
        #expect(policy.mayContinueAutomaticSignIn(of: .calder, in: present(t0, present: false)) == .blocked(.away, until: nil))
    }

    @Test("While present: a rash leg that failed before Duo (no push) is retried like any push-free failure")
    func presentPushFreeJumpFailure() {
        var policy = AutoReconnectPolicy()
        policy.sessionDropped(.aire, at: t0)
        policy.attemptStarted(.aire, at: t0)
        policy.record(.jumpHostFailed, for: .aire, automatic: true, at: t0, duo: DuoPush.none)
        #expect(policy.state(of: .aire) == .pending(attempts: 1, notBefore: t0.addingTimeInterval(150)))
    }

    @Test("A push of the user's own sign-in counts too: declined or cancelled stops, unanswered strikes (and stops at the Mac)")
    func manualPushes() {
        // Declined, with no automatic plan anywhere (Renew all, say).
        var declined = AutoReconnectPolicy()
        declined.record(.duoNotApproved, for: .aire, automatic: false, at: t0, duo: .declined, mode: .alsoWhileAway)
        #expect(declined.budget.stop == .declined)
        declined.sessionDropped(.calder, at: t0)
        #expect(declined.mayStartAutomaticPush(for: .calder, in: away(t0)) == .blocked(.budgetStopped(.declined), until: nil))
        #expect(declined.mayStartAutomaticPush(for: .calder, in: present(t0)) == .blocked(.budgetStopped(.declined), until: nil))
        // Cancelled.
        var cancelled = AutoReconnectPolicy()
        cancelled.record(.cancelled, for: .aire, automatic: false, at: t0, duo: .unproven, mode: .whilePresent)
        #expect(cancelled.budget.stop == .cancelled)
        // Unanswered: a strike while away, a stop at the Mac.
        var awayStrike = AutoReconnectPolicy()
        awayStrike.record(.timedOut, for: .aire, automatic: false, at: t0, duo: .unanswered, mode: .alsoWhileAway)
        #expect(awayStrike.budget.unansweredInARow == 1)
        #expect(awayStrike.budget.stop == nil)
        var presentStop = AutoReconnectPolicy()
        presentStop.record(.timedOut, for: .aire, automatic: false, at: t0, duo: .unanswered, mode: .whilePresent)
        #expect(presentStop.budget.stop == .unanswered)
        // No push (or the password's own problem): nothing.
        var plain = AutoReconnectPolicy()
        plain.sessionDropped(.calder, at: t0)
        plain.record(.failed, for: .calder, automatic: false, at: t0, duo: DuoPush.none, mode: .alsoWhileAway)
        plain.record(.passwordExpired, for: .calder, automatic: false, at: t0, duo: .unknown, mode: .alsoWhileAway)
        #expect(plain.budget == PushBudget())
        #expect(plain.state(of: .calder) == .pending(attempts: 0, notBefore: t0))
    }

    @Test("Cancel sign-in stops automatic sign-in in either mode, dropped clusters or not; a quit with a helper running is a strike")
    func cancelAndQuit() {
        var policy = AutoReconnectPolicy()
        policy.sessionDropped(.aire, at: t0)
        policy.attemptStarted(.aire, at: t0)
        policy.userCancelledEverything(at: t0)
        #expect(policy.budget.stop == .cancelled)
        #expect(policy.state(of: .aire) == .pending(attempts: 1, notBefore: t0))
        #expect(policy.mayStartAutomaticPush(for: .aire, in: present(t0)) == .blocked(.budgetStopped(.cancelled), until: nil))
        #expect(policy.nextStep(for: .aire, in: present(t0), isSigningIn: false) == .waiting(.cancelled))

        var nothingDropped = AutoReconnectPolicy()
        nothingDropped.userCancelledEverything(at: t0)
        #expect(nothingDropped.budget.stop == .cancelled)

        var quitting = AutoReconnectPolicy()
        quitting.automaticSignInLost(at: t0, mode: .alsoWhileAway)
        #expect(quitting.budget.unansweredInARow == 1)
        #expect(quitting.budget.stop == nil)
        // At the Mac a lost push stops everything, as a reported one does.
        var quittingPresent = AutoReconnectPolicy()
        quittingPresent.automaticSignInLost(at: t0, mode: .whilePresent)
        #expect(quittingPresent.budget.unansweredInARow == 1)
        #expect(quittingPresent.budget.stop == .unanswered)
    }

    @Test("The user's own sign-in taking a cluster first refunds the automatic attempt")
    func superseded() {
        var policy = AutoReconnectPolicy()
        policy.sessionDropped(.aire, at: t0)
        policy.attemptStarted(.aire, at: t0)
        policy.superseded(.aire, at: t0)
        #expect(policy.state(of: .aire) == .pending(attempts: 0, notBefore: t0))
        #expect(policy.mayStartAutomaticPush(for: .aire, in: present(t0, busy: true)) == .blocked(.signingIn, until: nil))
    }

    @Test("Only an attempt whose helper ran is a lost push, and only after 10 minutes awake: none before its helper, none for time asleep")
    func lostAttemptsNeedAHelperAndAwakeTime() {
        for mode in [AutoReconnectPolicy.Mode.whilePresent, .alsoWhileAway] {
            // Asleep through the check of the old session: no helper ran.
            var checking = AutoReconnectPolicy()
            checking.sessionDropped(.aire, at: t0)
            checking.attemptStarted(.aire, at: t0)
            checking.sweepLostAttempts(at: t0.addingTimeInterval(3600), uptime: 30, mode: mode)
            #expect(checking.budget == PushBudget(), "\(mode): no push could have gone out")
            #expect(checking.state(of: .aire) == .pending(attempts: 0, notBefore: t0.addingTimeInterval(3600)), "no try spent")
            // A helper ran, then the Mac slept: an hour on the wall clock is
            // 5 minutes awake.
            var slept = AutoReconnectPolicy()
            slept.sessionDropped(.aire, at: t0)
            slept.attemptStarted(.aire, at: t0)
            slept.helperStarted(.aire, uptime: 100)
            slept.sweepLostAttempts(at: t0.addingTimeInterval(3600), uptime: 400, mode: mode)
            #expect(slept.budget == PushBudget(), "\(mode)")
            #expect(slept.state(of: .aire) == .attempting(attempts: 1, since: t0))
            slept.sweepLostAttempts(at: t0.addingTimeInterval(3700), uptime: 700, mode: mode)
            #expect(slept.budget.unansweredInARow == 1, "\(mode): 10 minutes awake")
        }
    }

    @Test("A lost attempt counts as a push in either mode, and stops everything at the Mac; one still queued or running is never swept")
    func lostAttempts() {
        var policy = AutoReconnectPolicy()
        policy.sessionDropped(.aire, at: t0)
        policy.attemptStarted(.aire, at: t0)
        policy.helperStarted(.aire, uptime: 1000)
        policy.sweepLostAttempts(at: t0.addingTimeInterval(3600), uptime: 4600, mode: .alsoWhileAway, stillRunning: [.aire])
        #expect(policy.state(of: .aire) == .attempting(attempts: 1, since: t0))
        policy.sweepLostAttempts(at: t0.addingTimeInterval(3600), uptime: 4600, mode: .alsoWhileAway)
        #expect(policy.budget.unansweredInARow == 1)
        #expect(policy.state(of: .aire) == .pending(attempts: 1, notBefore: t0.addingTimeInterval(3600)))
        var atTheMac = AutoReconnectPolicy()
        atTheMac.sessionDropped(.aire, at: t0)
        atTheMac.attemptStarted(.aire, at: t0)
        atTheMac.helperStarted(.aire, uptime: 0)
        atTheMac.sweepLostAttempts(at: t0.addingTimeInterval(3600), uptime: 3600)
        #expect(atTheMac.budget.unansweredInARow == 1)
        #expect(atTheMac.budget.stop == .unanswered, "as a push reported unanswered at the Mac")
        #expect(atTheMac.mayStartAutomaticPush(for: .aire, in: present(t0.addingTimeInterval(3700))) == .blocked(.budgetStopped(.unanswered), until: nil))
        #expect(policy.budget.stop == nil, "while away it is one strike of three")
    }

    @Test("One sign-in round that brought two clusters back and loses both quickly costs one strike, not two; separate rounds cost one each")
    func quickRedropPerRound() {
        var before = PushBudget()
        before.pushUnanswered(at: t0)
        func round(_ policy: inout AutoReconnectPolicy, at start: Date, ids: [ClusterID]) {
            for id in ids {
                policy.attemptStarted(id, at: start)
            }
            for (index, id) in ids.enumerated() {
                policy.record(.succeeded(passwordVerified: true), for: id, automatic: true, at: start.addingTimeInterval(TimeInterval(20 * (index + 1))), duo: .approved, mode: .alsoWhileAway)
            }
        }
        // One round signs both in; both are lost in one event.
        var one = AutoReconnectPolicy(budget: before)
        one.sessionDropped(.aire, at: t0.addingTimeInterval(3600))
        one.sessionDropped(.calder, at: t0.addingTimeInterval(3600))
        round(&one, at: t0.addingTimeInterval(7200), ids: [.aire, .calder])
        #expect(one.budget == PushBudget())
        one.sessionDropped(.aire, at: t0.addingTimeInterval(7200 + 160))
        one.sessionDropped(.calder, at: t0.addingTimeInterval(7200 + 160))
        #expect(one.budget.unansweredInARow == 2, "the strike the round wiped, plus one")
        // Two rounds, each lost quickly: one strike each.
        var two = AutoReconnectPolicy(budget: before)
        two.sessionDropped(.aire, at: t0.addingTimeInterval(3600))
        two.sessionDropped(.calder, at: t0.addingTimeInterval(3600))
        round(&two, at: t0.addingTimeInterval(7200), ids: [.aire])
        round(&two, at: t0.addingTimeInterval(7260), ids: [.calder])
        two.sessionDropped(.aire, at: t0.addingTimeInterval(7200 + 160))
        two.sessionDropped(.calder, at: t0.addingTimeInterval(7200 + 170))
        #expect(two.budget.unansweredInARow == 3)
        // A round whose second cluster came up late (a late success) is
        // still one round.
        var late = AutoReconnectPolicy()
        late.sessionDropped(.aire, at: t0)
        late.sessionDropped(.calder, at: t0)
        let start = t0.addingTimeInterval(3600)
        late.attemptStarted(.aire, at: start)
        late.attemptStarted(.calder, at: start)
        late.record(.succeeded(passwordVerified: true), for: .aire, automatic: true, at: start.addingTimeInterval(20), duo: .approved, mode: .alsoWhileAway)
        let beforeCharge = late.budget
        late.record(.failed, for: .calder, automatic: true, at: start.addingTimeInterval(60), duo: .approved, mode: .alsoWhileAway)
        let charge = AutoReconnectPolicy.ChargedAttempt(
            at: start.addingTimeInterval(60), identity: "calder-socket", budgetBefore: beforeCharge, budgetAfter: late.budget,
            chain: late.plan(of: .calder)?.lastAttemptAt
        )
        let took = late.lateSuccess(.calder, of: charge, identity: "calder-socket", at: start.addingTimeInterval(120))
        #expect(took)
        late.sessionDropped(.aire, at: start.addingTimeInterval(200))
        late.sessionDropped(.calder, at: start.addingTimeInterval(200))
        #expect(late.budget.unansweredInARow == 1, "one round, one strike")
        // The successes survive the record's round trip.
        var state = AutoConnectState()
        state.provisionalSuccesses = ["aire": .init(at: t0, budgetBefore: before, chain: t0)]
        let decoded = try? JSONDecoder().decode(AutoConnectState.self, from: JSONEncoder().encode(state))
        #expect(decoded?.provisionalSuccesses == state.provisionalSuccesses)
        // Two copies: the later success, the stricter budget it restores.
        var other = AutoConnectState()
        var worse = before
        worse.pushUnanswered(at: t0.addingTimeInterval(60))
        other.provisionalSuccesses = ["aire": .init(at: t0.addingTimeInterval(30), budgetBefore: worse, chain: t0.addingTimeInterval(30)),
                                      "calder": .init(at: t0, budgetBefore: before, chain: t0)]
        let merged = AutoConnectStore.merged(root: state, user: other).provisionalSuccesses
        #expect(merged["aire"]?.at == t0.addingTimeInterval(30))
        #expect(merged["aire"]?.budgetBefore == PushBudget.stricter(before, worse))
        #expect(merged["calder"] != nil)
    }

    @Test("A session that drops within 5 minutes of an automatic sign-in is a strike; one that stands confirms the success")
    func quickRedrop() {
        // An authenticate-then-die loop: approved, up two minutes, dropped.
        var policy = AutoReconnectPolicy()
        var now = t0
        policy.sessionDropped(.aire, at: now)
        for round in 1...3 {
            #expect(policy.mayStartAutomaticPush(for: .aire, in: away(now)) == .allowed, "round \(round)")
            attempt(&policy, .aire, at: now, outcome: .succeeded(passwordVerified: true), duo: .approved)
            now = now.addingTimeInterval(120)
            policy.sessionDropped(.aire, at: now)
            #expect(policy.budget.unansweredInARow == round)
            #expect(policy.budget.approvedButFailed == round)
            if let next = policy.budget.nextPushNotBefore, next > now {
                now = next
            }
        }
        #expect(policy.budget.stop == .unanswered, "three quick re-drops stop it")

        // A success starts the budget over at once, as before; a drop after
        // the window is a fresh start, and one within it brings the wiped
        // strikes back, plus one.
        var stable = AutoReconnectPolicy()
        stable.sessionDropped(.aire, at: t0)
        attempt(&stable, .aire, at: t0, outcome: .failed, duo: .unanswered)
        #expect(stable.budget.unansweredInARow == 1)
        let later = stable.budget.nextPushNotBefore ?? t0
        var quick = stable
        attempt(&stable, .aire, at: later, outcome: .succeeded(passwordVerified: true), duo: .approved)
        #expect(stable.budget == PushBudget())
        stable.confirmSuccesses(at: later.addingTimeInterval(300))
        stable.sessionDropped(.aire, at: later.addingTimeInterval(3600))
        #expect(stable.budget == PushBudget())
        attempt(&quick, .aire, at: later, outcome: .succeeded(passwordVerified: true), duo: .approved)
        quick.sessionDropped(.aire, at: later.addingTimeInterval(60))
        #expect(quick.budget.unansweredInARow == 2)
        // A stop since the success is never lifted by it.
        var stopped = AutoReconnectPolicy()
        stopped.sessionDropped(.aire, at: t0)
        attempt(&stopped, .aire, at: t0, outcome: .succeeded(passwordVerified: true), duo: .approved)
        stopped.userCancelledEverything(at: t0.addingTimeInterval(10))
        stopped.confirmSuccesses(at: t0.addingTimeInterval(600))
        #expect(stopped.budget.stop == .cancelled)
        // The user's own sign-in resets at once, as before.
        var manual = AutoReconnectPolicy()
        manual.sessionDropped(.aire, at: t0)
        attempt(&manual, .aire, at: t0, outcome: .failed, duo: .unanswered)
        manual.record(.succeeded(passwordVerified: true), for: .aire, automatic: false, at: t0, duo: .approved, mode: .alsoWhileAway)
        #expect(manual.budget == PushBudget())
    }

    @Test("A requested push lost to a quit or a crash is a strike and blocks further requests; none is taken while the record cannot be saved")
    func requestLost() {
        var whileAway = AutoReconnectPolicy()
        whileAway.requestLost(at: t0, mode: .alsoWhileAway)
        #expect(whileAway.budget.unansweredInARow == 1)
        #expect(whileAway.budget.requestsBlocked)
        #expect(whileAway.mayAcceptRequest(in: away(t0)) == .blocked)
        var atTheMac = AutoReconnectPolicy()
        atTheMac.requestLost(at: t0, mode: .whilePresent)
        #expect(atTheMac.budget.stop == .unanswered)
        var unsaved = away(t0)
        unsaved.isStateUnsaved = true
        #expect(AutoReconnectPolicy().mayAcceptRequest(in: unsaved) == .stateUnsaved)
        // The spacing comes back with the policy.
        let restored = AutoReconnectPolicy(lastRequestAcceptedAt: t0)
        #expect(restored.mayAcceptRequest(in: away(t0.addingTimeInterval(60))) == .tooSoon(until: t0.addingTimeInterval(120)))
    }

    @Test("The 10 minutes before quiet hours are looked at whole: a window shorter than that is never stepped over")
    func preQuietMarginWhole() {
        let short = QuietHours(isEnabled: true, start: 2 * 60, end: 2 * 60 + 5)
        var policy = AutoReconnectPolicy()
        policy.sessionDropped(.aire, at: at(2026, 12, 2, 1, 0))
        // 01:57: 02:00-02:05 lies inside the next 10 minutes.
        #expect(policy.mayStartAutomaticPush(for: .aire, in: away(at(2026, 12, 2, 1, 57), quiet: short))
            == .blocked(.quietHours, until: at(2026, 12, 2, 2, 5)))
        #expect(policy.mayStartAutomaticPush(for: .aire, in: away(at(2026, 12, 2, 1, 50), quiet: short))
            == .blocked(.quietHours, until: at(2026, 12, 2, 2, 5)))
        #expect(policy.mayStartAutomaticPush(for: .aire, in: away(at(2026, 12, 2, 1, 49), quiet: short)) == .allowed)
        #expect(policy.mayStartAutomaticPush(for: .aire, in: away(at(2026, 12, 2, 2, 5), quiet: short)) == .allowed)
        // Every window and minute: allowed only with no quiet minute in the
        // next 10 (counted independently, minute by minute).
        var rng = LCG(state: 5)
        for _ in 0..<400 {
            let quiet = QuietHours(isEnabled: true, start: rng.int(0...1439), end: rng.int(0...1439))
            let now = at(2026, 12, 2, 0, 0).addingTimeInterval(TimeInterval(rng.int(0...(2 * 1440)) * 60 + rng.int(0...59)))
            var fresh = AutoReconnectPolicy()
            fresh.sessionDropped(.aire, at: now.addingTimeInterval(-3600))
            let quietSoon = (0...10).contains { minutes in
                quiet.contains(now.addingTimeInterval(TimeInterval(minutes * 60)), calendar: london)
            } || quiet.contains(now, calendar: london)
            let gate = fresh.mayStartAutomaticPush(for: .aire, in: away(now, quiet: quiet))
            if quietSoon {
                #expect(gate != .allowed, "\(quiet) at \(now)")
            } else {
                #expect(gate == .allowed, "\(quiet) at \(now)")
            }
        }
    }

    @Test("Nothing automatic starts while the Mac sleeps or is in a dark wake")
    func asleep() {
        var policy = AutoReconnectPolicy()
        policy.sessionDropped(.aire, at: t0)
        var dark = away(t0)
        dark.isSystemAwake = false
        #expect(policy.mayStartAutomaticPush(for: .aire, in: dark) == .blocked(.asleep, until: nil))
        #expect(policy.nextStep(for: .aire, in: dark, isSigningIn: false) == .whenAwake)
        #expect(ReconnectNext.whenAwake.text(now: t0) == "signs in again once the Mac is awake")
        #expect(policy.mayStartAutomaticPush(for: .aire, in: away(t0)) == .allowed)
    }

    @Test("No automatic sign-in starts in the last 10 minutes before quiet hours: it waits for their end")
    func quietHoursLead() {
        var policy = AutoReconnectPolicy()
        let lateEvening = at(2026, 12, 1, 23, 52)
        policy.sessionDropped(.aire, at: lateEvening)
        #expect(policy.mayStartAutomaticPush(for: .aire, in: away(lateEvening)) == .blocked(.quietHours, until: at(2026, 12, 2, 8, 0)))
        #expect(policy.nextStep(for: .aire, in: away(lateEvening), isSigningIn: false) == .quietHoursUntil(at(2026, 12, 2, 8, 0)))
        let earlier = at(2026, 12, 1, 23, 49)
        var before = AutoReconnectPolicy()
        before.sessionDropped(.aire, at: earlier)
        #expect(before.mayStartAutomaticPush(for: .aire, in: away(earlier)) == .allowed)
    }

    @Test("A cluster the queue stopped before its turn takes the failed cluster's wait, in both modes")
    func notAttemptedTakesTheWait() {
        let wait = t0.addingTimeInterval(150)
        var away = AutoReconnectPolicy()
        away.sessionDropped(.calder, at: t0)
        away.attemptStarted(.calder, at: t0)
        away.notAttempted(.calder, at: t0, mode: .alsoWhileAway, notBefore: wait)
        #expect(away.plan(of: .calder)?.stage == .pending(notBefore: wait))
        #expect(away.plan(of: .calder)?.attempts == 0)
        var atTheMac = AutoReconnectPolicy()
        atTheMac.sessionDropped(.calder, at: t0)
        atTheMac.attemptStarted(.calder, at: t0)
        atTheMac.notAttempted(.calder, at: t0, mode: .whilePresent, notBefore: t0.addingTimeInterval(600))
        #expect(atTheMac.plan(of: .calder)?.stage == .pending(notBefore: t0.addingTimeInterval(600)))
        // Without a failed cluster's wait: as before.
        var plain = AutoReconnectPolicy()
        plain.sessionDropped(.calder, at: t0)
        plain.attemptStarted(.calder, at: t0)
        plain.notAttempted(.calder, at: t0, mode: .alsoWhileAway)
        #expect(plain.plan(of: .calder)?.stage == .pending(notBefore: t0))
    }

    @Test("An old session that still answers is waited for, not counted")
    func oldSessionOpen() {
        var policy = AutoReconnectPolicy()
        policy.sessionDropped(.aire, at: t0)
        policy.attemptStarted(.aire, at: t0)
        policy.oldSessionStillOpen(.aire, at: t0)
        #expect(policy.plan(of: .aire)?.attempts == 0)
        #expect(policy.mayStartAutomaticPush(for: .aire, in: away(t0)) == .blocked(.retryLater(.oldSessionOpen), until: t0.addingTimeInterval(30)))
        #expect(policy.nextStep(for: .aire, in: away(t0), isSigningIn: false) == .oldSessionClosing)
    }

    @Test("Looks that only check again (an old session, a record not saved) are no attempt time")
    func nextAttemptSkipsRechecks() {
        var policy = AutoReconnectPolicy()
        policy.sessionDropped(.aire, at: t0)
        policy.attemptStarted(.aire, at: t0)
        policy.oldSessionStillOpen(.aire, at: t0)
        let decision = policy.decide(away(t0))
        #expect(decision.nextCheck == t0.addingTimeInterval(30))
        #expect(decision.nextAttempt == nil)
        var unsaved = away(t0)
        unsaved.isStateUnsaved = true
        var fresh = AutoReconnectPolicy()
        fresh.sessionDropped(.aire, at: t0)
        let held = fresh.decide(unsaved)
        #expect(held.start.isEmpty)
        #expect(held.nextCheck == t0.addingTimeInterval(30))
        #expect(held.nextAttempt == nil)
    }

    @Test("An old session that cannot be told gone is looked at again, not counted, in both modes")
    func oldSessionUnchecked() {
        for mode in [AutoReconnectPolicy.Mode.whilePresent, .alsoWhileAway] {
            var policy = AutoReconnectPolicy()
            policy.sessionDropped(.aire, at: t0)
            policy.attemptStarted(.aire, at: t0)
            policy.oldSessionUnchecked(.aire, at: t0)
            let context = mode == .alsoWhileAway ? away(t0) : present(t0)
            #expect(policy.plan(of: .aire)?.attempts == 0)
            #expect(policy.plan(of: .aire)?.lastSetback == .oldSessionUnchecked)
            #expect(policy.mayStartAutomaticPush(for: .aire, in: context) == .blocked(.retryLater(.oldSessionUnchecked), until: t0.addingTimeInterval(30)))
            #expect(policy.nextStep(for: .aire, in: context, isSigningIn: false) == .oldSessionUnchecked)
            #expect(policy.budget.unansweredInARow == 0)
            // Nothing happens to a plan that is not attempting.
            var idle = AutoReconnectPolicy()
            idle.sessionDropped(.aire, at: t0)
            let before = idle
            idle.oldSessionUnchecked(.aire, at: t0)
            #expect(idle == before)
        }
    }

    @Test("A read that finds no saved password holds the cluster, in both modes, until a password is saved")
    func passwordMissingHolds() {
        for mode in [AutoReconnectPolicy.Mode.whilePresent, .alsoWhileAway] {
            var policy = AutoReconnectPolicy()
            policy.sessionDropped(.aire, at: t0)
            policy.attemptStarted(.aire, at: t0)
            policy.keychainUnavailable(.aire, at: t0, mode: mode, notFound: true)
            #expect(policy.plan(of: .aire)?.stage == .held(.passwordMissing))
            #expect(policy.plan(of: .aire)?.attempts == 0)
            let later = t0.addingTimeInterval(3600)
            let context = mode == .alsoWhileAway ? away(later) : present(later)
            #expect(policy.nextStep(for: .aire, in: context, isSigningIn: false) == .waiting(.passwordMissing))
            #expect(policy.mayStartAutomaticPush(for: .aire, in: context) == .blocked(.held(.passwordMissing), until: nil))
            policy.passwordSaved(at: later)
            #expect(policy.plan(of: .aire)?.stage == .pending(notBefore: later))
        }
    }

    @Test("A Keychain read that needs the user sends nothing and waits for them")
    func keychain() {
        var policy = AutoReconnectPolicy()
        policy.sessionDropped(.aire, at: t0)
        policy.attemptStarted(.aire, at: t0)
        policy.keychainUnavailable(.aire, at: t0, mode: .alsoWhileAway)
        #expect(policy.budget == PushBudget())
        #expect(policy.mayStartAutomaticPush(for: .aire, in: away(t0, keychain: true)) == .blocked(.keychain, until: nil))
        #expect(policy.nextStep(for: .aire, in: away(t0, keychain: true), isSigningIn: false) == .waiting(.keychain))
        #expect(policy.mayStartAutomaticPush(for: .aire, in: away(t0, present: true, keychain: true)) == .allowed)
        // Its prompt still up: no second read, even with someone there.
        #expect(policy.mayStartAutomaticPush(for: .aire, in: away(t0, present: true, keychain: true, readInFlight: true)) == .blocked(.keychain, until: nil))
        // Quiet hours do not hide it: nothing happens at 08:00 either.
        let night = at(2026, 12, 2, 2, 0)
        var nightly = AutoReconnectPolicy()
        nightly.sessionDropped(.aire, at: night)
        #expect(nightly.nextStep(for: .aire, in: away(night, keychain: true), isSigningIn: false) == .waiting(.keychain))
    }

    @Test("A Keychain prompt the user denies is not shown again by itself, in either mode; Allow later lets it go")
    func keychainDenied() {
        for mode in [AutoReconnectPolicy.Mode.alsoWhileAway, .whilePresent] {
            var policy = AutoReconnectPolicy()
            policy.sessionDropped(.aire, at: t0)
            policy.attemptStarted(.aire, at: t0)
            policy.keychainUnavailable(.aire, at: t0, mode: mode, denied: true)
            #expect(policy.state(of: .aire) == .suspended, "\(mode)")
            #expect(policy.plan(of: .aire)?.attempts == 0)
            #expect(policy.mayStartAutomaticPush(for: .aire, in: away(t0, present: true)) == .blocked(.held(.keychainDenied), until: nil))
            #expect(policy.nextStep(for: .aire, in: away(t0, present: true), isSigningIn: false) == .waiting(.keychain))
            policy.keychainAnswered(allowed: true, at: t0.addingTimeInterval(60))
            #expect(policy.state(of: .aire) == .pending(attempts: 0, notBefore: t0.addingTimeInterval(60)))
        }
        // A prompt that outlived its read and was then denied holds the
        // clusters waiting on it.
        var late = AutoReconnectPolicy()
        late.sessionDropped(.aire, at: t0)
        late.attemptStarted(.aire, at: t0)
        late.keychainUnavailable(.aire, at: t0, mode: .whilePresent)
        #expect(late.state(of: .aire) == .pending(attempts: 1, notBefore: t0.addingTimeInterval(600)))
        late.keychainAnswered(allowed: false, at: t0.addingTimeInterval(30))
        #expect(late.state(of: .aire) == .suspended)
    }

    @Test("While away a retry that would fall after the day is up is not promised: the day's end is the next check")
    func dayLimit() {
        var policy = AutoReconnectPolicy()
        policy.sessionDropped(.aire, at: t0)
        // The last failure 20 minutes before the day is up: the 30-minute
        // backoff would land after it.
        let lastTry = t0.addingTimeInterval(24 * 3600 - 20 * 60)
        for _ in 0..<5 {
            policy.attemptStarted(.aire, at: lastTry)
            policy.record(.failed, for: .aire, automatic: true, at: lastTry, duo: DuoPush.none, mode: .alsoWhileAway)
        }
        let giveUp = t0.addingTimeInterval(24 * 3600)
        #expect(policy.mayStartAutomaticPush(for: .aire, in: away(lastTry)) == .blocked(.gaveUp, until: giveUp))
        #expect(policy.nextStep(for: .aire, in: away(lastTry), isSigningIn: false) == .waiting(.gaveUp))
        #expect(policy.decide(away(lastTry)).nextCheck == giveUp)
    }
}

// The session settings' wording helpers (SessionsSettingsText) are statics, so
// main-actor isolated.
@MainActor
@Suite("Automatic sign-in wording")
struct AutoReconnectWordingTests {
    private let now = at(2026, 12, 1, 14, 0)

    @Test("Every next step reads as a plain phrase")
    func phrases() {
        let cases: [(ReconnectNext, String)] = [
            (.signInToContinue, "sign in to continue"),
            (.signingIn, "signing in…"),
            (.signingInAgain, "signing in again: approve the Duo push on your phone"),
            (.afterCurrentSignIn, "signs in again after the current sign-in"),
            (.whenYouAreBack, "signs in again when you're back"),
            (.whenNetworkReturns, "signs in again when the network is back"),
            (.oldSessionClosing, "signs in again once the old session has closed"),
            (.oldSessionUnchecked, "the old session could not be checked: looking again shortly"),
            (.quietHoursUntil(at(2026, 12, 2, 8, 0)), "signs in again at 08:00 (quiet hours)"),
            (.nextTry(at(2026, 12, 1, 14, 35), .pushUnanswered), "Duo push not answered, next try 14:35"),
            (.nextTry(at(2026, 12, 1, 14, 35), .noConnection), "could not connect, next try 14:35"),
            (.nextTry(at(2026, 12, 1, 14, 35), .failedAfterApproval), "sign-in failed after Duo approval, next try 14:35"),
            (.nextTry(at(2026, 12, 1, 14, 35), nil), "next try 14:35"),
            (.waiting(.pushDeclined), "waiting for you: push declined"),
            (.waiting(.pushUnanswered), "waiting for you: Duo push not answered"),
            (.waiting(.pushesUnanswered(3)), "waiting for you: 3 Duo pushes went unanswered"),
            (.waiting(.pushesWithoutSession(3)), "waiting for you: 3 Duo pushes in a row did not end in a session"),
            (.waiting(.pushesWithoutSession(1)), "waiting for you: a Duo push did not end in a session"),
            (.waiting(.cancelled), "waiting for you: sign-in cancelled"),
            (.waiting(.passwordRejected), "waiting for you: the saved password was rejected"),
            (.waiting(.keychain), "waiting for you: allow Keychain access"),
            (.waiting(.passwordMissing), "waiting for you: no saved password found"),
            (.waiting(.gaveUp), "waiting for you: automatic tries stop 24 h after a drop"),
            (.waiting(.attemptsUsedUp), "sign in to continue")
        ]
        for (next, text) in cases {
            #expect(next.text(now: now, calendar: londonEnGB) == text)
        }
        // Beyond the next day, the weekday is named.
        #expect(ReconnectNext.quietHoursUntil(at(2026, 12, 3, 8, 0)).text(now: now, calendar: londonEnGB).hasSuffix("08:00 (quiet hours)"))
        #expect(ReconnectNext.quietHoursUntil(at(2026, 12, 3, 8, 0)).text(now: now, calendar: londonEnGB) != "signs in again at 08:00 (quiet hours)")
    }

    @Test("The session bar, the menu and a drop found at launch say the same thing")
    func notes() {
        let drop = SessionDrop(at: at(2026, 12, 1, 13, 5), lasted: 3 * 3600 + 600)
        let note = SessionDropNote.make(drop: drop, next: .nextTry(at(2026, 12, 1, 14, 35), .pushUnanswered), now: now, calendar: londonEnGB)
        #expect(note.barText == "dropped \(note.when) · Duo push not answered, next try 14:35")
        #expect(note.lasted == "3 h 10 min")
        #expect(note.menuText == "Lasted 3 h 10 min · Duo push not answered, next try 14:35")
        let launch = SessionDropNote.make(drop: SessionDrop(at: now, lasted: nil, whileAppClosed: true), next: .signingInAgain, now: now)
        #expect(launch.when.hasPrefix("before "))
        #expect(launch.menuText == "Signing in again: approve the Duo push on your phone")
    }

    @Test("The drop notification states the real next step, and Connect when nothing happens by itself")
    func notification() {
        let quiet = JobNotificationService.sessionDroppedNotification(
            cluster: catalogProfile(.calder), lasted: 600, next: .quietHoursUntil(at(2026, 12, 2, 8, 0)), now: now, timestamp: "t"
        )
        #expect(quiet.body.hasPrefix("Signs in again at "))
        #expect(quiet.body.hasSuffix("(quiet hours)."))
        let manual = JobNotificationService.sessionDroppedNotification(cluster: catalogProfile(.aire), lasted: nil, next: .waiting(.pushDeclined), timestamp: "t")
        #expect(manual.body.contains("Connect"))
        let launch = JobNotificationService.sessionDroppedNotification(
            cluster: catalogProfile(.aire), lasted: nil, next: .signingInAgain, whileAppClosed: true, timestamp: "t"
        )
        #expect(launch.subtitle == "The SSH session ended while the app was not running")
        #expect(launch.body == "Signing in again: approve the Duo push on your phone.")
    }

    @Test("The card's footnote names the VPN limit on the direct route only")
    func footnotes() {
        let direct = SessionsSettingsText.reconnectFootnote(reconnectAutomatically: true, awayModeOn: true, passwordUsable: true, route: .directVPN)
        #expect(direct.contains("cannot sign in again once the VPN has expired; the rash route can"))
        let rash = SessionsSettingsText.reconnectFootnote(reconnectAutomatically: true, awayModeOn: true, passwordUsable: true, route: .rashJump)
        #expect(!rash.contains("VPN"))
        #expect(SessionsSettingsText.reconnectFootnote(reconnectAutomatically: true, awayModeOn: false, passwordUsable: true, route: .directVPN)
            == "Uses the saved password while you're at the Mac; approve the Duo push on your phone.")
        #expect(SessionsSettingsText.reconnectFootnote(reconnectAutomatically: false, awayModeOn: false, passwordUsable: true, route: .directVPN)
            == "A dropped session waits for you to press Connect.")
        #expect(SessionsSettingsText.awayHelp.contains("The direct route cannot sign in again once the VPN has expired; the rash route can."))
    }

    @Test("The budget line says what holds pushes back")
    func budgetNote() {
        var budget = PushBudget()
        #expect(SessionsSettingsText.budgetNote(budget, now: now) == nil)
        budget.pushUnanswered(at: now)
        #expect(SessionsSettingsText.budgetNote(budget, now: now)?.hasPrefix("1 Duo push went unanswered: no automatic push before ") == true)
        budget.stop(.declined)
        #expect(SessionsSettingsText.budgetNote(budget, now: now) == "Automatic sign-in waits for you: a Duo push was declined. Signing in yourself starts it again.")
    }

    @Test("Quiet-hours captions")
    func quietCaptions() {
        #expect(QuietHoursControls.caption(QuietHours(isEnabled: true, start: 60, end: 60)) == "Start and end are the same, so there are no quiet hours.")
        #expect(QuietHoursControls.caption(QuietHours(isEnabled: false, start: 0, end: 480)).hasPrefix("No quiet hours"))
        #expect(QuietHoursControls.caption(.standard).hasPrefix("No automatic sign-in from "))
    }
}

private let londonEnGB: Calendar = {
    var calendar = london
    calendar.locale = Locale(identifier: "en_GB")
    return calendar
}()

// MARK: - The long timeline

/// A deterministic random source (tests must not depend on luck).
private struct LCG {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state >> 33
    }
    mutating func chance(_ percent: UInt64) -> Bool { next() % 100 < percent }
    mutating func int(_ range: ClosedRange<Int>) -> Int { range.lowerBound + Int(next() % UInt64(range.count)) }
}

/// One Duo push the simulated phone saw.
private struct SimPush {
    enum Kind: Equatable {
        /// The app by itself.
        case automatic
        /// The user's own Connect.
        case manual
        /// `hpc-session reconnect`, accepted at `acceptedAt`.
        case requested(acceptedAt: Date, userAskedNow: Bool)
    }

    let start: Date
    let end: Date
    let answer: DuoPush
    var kind: Kind = .automatic
    var mode: AutoReconnectPolicy.Mode = .alsoWhileAway
    var userPresent = false

    var isAutomatic: Bool {
        if case .automatic = kind {
            return true
        }
        return false
    }
}

/// Who signed in, starting the count over.
private enum SimReset {
    case manual
    case automatic
    case requested
}

/// What changes the world from outside the policy.
private enum SimEvent {
    case drop([ClusterID], jumpToo: Bool)
    case networkDown
    case networkUp
    case vpnDown
    case vpnUp
    case relaunch
    /// The user signs in (their push approved).
    case manualSignIn(ClusterID)
    /// The user presses Connect and their push goes unanswered or is
    /// declined.
    case manualPushFails(ClusterID, DuoPush)
    /// "Also while I'm away" switched on or off.
    case awayMode(Bool)
    /// Someone comes to the Mac, or leaves it.
    case userAtMac(Bool)
    /// Cancel sign-in.
    case cancel
    /// `hpc-session reconnect` for these clusters; `userAskedNow`: with
    /// `--now-in-quiet-hours`.
    case request([ClusterID], userAskedNow: Bool = false)
    /// Keyboard or mouse input after a long absence.
    case userReturns
}

/// Two clusters, one route, a phone that approves, declines or ignores
/// pushes, and a scripted outside world; the policy decides alone when to
/// push, waking only at its own `nextCheck` or at the next outside event.
private struct Timeline {
    let clusters: [ClusterID] = [.aire, .calder]
    let route: ConnectionRoute
    let quiet: QuietHours
    var events: [(Date, SimEvent)]
    var rng: LCG
    let approvePercent: UInt64
    let declinePercent: UInt64

    var policy = AutoReconnectPolicy()
    var now: Date
    var mode: AutoReconnectPolicy.Mode = .alsoWhileAway
    var userPresent = false
    /// R, the retry wait.
    var retryWait = PushBudget.defaultRetryWait
    var live: Set<ClusterID> = [.aire, .calder]
    var droppedAt: [ClusterID: Date] = [:]
    var jumpAlive = true
    var networkUp = true
    var vpnUp = true
    var pushes: [SimPush] = []
    /// When the count of unanswered pushes legitimately starts over, and
    /// who signed in (only the user's own sign-in lifts a cancel, and only
    /// theirs or an automatic one lifts a decline).
    var resets: [(Date, SimReset)] = []
    /// When the user cancelled.
    var cancels: [Date] = []
    /// When a return let the next push skip its wait.
    var returns: [Date] = []
    var quietDeferrals = 0
    var budgetWaits = 0
    var modeSwitches = 0
    var acceptedRequests = 0
    var refusedRequests = 0

    var context: AutoReconnectPolicy.Context {
        AutoReconnectPolicy.Context(
            now: now, mode: mode, quietHours: quiet, calendar: london,
            isUserPresent: userPresent, isNetworkAvailable: networkUp,
            retryWait: retryWait
        )
    }

    mutating func run(until end: Date) {
        events.sort { $0.0 < $1.0 }
        var guardSteps = 0
        while now < end {
            guardSteps += 1
            precondition(guardSteps < 100_000, "the timeline does not advance")
            while let first = events.first, first.0 <= now {
                events.removeFirst()
                apply(first.1)
            }
            let context = self.context
            for id in clusters {
                if case .blocked(.quietHours, _) = policy.mayStartAutomaticPush(for: id, in: context) {
                    quietDeferrals += 1
                }
                if case .blocked(.pushBudget, _) = policy.mayStartAutomaticPush(for: id, in: context) {
                    budgetWaits += 1
                }
            }
            let decision = policy.decide(context)
            if !decision.start.isEmpty {
                attempt(decision.start)
                continue
            }
            let nextEvent = events.first?.0 ?? end
            let next = min(decision.nextCheck ?? end, nextEvent, end)
            now = max(next, now.addingTimeInterval(1))
        }
    }

    private mutating func apply(_ event: SimEvent) {
        switch event {
        case .drop(let ids, let jumpToo):
            if jumpToo, route == .rashJump {
                jumpAlive = false
            }
            for id in ids where live.contains(id) {
                live.remove(id)
                droppedAt[id] = now
                policy.sessionDropped(id, at: now)
            }
        case .networkDown:
            networkUp = false
        case .networkUp:
            networkUp = true
            policy.connectivityChanged(at: now, mode: mode)
        case .vpnDown:
            vpnUp = false
        case .vpnUp:
            vpnUp = true
            policy.connectivityChanged(at: now, mode: mode)
        case .relaunch:
            // Only the budget is persisted; the relaunch rule re-creates a
            // drop for every cluster still signed out, from its recorded
            // drop time.
            let data = try! JSONEncoder().encode(policy.budget)
            policy = AutoReconnectPolicy(
                budget: try! JSONDecoder().decode(PushBudget.self, from: data),
                lastRequestAcceptedAt: policy.lastRequestAcceptedAt
            )
            for id in clusters where !live.contains(id) {
                policy.sessionDropped(id, at: droppedAt[id] ?? now)
            }
        case .manualSignIn(let id):
            guard !live.contains(id) else {
                return
            }
            live.insert(id)
            if route == .rashJump {
                jumpAlive = true
            }
            policy.record(.succeeded(passwordVerified: true), for: id, automatic: false, at: now, duo: .approved, mode: mode)
            resets.append((now, .manual))
        case .manualPushFails(let id, let answer):
            let attempting: Bool
            if case .attempting? = policy.plan(of: id)?.stage {
                attempting = true
            } else {
                attempting = false
            }
            guard !live.contains(id), !attempting else {
                return
            }
            let length: TimeInterval = answer == .unanswered ? 180 : 10
            pushes.append(SimPush(start: now, end: now.addingTimeInterval(length), answer: answer, kind: .manual, mode: mode, userPresent: userPresent))
            now = now.addingTimeInterval(length)
            policy.record(answer == .declined ? .duoNotApproved : .timedOut, for: id, automatic: false, at: now, duo: answer, mode: mode)
        case .awayMode(let on):
            let next: AutoReconnectPolicy.Mode = on ? .alsoWhileAway : .whilePresent
            if next != mode {
                modeSwitches += 1
            }
            mode = next
        case .userAtMac(let present):
            userPresent = present
        case .cancel:
            policy.userCancelledEverything(at: now)
            cancels.append(now)
        case .request(let ids, let userAskedNow):
            guard policy.mayAcceptRequest(in: context, userAskedNow: userAskedNow) == nil else {
                refusedRequests += 1
                return
            }
            acceptedRequests += 1
            let acceptedAt = now
            policy.requestAccepted(at: now)
            // No names: every dropped cluster, as the app does.
            let targets = ids.isEmpty ? clusters.filter { policy.plan(of: $0) != nil } : ids
            for id in targets where !live.contains(id) {
                // As the app does: asked again before every cluster, and
                // "stopped" as of this cluster's helper.
                guard policy.mayContinueRequest(in: context, userAskedNow: userAskedNow) == nil else {
                    return
                }
                let whileStopped = policy.budget.stop != nil
                var legs: [DuoPush] = []
                if route == .rashJump, !jumpAlive {
                    let rash = push(kind: .requested(acceptedAt: acceptedAt, userAskedNow: userAskedNow))
                    legs.append(rash)
                    guard rash == .approved else {
                        policy.recordRequested(.duoNotApproved, for: id, at: now, duo: DuoPush.combined(legs), mode: mode, whileStopped: whileStopped)
                        return
                    }
                    jumpAlive = true
                }
                let answer = push(kind: .requested(acceptedAt: acceptedAt, userAskedNow: userAskedNow))
                legs.append(answer)
                guard answer == .approved else {
                    policy.recordRequested(.duoNotApproved, for: id, at: now, duo: DuoPush.combined(legs), mode: mode, whileStopped: whileStopped)
                    return
                }
                live.insert(id)
                policy.recordRequested(.succeeded(passwordVerified: true), for: id, at: now, duo: .approved, mode: mode, whileStopped: whileStopped)
                resets.append((now, .requested))
            }
        case .userReturns:
            if policy.userReturned(in: context) {
                returns.append(now)
            }
        }
    }

    private mutating func phone() -> DuoPush {
        let roll = rng.next() % 100
        if roll < approvePercent {
            return .approved
        }
        return roll < approvePercent + declinePercent ? .declined : .unanswered
    }

    private mutating func push(kind: SimPush.Kind = .automatic) -> DuoPush {
        let answer = phone()
        let length: TimeInterval = answer == .unanswered ? 180 : (answer == .approved ? 20 : 10)
        pushes.append(SimPush(start: now, end: now.addingTimeInterval(length), answer: answer, kind: kind, mode: mode, userPresent: userPresent))
        now = now.addingTimeInterval(length)
        return answer
    }

    private mutating func attempt(_ ids: [ClusterID]) {
        for id in ids {
            policy.attemptStarted(id, at: now)
        }
        for (index, id) in ids.enumerated() {
            // As the app does: every cluster is asked again before its turn.
            if policy.mayContinueAutomaticSignIn(of: id, in: context) != .allowed {
                for other in ids[index...] {
                    policy.notAttempted(other, at: now, mode: mode)
                }
                return
            }
            if route == .directVPN && !vpnUp {
                // The login host cannot be reached: no Duo prompt, no push.
                now = now.addingTimeInterval(20)
                policy.record(.failed, for: id, automatic: true, at: now, duo: DuoPush.none, mode: mode)
                continue
            }
            var legs: [DuoPush] = []
            if route == .rashJump, !jumpAlive {
                let rash = push()
                legs.append(rash)
                guard rash == .approved else {
                    stop(id, legs: legs, rest: ids[(index + 1)...])
                    return
                }
                jumpAlive = true
            }
            let answer = push()
            legs.append(answer)
            guard answer == .approved else {
                stop(id, legs: legs, rest: ids[(index + 1)...])
                return
            }
            live.insert(id)
            policy.record(.succeeded(passwordVerified: true), for: id, automatic: true, at: now, duo: .approved, mode: mode)
            resets.append((now, .automatic))
        }
    }

    private mutating func stop(_ id: ClusterID, legs: [DuoPush], rest: ArraySlice<ClusterID>) {
        policy.record(.duoNotApproved, for: id, automatic: true, at: now, duo: DuoPush.combined(legs), mode: mode)
        for other in rest {
            policy.notAttempted(other, at: now, mode: mode)
        }
    }

    /// Every push against the budget's rules, whichever mode was on.
    /// - Automatic pushes: one at a time; none in quiet hours while away,
    ///   none without someone at the Mac otherwise; none after a decline, a
    ///   cancel, a push nobody answered at the Mac, or three unanswered in a
    ///   row (anyone's), until a sign-in resets the count; and the R / 3R
    ///   waits after the first and second unanswered, unless the user came
    ///   back meanwhile (once per return).
    /// - Requested pushes (`hpc-session reconnect`): accepted at least 120 s
    ///   apart; none after one failed while automatic sign-in was stopped,
    ///   until a reset; none after a decline or a cancel until the user
    ///   signs in (a requested success lifts neither).
    /// - At most `limit + 1` (4) unanswered automatic or requested pushes in
    ///   a row.
    /// Returns the problems found.
    func violations() -> [String] {
        var problems: [String] = []
        var strikes = 0
        var lastStrikeEnd: Date?
        var stopped = false
        var cancelled = false
        /// A decline nobody's own sign-in has lifted yet.
        var declined = false
        var returned = false
        var unansweredInARow = 0
        var requestFailedWhileStopped = false
        var lastAccepted: Date?
        /// The request whose push did not end in a session: none of its
        /// clusters may push again.
        var failedRequest: Date?
        var resets = self.resets.sorted { $0.0 < $1.0 }
        var cancels = self.cancels.sorted()
        var returns = self.returns.sorted()
        var previousEnd: Date?
        let waits = PushBudget.waits(retryWait: retryWait)
        for push in pushes {
            // Resets, cancels and returns before this push, in order.
            while true {
                let reset = resets.first.flatMap { $0.0 <= push.start ? $0 : nil }
                let cancel = cancels.first.flatMap { $0 <= push.start ? $0 : nil }
                let back = returns.first.flatMap { $0 <= push.start ? $0 : nil }
                let earliest = [reset?.0, cancel, back].compactMap { $0 }.min()
                guard let earliest else {
                    break
                }
                if let reset, reset.0 == earliest {
                    resets.removeFirst()
                    if reset.1 == .requested, declined || cancelled {
                        // Never lifts the user's own stop.
                        continue
                    }
                    strikes = 0
                    lastStrikeEnd = nil
                    stopped = false
                    returned = false
                    unansweredInARow = 0
                    requestFailedWhileStopped = false
                    if reset.1 != .requested {
                        declined = false
                    }
                    if reset.1 == .manual {
                        cancelled = false
                    }
                } else if let cancel, cancel == earliest {
                    cancels.removeFirst()
                    cancelled = true
                } else {
                    returns.removeFirst()
                    returned = true
                }
            }
            if let previousEnd, push.start < previousEnd {
                problems.append("push at \(push.start) overlaps the one before")
            }
            switch push.kind {
            case .automatic:
                switch push.mode {
                case .alsoWhileAway:
                    if quiet.contains(push.start, calendar: london) {
                        problems.append("push at \(push.start) is inside quiet hours")
                    }
                case .whilePresent:
                    if !push.userPresent {
                        problems.append("push at \(push.start) with nobody at the Mac")
                    }
                }
                if stopped || cancelled {
                    problems.append("push at \(push.start) after the budget stopped")
                }
                if let lastStrikeEnd, strikes > 0, strikes < PushBudget.limit, !returned {
                    let wait = waits[strikes - 1]
                    if push.start < lastStrikeEnd.addingTimeInterval(wait) {
                        problems.append("push at \(push.start) only \(Int(push.start.timeIntervalSince(lastStrikeEnd))) s after unanswered push \(strikes)")
                    }
                }
                returned = false
            case .requested(let acceptedAt, let userAskedNow):
                if !userAskedNow, quiet.end(ofStretchTouching: push.start, through: push.start.addingTimeInterval(AutoReconnectPolicy.quietHoursLead), calendar: london) != nil {
                    problems.append("requested push at \(push.start) inside quiet hours or the 10 minutes before them, without --now-in-quiet-hours")
                }
                if requestFailedWhileStopped {
                    problems.append("requested push at \(push.start) after a requested push failed while stopped")
                }
                if declined || cancelled {
                    problems.append("requested push at \(push.start) after a decline or a cancel, before the user signed in")
                }
                if failedRequest == acceptedAt {
                    problems.append("requested push at \(push.start): a second push of one request after one that failed")
                }
                if push.answer != .approved {
                    failedRequest = acceptedAt
                }
                if let lastAccepted, acceptedAt != lastAccepted, acceptedAt < lastAccepted.addingTimeInterval(AutoReconnectPolicy.requestSpacing) {
                    problems.append("request accepted at \(acceptedAt) only \(Int(acceptedAt.timeIntervalSince(lastAccepted))) s after the one before")
                }
                lastAccepted = acceptedAt
            case .manual:
                break
            }
            let wasStopped = stopped || cancelled
            switch push.answer {
            case .unanswered:
                strikes += 1
                lastStrikeEnd = push.end
                returned = false
                if !(push.kind == .manual) {
                    unansweredInARow += 1
                    if unansweredInARow > PushBudget.limit + 1 {
                        problems.append("push at \(push.start) is unanswered number \(unansweredInARow) in a row")
                    }
                }
                if strikes >= PushBudget.limit || push.mode == .whilePresent {
                    stopped = true
                }
                if case .requested = push.kind, wasStopped {
                    requestFailedWhileStopped = true
                }
            case .declined:
                stopped = true
                declined = true
                returned = false
                if case .requested = push.kind, wasStopped {
                    requestFailedWhileStopped = true
                }
            default:
                break
            }
            previousEnd = push.end
        }
        return problems
    }
}

@Suite("Automatic sign-in timeline")
struct AutoReconnectTimelineTests {
    @Test("Hand-made night: drops at 23:40, unanswered pushes, quiet hours, a relaunch, a decline, a manual sign-in")
    func scripted() {
        let start = at(2026, 12, 1, 22, 0)
        var timeline = Timeline(
            route: .rashJump,
            quiet: .standard,
            events: [
                (at(2026, 12, 1, 23, 40), .drop([.aire, .calder], jumpToo: true)),
                (at(2026, 12, 2, 9, 0), .relaunch),
                (at(2026, 12, 2, 18, 0), .manualSignIn(.aire))
            ],
            rng: LCG(state: 7),
            approvePercent: 0,
            declinePercent: 0,
            now: start
        )
        timeline.run(until: at(2026, 12, 3, 9, 0))
        #expect(timeline.violations().isEmpty, "\(timeline.violations())")
        // 23:40 is outside 00:00-08:00: a rash push at once, unanswered
        // until 23:43. The next would be 15 min later, at 23:58, but that is
        // within 10 min of quiet hours, so it waits for their end: 08:00,
        // unanswered until 08:03; the third waits 45 min, to 08:48, and
        // stops everything. The relaunch at 09:00 does not refill the
        // budget. The manual sign-in at 18:00 does: Calder goes at once,
        // then 15 and 45 min after each unanswered push, and stops again.
        let starts = timeline.pushes.map(\.start)
        #expect(starts == [
            at(2026, 12, 1, 23, 40),
            at(2026, 12, 2, 8, 0),
            at(2026, 12, 2, 8, 48),
            at(2026, 12, 2, 18, 0),
            at(2026, 12, 2, 18, 18),
            at(2026, 12, 2, 19, 6)
        ])
    }

    @Test("Random weeks never push more, or sooner, than the budget allows", arguments: Array(1...24))
    func random(seed: Int) {
        var rng = LCG(state: UInt64(seed) &* 2654435761)
        let start = at(2026, 11, 30, rng.int(0...23), rng.int(0...59))
        let quietStart = rng.int(0...(24 * 60 - 1))
        let quiet = QuietHours(isEnabled: !rng.chance(15), start: quietStart, end: (quietStart + rng.int(0...(10 * 60))) % (24 * 60))
        var events: [(Date, SimEvent)] = []
        var time = start
        for _ in 0..<rng.int(4...14) {
            time = time.addingTimeInterval(TimeInterval(rng.int(10...600) * 60))
            let cluster: ClusterID = rng.chance(50) ? .aire : .calder
            switch rng.next() % 14 {
            case 0, 1, 2:
                events.append((time, .drop(rng.chance(50) ? [.aire, .calder] : [cluster], jumpToo: rng.chance(60))))
            case 3:
                events.append((time, .networkDown))
                events.append((time.addingTimeInterval(TimeInterval(rng.int(1...180) * 60)), .networkUp))
            case 4:
                events.append((time, .vpnDown))
                events.append((time.addingTimeInterval(TimeInterval(rng.int(1...300) * 60)), .vpnUp))
            case 5, 6:
                events.append((time, .relaunch))
            case 7:
                events.append((time, .manualPushFails(cluster, rng.chance(50) ? .declined : .unanswered)))
            case 8, 9:
                events.append((time, .awayMode(rng.chance(50))))
            case 10, 11:
                events.append((time, .userAtMac(true)))
                events.append((time.addingTimeInterval(TimeInterval(rng.int(5...240) * 60)), .userAtMac(false)))
            case 12:
                events.append((time, .cancel))
            default:
                events.append((time, .manualSignIn(cluster)))
            }
        }
        var timeline = Timeline(
            route: rng.chance(50) ? .rashJump : .directVPN,
            quiet: quiet,
            events: events,
            rng: rng,
            approvePercent: UInt64(rng.int(0...60)),
            declinePercent: UInt64(rng.int(0...25)),
            now: start
        )
        timeline.retryWait = TimeInterval(PushBudget.retryWaitChoices[rng.int(0...(PushBudget.retryWaitChoices.count - 1))] * 60)
        timeline.run(until: start.addingTimeInterval(7 * 24 * 3600))
        #expect(timeline.violations().isEmpty, "seed \(seed): \(timeline.violations())")
    }

    @Test("Random weeks with the mode switched, someone coming and going, cancels and the user's own failed pushes", arguments: Array(1...24))
    func randomWithModes(seed: Int) {
        var rng = LCG(state: UInt64(seed) &* 40503 &+ 17)
        let start = at(2026, 11, 30, rng.int(0...23), rng.int(0...59))
        var events: [(Date, SimEvent)] = [(start.addingTimeInterval(60), .drop([.aire, .calder], jumpToo: true))]
        var time = start
        for _ in 0..<rng.int(10...24) {
            time = time.addingTimeInterval(TimeInterval(rng.int(5...240) * 60))
            switch rng.next() % 6 {
            case 0:
                events.append((time, .drop([.aire, .calder], jumpToo: rng.chance(50))))
            case 1:
                events.append((time, .awayMode(rng.chance(50))))
            case 2:
                events.append((time, .userAtMac(rng.chance(50))))
            case 3:
                events.append((time, .manualPushFails(rng.chance(50) ? .aire : .calder, rng.chance(50) ? .declined : .unanswered)))
            case 4:
                events.append((time, rng.chance(50) ? .cancel : .relaunch))
            default:
                events.append((time, .manualSignIn(rng.chance(50) ? .aire : .calder)))
            }
        }
        var timeline = Timeline(
            route: rng.chance(50) ? .rashJump : .directVPN,
            quiet: QuietHours(isEnabled: true, start: rng.int(0...(24 * 60 - 1)), end: rng.int(0...(24 * 60 - 1))),
            events: events,
            rng: rng,
            approvePercent: UInt64(rng.int(0...50)),
            declinePercent: UInt64(rng.int(0...20)),
            now: start
        )
        timeline.userPresent = rng.chance(50)
        timeline.run(until: start.addingTimeInterval(5 * 24 * 3600))
        #expect(timeline.violations().isEmpty, "seed \(seed): \(timeline.violations())")
    }

    @Test("Random weeks with hpc-session reconnect and returns to the Mac: at most four unanswered pushes in a row", arguments: Array(1...24))
    func randomWithRequests(seed: Int) {
        var rng = LCG(state: UInt64(seed) &* 69069 &+ 1)
        let start = at(2026, 11, 30, rng.int(0...23), rng.int(0...59))
        var events: [(Date, SimEvent)] = [(start.addingTimeInterval(60), .drop([.aire, .calder], jumpToo: true))]
        var time = start
        for _ in 0..<rng.int(20...40) {
            time = time.addingTimeInterval(TimeInterval(rng.int(1...90) * 60))
            switch rng.next() % 10 {
            case 0:
                events.append((time, .drop([.aire, .calder], jumpToo: rng.chance(50))))
            case 1, 2, 3:
                // A Claude session asked, often in bursts.
                events.append((time, .request(rng.chance(50) ? [] : [rng.chance(50) ? .aire : .calder], userAskedNow: rng.chance(20))))
                events.append((time.addingTimeInterval(TimeInterval(rng.int(10...300))), .request([])))
            case 4:
                events.append((time, .userReturns))
            case 5:
                events.append((time, .awayMode(rng.chance(70))))
            case 6:
                events.append((time, .relaunch))
            case 7:
                // The user's no, often while already paused: requests follow.
                events.append((time, .cancel))
                events.append((time.addingTimeInterval(TimeInterval(rng.int(130...600))), .request([])))
            case 8:
                events.append((time, .manualPushFails(rng.chance(50) ? .aire : .calder, rng.chance(50) ? .declined : .unanswered)))
                events.append((time.addingTimeInterval(TimeInterval(rng.int(130...600))), .request([])))
            default:
                events.append((time, .manualSignIn(rng.chance(50) ? .aire : .calder)))
            }
        }
        var timeline = Timeline(
            route: rng.chance(50) ? .rashJump : .directVPN,
            quiet: QuietHours(isEnabled: rng.chance(70), start: rng.int(0...(24 * 60 - 1)), end: rng.int(0...(24 * 60 - 1))),
            events: events,
            rng: rng,
            // Mostly nobody answers: the worst case for the bound.
            approvePercent: UInt64(rng.int(0...20)),
            declinePercent: UInt64(rng.int(0...10)),
            now: start
        )
        timeline.retryWait = TimeInterval(PushBudget.retryWaitChoices[rng.int(0...(PushBudget.retryWaitChoices.count - 1))] * 60)
        timeline.run(until: start.addingTimeInterval(4 * 24 * 3600))
        #expect(timeline.violations().isEmpty, "seed \(seed): \(timeline.violations())")
    }

    @Test("The request weeks exercise accepted and refused requests, returns, and a full stop followed by one more push")
    func requestCoverage() {
        var accepted = 0, refused = 0, returns = 0, fourthPushes = 0
        for seed in 1...24 {
            var rng = LCG(state: UInt64(seed) &* 69069 &+ 1)
            let start = at(2026, 11, 30, 10, 0)
            var events: [(Date, SimEvent)] = [(start.addingTimeInterval(60), .drop([.aire, .calder], jumpToo: true))]
            for minute in stride(from: 5, through: 600, by: rng.int(3...11)) {
                events.append((start.addingTimeInterval(TimeInterval(minute * 60)), minute % 4 == 0 ? .userReturns : .request([])))
            }
            var timeline = Timeline(
                route: .directVPN, quiet: QuietHours(isEnabled: false, start: 0, end: 0), events: events,
                rng: rng, approvePercent: 0, declinePercent: 0, now: start
            )
            timeline.run(until: start.addingTimeInterval(12 * 3600))
            #expect(timeline.violations().isEmpty, "seed \(seed): \(timeline.violations())")
            accepted += timeline.acceptedRequests
            refused += timeline.refusedRequests
            returns += timeline.returns.count
            // Nobody answers: exactly limit + 1 pushes, then nothing more.
            if timeline.pushes.count == PushBudget.limit + 1 {
                fourthPushes += 1
            }
            #expect(timeline.pushes.count <= PushBudget.limit + 1, "seed \(seed): \(timeline.pushes.count) pushes")
        }
        #expect(accepted > 0)
        #expect(refused > 0)
        #expect(returns > 0)
        #expect(fourthPushes > 0)
    }

    @Test("The random weeks exercise what they claim to: pushes, stops, budget waits and quiet hours")
    func coverage() {
        var pushes = 0, unanswered = 0, declined = 0, quietDeferrals = 0, budgetWaits = 0
        for seed in 1...24 {
            var rng = LCG(state: UInt64(seed) &* 2654435761)
            let start = at(2026, 11, 30, 22, 0)
            var timeline = Timeline(
                route: seed.isMultiple(of: 2) ? .rashJump : .directVPN,
                quiet: QuietHours(isEnabled: true, start: 23 * 60, end: 7 * 60),
                events: [(start.addingTimeInterval(600), .drop([.aire, .calder], jumpToo: true)),
                         (start.addingTimeInterval(20 * 3600), .manualSignIn(.aire)),
                         (start.addingTimeInterval(30 * 3600), .drop([.aire], jumpToo: false))],
                rng: rng,
                approvePercent: UInt64(rng.int(0...40)),
                declinePercent: UInt64(rng.int(0...20)),
                now: start
            )
            timeline.run(until: start.addingTimeInterval(3 * 24 * 3600))
            #expect(timeline.violations().isEmpty, "seed \(seed): \(timeline.violations())")
            pushes += timeline.pushes.count
            unanswered += timeline.pushes.filter { $0.answer == .unanswered }.count
            declined += timeline.pushes.filter { $0.answer == .declined }.count
            quietDeferrals += timeline.quietDeferrals
            budgetWaits += timeline.budgetWaits
        }
        #expect(pushes > 30)
        #expect(unanswered > 10)
        #expect(declined > 0)
        #expect(quietDeferrals > 0)
        #expect(budgetWaits > 0)
    }
}

@MainActor
@Suite("Away sign-in in the menu bar")
struct MenuBarAwaySignInTests {
    private let now = at(2026, 12, 1, 23, 50)

    @Test("Armed, waiting on quiet hours, or waiting for the user: one line says which")
    func lines() {
        let idle = MenuBarAwaySignIn(budget: PushBudget(), quietHours: .standard, waiting: [], now: now, calendar: londonEnGB)
        #expect(idle.text == "Away sign-in on · quiet hours 00:00–08:00")
        #expect(idle.tone == .secondary)
        let off = MenuBarAwaySignIn(budget: PushBudget(), quietHours: QuietHours(isEnabled: false, start: 0, end: 480), waiting: [], now: now, calendar: londonEnGB)
        #expect(off.text == "Away sign-in on · no quiet hours")
        let quiet = MenuBarAwaySignIn(
            budget: PushBudget(), quietHours: .standard,
            waiting: [(name: "Calder", next: .quietHoursUntil(at(2026, 12, 2, 8, 0))), (name: "AIRE", next: .quietHoursUntil(at(2026, 12, 2, 8, 0)))],
            now: now, calendar: londonEnGB
        )
        #expect(quiet.text == "Away sign-in: Calder signs in again at 08:00 (quiet hours) (+1 more)")
        var stopped = PushBudget()
        stopped.stop(.declined)
        let waiting = MenuBarAwaySignIn(budget: stopped, quietHours: .standard, waiting: [(name: "AIRE", next: .waiting(.pushDeclined))], now: now, calendar: londonEnGB)
        #expect(waiting.text == "Away sign-in waits for you: push declined")
        #expect(waiting.tone == .warning)
    }

    @Test("The menu shows it above the footer and the status item's tooltip carries it; nothing while the mode is off")
    func menuAndTooltip() {
        let away = MenuBarAwaySignIn(budget: PushBudget(), quietHours: .standard, waiting: [], now: now, calendar: londonEnGB)
        let digest = MenuBarDigest(clusters: [], awaySignIn: away)
        let entries = MenuBarMenuLayout.build(digest: digest, now: now)
        #expect(entries.contains { $0 == .note(id: "away.note", MenuNote(text: away.text, tone: .secondary)) })
        let summary = StatusBarSummary(digest: digest, mode: .runningJobs)
        #expect(summary.tooltip.contains(away.text))
        let plain = MenuBarMenuLayout.build(digest: MenuBarDigest(clusters: []), now: now)
        #expect(!plain.contains { $0.id == "away.note" })
    }
}

@Suite("Away extras: the retry wait, coming back, hpc-session reconnect, armed")
struct AutoReconnectAwayExtrasTests {
    private let t0 = at(2026, 12, 1, 10, 0)

    private func unanswered(_ policy: inout AutoReconnectPolicy, _ id: ClusterID = .aire, at date: Date) {
        policy.attemptStarted(id, at: date)
        policy.record(.duoNotApproved, for: id, automatic: true, at: date, duo: .unanswered, mode: .alsoWhileAway)
    }

    @Test("The retry wait R: R after a first unanswered push, 3R after a second; anything else stored reads as 15")
    func retryWait() throws {
        for minutes in PushBudget.retryWaitChoices {
            let r = TimeInterval(minutes * 60)
            var policy = AutoReconnectPolicy()
            policy.sessionDropped(.aire, at: t0)
            unanswered(&policy, at: t0)
            var context = away(t0)
            context.retryWait = r
            #expect(policy.mayStartAutomaticPush(for: .aire, in: context) == .blocked(.pushBudget, until: t0.addingTimeInterval(r)), "\(minutes)")
            let t1 = t0.addingTimeInterval(r)
            unanswered(&policy, at: t1)
            context.now = t1
            #expect(policy.mayStartAutomaticPush(for: .aire, in: context) == .blocked(.pushBudget, until: t1.addingTimeInterval(3 * r)), "\(minutes)")
        }
        #expect(PushBudget.validRetryWaitMinutes(7) == 15)
        #expect(PushBudget.validRetryWaitMinutes(60) == 60)
        let odd = try JSONDecoder().decode(AppPreferences.self, from: Data(#"{"retryWaitMinutes":7}"#.utf8))
        #expect(odd.retryWaitMinutes == 15)
        let thirty = try JSONDecoder().decode(AppPreferences.self, from: Data(#"{"retryWaitMinutes":30}"#.utf8))
        #expect(thirty.retryWaitMinutes == 30)
        #expect(AppPreferences().retryWaitMinutes == 15)
    }

    @Test("Back at the Mac during a retry wait: the next push is due at once, once per return; it still counts")
    func returnWaiver() {
        var policy = AutoReconnectPolicy()
        policy.sessionDropped(.aire, at: t0)
        unanswered(&policy, at: t0)
        let back = t0.addingTimeInterval(5 * 60)
        let returned1 = policy.userReturned(in: away(back))

        #expect(returned1)
        #expect(policy.mayStartAutomaticPush(for: .aire, in: away(back, present: true)) == .allowed)
        let returned2 = policy.userReturned(in: away(back, present: true))

        #expect(!returned2, "once per return")
        unanswered(&policy, at: back)
        #expect(!policy.returnWaiver, "the push it let through used it")
        #expect(policy.budget.unansweredInARow == 2)
        #expect(policy.mayStartAutomaticPush(for: .aire, in: away(back)) == .blocked(.pushBudget, until: back.addingTimeInterval(45 * 60)))
    }

    @Test("A return's waiver holds only with someone still at the Mac, and dies with any strike (the review's 09:20 / 09:40 case)")
    func returnWaiverIsNotBanked() {
        func day(_ hour: Int, _ minute: Int) -> Date { at(2026, 12, 1, hour, minute) }
        var policy = AutoReconnectPolicy()
        policy.sessionDropped(.aire, at: day(8, 30))
        unanswered(&policy, at: day(9, 0))
        unanswered(&policy, at: day(9, 15))
        #expect(policy.budget.nextPushNotBefore == day(10, 0))
        // 09:20: back at the Mac with the VPN down: due at once, no network.
        let back = away(day(9, 20), present: true, network: false)
        let returned = policy.userReturned(in: back)
        #expect(returned)
        #expect(policy.mayStartAutomaticPush(for: .aire, in: back) == .blocked(.network, until: nil))
        // 09:40: the network is back, the user gone: the wait stands, and
        // the next look is at its end.
        #expect(policy.mayStartAutomaticPush(for: .aire, in: away(day(9, 40))) == .blocked(.pushBudget, until: day(10, 0)))
        let decision = policy.decide(away(day(9, 40)))
        #expect(decision.start.isEmpty)
        #expect(decision.nextCheck == day(10, 0))
        // Someone at the Mac again: it may go.
        #expect(policy.mayStartAutomaticPush(for: .aire, in: away(day(9, 45), present: true)) == .allowed)
        // Any strike or stop ends it, whatever made it.
        var lost = policy
        lost.automaticSignInLost(at: day(9, 46), mode: .alsoWhileAway)
        #expect(!lost.returnWaiver)
        var request = policy
        request.requestLost(at: day(9, 46), mode: .alsoWhileAway)
        #expect(!request.returnWaiver)
        var swept = policy
        swept.sessionDropped(.calder, at: day(9, 0))
        swept.attemptStarted(.calder, at: day(9, 30))
        swept.helperStarted(.calder, uptime: 0)
        swept.sweepLostAttempts(at: day(9, 41), uptime: 660, mode: .alsoWhileAway)
        #expect(!swept.returnWaiver)
        var cancelled = policy
        cancelled.userCancelledEverything(at: day(9, 46))
        #expect(!cancelled.returnWaiver)
    }

    @Test("A return changes nothing outside a retry wait: at the Mac, nothing unanswered, stopped, or in quiet hours")
    func returnWaiverConditions() {
        var noStrike = AutoReconnectPolicy()
        noStrike.sessionDropped(.aire, at: t0)
        let returned3 = noStrike.userReturned(in: away(t0))

        #expect(!returned3)
        var presentMode = AutoReconnectPolicy()
        presentMode.sessionDropped(.aire, at: t0)
        presentMode.attemptStarted(.aire, at: t0)
        presentMode.record(.timedOut, for: .aire, automatic: true, at: t0, duo: .unanswered, mode: .alsoWhileAway)
        let presentReturn = presentMode.userReturned(in: present(t0.addingTimeInterval(60)))
        #expect(!presentReturn)
        var stopped = AutoReconnectPolicy()
        stopped.sessionDropped(.aire, at: t0)
        stopped.attemptStarted(.aire, at: t0)
        stopped.record(.duoNotApproved, for: .aire, automatic: true, at: t0, duo: .declined, mode: .alsoWhileAway)
        let stoppedReturn = stopped.userReturned(in: away(t0.addingTimeInterval(60)))
        #expect(!stoppedReturn)
        let night = at(2026, 12, 2, 1, 0)
        var quiet = AutoReconnectPolicy()
        quiet.sessionDropped(.aire, at: night)
        unanswered(&quiet, at: night)
        let quietReturn = quiet.userReturned(in: away(night.addingTimeInterval(60)))
        #expect(!quietReturn)
    }

    @Test("Table: when hpc-session reconnect is refused")
    func requestGate() {
        var policy = AutoReconnectPolicy()
        let ok = away(t0)
        #expect(policy.mayAcceptRequest(in: ok) == nil)
        var missing = ok
        missing.savedPassword = .missing
        #expect(policy.mayAcceptRequest(in: missing) == .noSavedPassword)
        var rejected = ok
        rejected.savedPassword = .rejected
        #expect(policy.mayAcceptRequest(in: rejected) == .passwordRejected)
        for keychain in [away(t0, keychain: true), away(t0, readInFlight: true)] {
            #expect(policy.mayAcceptRequest(in: keychain) == .keychain)
        }
        var unreadable = ok
        unreadable.isKeychainSilentlyReadable = false
        #expect(policy.mayAcceptRequest(in: unreadable) == .keychain)
        #expect(policy.mayAcceptRequest(in: away(t0, busy: true)) == .signingIn)
        // What only the user can lift is named before what passes by itself.
        var blocked = PushBudget()
        blocked.blockRequests()
        #expect(AutoReconnectPolicy(budget: blocked).mayAcceptRequest(in: away(t0, busy: true)) == .blocked)
        #expect(AutoReconnectPolicy(budget: blocked).mayAcceptRequest(in: away(t0, keychain: true)) == .blocked)
        var unsavedBusy = away(t0, busy: true)
        unsavedBusy.isStateUnsaved = true
        #expect(policy.mayAcceptRequest(in: unsavedBusy) == .stateUnsaved)
        // Quiet hours hold it back (naming their end) unless the user asked
        // for it now; a pause after unanswered pushes and a retry wait do
        // not: it is a Connect.
        #expect(policy.mayAcceptRequest(in: away(at(2026, 12, 2, 3, 0))) == .quietHours(until: at(2026, 12, 2, 8, 0)))
        #expect(policy.mayAcceptRequest(in: away(at(2026, 12, 2, 3, 0)), userAskedNow: true) == nil)
        #expect(policy.mayAcceptRequest(in: present(at(2026, 12, 2, 3, 0))) == .quietHours(until: at(2026, 12, 2, 8, 0)), "in either mode")
        #expect(policy.mayAcceptRequest(in: away(at(2026, 12, 2, 3, 0), quiet: QuietHours(isEnabled: false, start: 0, end: 480))) == nil)
        // The 10 minutes before them hold it back too, as for automatic sign-in.
        #expect(policy.mayAcceptRequest(in: away(at(2026, 12, 1, 23, 55))) == .quietHours(until: at(2026, 12, 2, 8, 0)))
        #expect(policy.mayAcceptRequest(in: away(at(2026, 12, 1, 23, 49))) == nil)
        policy.sessionDropped(.aire, at: t0)
        unanswered(&policy, at: t0)
        #expect(policy.mayAcceptRequest(in: ok) == nil)
        // The user's "no", their cancel or an unreadable record: never.
        for stop in [PushBudget.Stop.declined, .cancelled, .stateUnreadable] {
            var budget = stop == .stateUnreadable ? PushBudget.unreadable : PushBudget()
            budget.stop(stop)
            #expect(AutoReconnectPolicy(budget: budget).mayAcceptRequest(in: ok) == .stopped(stop))
            #expect(AutoReconnectPolicy(budget: budget).mayAcceptRequest(in: away(at(2026, 12, 9, 10, 0))) == .stopped(stop), "not even days later")
        }
        // At most one every two minutes.
        policy.requestAccepted(at: t0)
        #expect(policy.mayAcceptRequest(in: away(t0.addingTimeInterval(60))) == .tooSoon(until: t0.addingTimeInterval(120)))
        #expect(policy.mayAcceptRequest(in: away(t0.addingTimeInterval(120))) == nil)
    }

    @Test("Worst case: three automatic pushes unanswered, then one requested push unanswered while stopped, then no more requests until a sign-in")
    func requestBound() throws {
        var policy = AutoReconnectPolicy()
        policy.sessionDropped(.aire, at: t0)
        var now = t0
        let waits: [TimeInterval] = [0, 15 * 60, 45 * 60]
        for wait in waits {
            now = now.addingTimeInterval(wait)
            unanswered(&policy, at: now)
        }
        #expect(policy.budget.stop == .unanswered)
        // Push 4: a request, treated as Connect.
        now = now.addingTimeInterval(60)
        #expect(policy.mayAcceptRequest(in: away(now)) == nil)
        policy.requestAccepted(at: now)
        let whileStopped = policy.budget.stop != nil
        #expect(whileStopped)
        policy.recordRequested(.timedOut, for: .aire, at: now, duo: .unanswered, mode: .alsoWhileAway, whileStopped: whileStopped)
        #expect(policy.budget.requestsBlocked)
        #expect(policy.mayAcceptRequest(in: away(now.addingTimeInterval(3600))) == .blocked)
        // It survives a relaunch.
        let relaunched = AutoReconnectPolicy(budget: try JSONDecoder().decode(PushBudget.self, from: JSONEncoder().encode(policy.budget)))
        #expect(relaunched.mayAcceptRequest(in: away(now.addingTimeInterval(3600))) == .blocked)
        // The user signs in: requests work again.
        policy.record(.succeeded(passwordVerified: true), for: .aire, automatic: false, at: now)
        #expect(policy.mayAcceptRequest(in: away(now.addingTimeInterval(3600))) == nil)
    }

    @Test("A requested push that fails while automatic sign-in still runs is just a strike")
    func requestStrike() {
        var policy = AutoReconnectPolicy()
        policy.requestAccepted(at: t0)
        let whileStopped = policy.budget.stop != nil
        #expect(!whileStopped)
        policy.recordRequested(.timedOut, for: .aire, at: t0, duo: .unanswered, mode: .alsoWhileAway, whileStopped: whileStopped)
        #expect(policy.budget.unansweredInARow == 1)
        #expect(!policy.budget.requestsBlocked)
        // Declined (or an answer that could not be told): a stop, as for
        // the user's own push, and no request is taken until they sign in
        // at the Mac.
        for answer in [DuoPush.declined, .unknown] {
            var declined = AutoReconnectPolicy()
            declined.recordRequested(.duoNotApproved, for: .aire, at: t0, duo: answer, mode: .alsoWhileAway, whileStopped: false)
            #expect(declined.budget.stop == .declined)
            #expect(declined.mayAcceptRequest(in: away(t0.addingTimeInterval(3600))) == .stopped(.declined))
            declined.record(.succeeded(passwordVerified: true), for: .aire, automatic: false, at: t0.addingTimeInterval(3600))
            #expect(declined.mayAcceptRequest(in: away(t0.addingTimeInterval(3600))) == nil)
        }
        // A success resets the count, as the user's own does.
        policy.recordRequested(.succeeded(passwordVerified: true), for: .aire, at: t0, duo: .approved, mode: .alsoWhileAway, whileStopped: false)
        #expect(policy.budget == PushBudget())
    }

    @Test("A Cancel or a decline while paused after unanswered pushes is kept as the user's no: requests are refused, and no late success lifts it")
    func usersNoReplacesAPause() {
        // The stricter reason wins, whatever came first.
        let reasons: [PushBudget.Stop] = [.unanswered, .stateUnreadable, .cancelled, .declined]
        for first in reasons {
            for second in reasons {
                var budget = PushBudget()
                budget.stop(first)
                budget.stop(second)
                #expect(budget.stop == (first.strictness >= second.strictness ? first : second), "\(first) then \(second)")
            }
        }
        // At the Mac: one unanswered push pauses everything; a request is
        // taken; the user cancels it: refused from then on.
        var policy = AutoReconnectPolicy()
        policy.sessionDropped(.aire, at: t0)
        policy.attemptStarted(.aire, at: t0)
        policy.record(.timedOut, for: .aire, automatic: true, at: t0, duo: .unanswered, mode: .whilePresent)
        #expect(policy.budget.stop == .unanswered)
        #expect(policy.mayAcceptRequest(in: present(t0.addingTimeInterval(60))) == nil)
        policy.requestAccepted(at: t0.addingTimeInterval(60))
        policy.userCancelledEverything(at: t0.addingTimeInterval(70))
        policy.recordRequested(.cancelled, for: .aire, at: t0.addingTimeInterval(70), duo: DuoPush.none, mode: .whilePresent, whileStopped: true)
        #expect(policy.budget.stop == .cancelled)
        #expect(policy.mayAcceptRequest(in: present(t0.addingTimeInterval(3600))) == .stopped(.cancelled))
        // The user's own push declined while paused: the same.
        var declined = AutoReconnectPolicy()
        declined.sessionDropped(.aire, at: t0)
        declined.attemptStarted(.aire, at: t0)
        declined.record(.timedOut, for: .aire, automatic: true, at: t0, duo: .unanswered, mode: .whilePresent)
        declined.record(.duoNotApproved, for: .calder, automatic: false, at: t0.addingTimeInterval(60), duo: .declined, mode: .whilePresent)
        #expect(declined.budget.stop == .declined)
        #expect(declined.mayAcceptRequest(in: present(t0.addingTimeInterval(3600))) == .stopped(.declined))
        // A late success after such a no takes nothing back.
        var late = AutoReconnectPolicy()
        late.sessionDropped(.aire, at: t0)
        late.attemptStarted(.aire, at: t0)
        let before = late.budget
        late.record(.timedOut, for: .aire, automatic: true, at: t0, duo: .unanswered, mode: .whilePresent)
        let charge = AutoReconnectPolicy.ChargedAttempt(at: t0, identity: "aire-socket", budgetBefore: before, budgetAfter: late.budget)
        late.userCancelledEverything(at: t0.addingTimeInterval(120))
        let took = late.lateSuccess(.aire, of: charge, identity: "aire-socket", at: t0.addingTimeInterval(180))
        #expect(!took)
        #expect(late.budget.stop == .cancelled)
        // An approved automatic push keeps any stop only the user lifts.
        for stop in [PushBudget.Stop.declined, .cancelled, .stateUnreadable] {
            var budget = PushBudget()
            budget.stop(stop)
            budget.pushApproved()
            #expect(budget.stop == stop)
        }
        var paused = PushBudget()
        paused.stop(.unanswered)
        paused.pushApproved()
        #expect(paused.stop == nil)
    }

    @Test("A requested success starts the count over after unanswered pushes, but never lifts a decline, a cancel or an unreadable record")
    func requestSuccessKeepsUsersStop() {
        for stop in [PushBudget.Stop.declined, .cancelled, .stateUnreadable] {
            var budget = PushBudget()
            budget.pushUnanswered(at: t0)
            budget.stop(stop)
            budget.blockRequests()
            var policy = AutoReconnectPolicy(budget: budget)
            // Stopped while the requested sign-in ran.
            policy.recordRequested(.succeeded(passwordVerified: true), for: .aire, at: t0, duo: .approved, mode: .alsoWhileAway, whileStopped: false)
            #expect(policy.budget == budget, "\(stop)")
            #expect(policy.mayAcceptRequest(in: away(t0.addingTimeInterval(3600))) == .stopped(stop))
        }
        var paused = AutoReconnectPolicy()
        paused.sessionDropped(.aire, at: t0)
        for minutes in [0.0, 15, 60] {
            unanswered(&paused, at: t0.addingTimeInterval(minutes * 60))
        }
        #expect(paused.budget.stop == .unanswered)
        paused.requestAccepted(at: t0.addingTimeInterval(7200))
        paused.recordRequested(.succeeded(passwordVerified: true), for: .aire, at: t0.addingTimeInterval(7200), duo: .approved, mode: .alsoWhileAway, whileStopped: true)
        #expect(paused.budget == PushBudget())
    }

    @Test("Before every cluster of a request: a stop only the user lifts, a blocked request, a rejected password or an unsaved record end it")
    func requestContinues() {
        var policy = AutoReconnectPolicy()
        #expect(policy.mayContinueRequest(in: away(t0)) == nil)
        // What only holds acceptance does not end a request under way.
        policy.requestAccepted(at: t0)
        #expect(policy.mayContinueRequest(in: away(t0, busy: true)) == nil)
        // Reaching quiet hours (or the 10 minutes before them) ends it,
        // unless the user asked for it now.
        #expect(policy.mayContinueRequest(in: away(at(2026, 12, 2, 3, 0))) == .quietHours(until: at(2026, 12, 2, 8, 0)))
        #expect(policy.mayContinueRequest(in: away(at(2026, 12, 1, 23, 52))) == .quietHours(until: at(2026, 12, 2, 8, 0)))
        #expect(policy.mayContinueRequest(in: away(at(2026, 12, 2, 3, 0)), userAskedNow: true) == nil)
        for stop in [PushBudget.Stop.declined, .cancelled, .stateUnreadable] {
            var budget = PushBudget()
            budget.stop(stop)
            #expect(AutoReconnectPolicy(budget: budget).mayContinueRequest(in: away(t0)) == .stopped(stop))
        }
        var unanswered = PushBudget()
        unanswered.stop(.unanswered)
        #expect(AutoReconnectPolicy(budget: unanswered).mayContinueRequest(in: away(t0)) == nil)
        unanswered.blockRequests()
        #expect(AutoReconnectPolicy(budget: unanswered).mayContinueRequest(in: away(t0)) == .blocked)
        var rejected = away(t0)
        rejected.savedPassword = .rejected
        #expect(policy.mayContinueRequest(in: rejected) == .passwordRejected)
        var unsaved = away(t0)
        unsaved.isStateUnsaved = true
        #expect(policy.mayContinueRequest(in: unsaved) == .stateUnsaved)
    }

    @Test("Armed: the mode on, a usable saved password, the Keychain readable without a prompt, sharing on")
    func readiness() {
        func make(
            away: Bool = true,
            password: AutoReconnectPolicy.Context.SavedPassword = .usable,
            keychain: KeychainSilentRead? = .readable,
            needsUser: Bool = false,
            sharing: Bool = true
        ) -> AutoConnectReadiness {
            .make(awayModeOn: away, savedPassword: password, keychain: keychain, keychainNeedsUser: needsUser, sharing: sharing)
        }
        #expect(make() == .armed)
        #expect(make().text == "armed")
        #expect(make(away: false) == .off)
        #expect(make(password: .missing) == .notReady([.noSavedPassword]))
        #expect(make(password: .rejected) == .notReady([.passwordRejected]))
        #expect(make(keychain: nil) == .notReady([.checkingKeychain]))
        #expect(make(keychain: .needsUser) == .notReady([.keychainAccess]))
        #expect(make(keychain: .needsUser).text == "not ready: allow Keychain access once")
        #expect(make(needsUser: true) == .notReady([.keychainAccess]))
        #expect(make(keychain: .notFound) == .notReady([.noSavedPassword]))
        #expect(make(sharing: false) == .notReady([.sharingOff]))
        #expect(make(keychain: .needsUser, sharing: false).text == "not ready: allow Keychain access once, turn sharing on")
    }

    @Test("The menu's away line says what is missing before anything else")
    @MainActor
    func awayLineNotReady() {
        let now = at(2026, 12, 1, 23, 50)
        let line = MenuBarAwaySignIn(
            budget: PushBudget(), quietHours: .standard, readiness: .notReady([.keychainAccess]),
            waiting: [], now: now, calendar: londonEnGB
        )
        #expect(line.text == "Away sign-in is not ready: allow Keychain access once")
        #expect(line.tone == .warning)
        let checking = MenuBarAwaySignIn(budget: PushBudget(), quietHours: .standard, readiness: .notReady([.checkingKeychain]), waiting: [], now: now, calendar: londonEnGB)
        #expect(checking.text == "Away sign-in on · quiet hours 00:00–08:00", "a check still running is no warning")
    }

    @Test("The session settings' budget line follows R")
    @MainActor
    func budgetNoteWithR() {
        var budget = PushBudget()
        budget.pushUnanswered(at: t0)
        let note = SessionsSettingsText.budgetNote(budget, retryWait: 5 * 60, now: t0, calendar: londonEnGB)
        #expect(note == "1 Duo push went unanswered: no automatic push before 10:05.")
    }
}
