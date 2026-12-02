import HPCCore
import Foundation
import Testing
@testable import AIREMonitorApp

/// The session bar's presentation: a pure function from model state, for
/// every state the old Sessions card showed — plain, dropped, away with
/// quiet hours, declined, unanswered, three unanswered, Keychain not ready,
/// rash with both dropped — and while signing in.
@Suite("Session bar")
struct SessionBarPresentationTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func cluster(
        _ name: String,
        live: Bool = true,
        upFor: TimeInterval? = 2 * 3600,
        signingIn: Bool = false,
        drop: SessionDropNote? = nil
    ) -> SessionBarPresentation.Input.Cluster {
        SessionBarPresentation.Input.Cluster(
            id: name.lowercased(),
            name: name,
            isLive: live,
            since: upFor.map { now.addingTimeInterval(-$0) },
            isSigningIn: signingIn,
            drop: drop
        )
    }

    private func input(
        username: String = "user1",
        route: ConnectionRoute = .directVPN,
        jump: SessionBarPresentation.Input.Jump? = nil,
        clusters: [SessionBarPresentation.Input.Cluster]? = nil,
        signingIn: SessionBarPresentation.SigningIn? = nil,
        needsConnect: Bool = false,
        reconnectAutomatically: Bool = false,
        away: MenuBarAwaySignIn? = nil,
        stopPhrase: String? = nil,
        offersSignInNow: Bool = false,
        offersKeychainAllow: Bool = false,
        appError: String? = nil
    ) -> SessionBarPresentation.Input {
        SessionBarPresentation.Input(
            username: username,
            route: route,
            jump: jump,
            clusters: clusters ?? [cluster("AIRE"), cluster("Calder", upFor: 30 * 60)],
            signingIn: signingIn,
            needsConnect: needsConnect,
            reconnectAutomatically: reconnectAutomatically,
            away: away,
            stopPhrase: stopPhrase,
            offersSignInNow: offersSignInNow,
            offersKeychainAllow: offersKeychainAllow,
            appError: appError,
            now: now
        )
    }

    private let calderDrop = SessionDropNote(when: "14:05", lasted: "11 h 52 min", next: "sign in to continue")

    @Test("Plain: the account and route, each session's age, automatic sign-in off, nothing to press")
    func plain() {
        let bar = SessionBarPresentation(input())
        #expect(bar.account == "user1")
        #expect(bar.route == "Direct (VPN)")
        #expect(bar.lines.map(\.name) == ["AIRE", "Calder"])
        #expect(bar.lines.map(\.detail) == ["up 2 h", "up 30 min"])
        #expect(bar.lines.allSatisfy { $0.tone == .live })
        #expect(bar.autoConnect == SessionBarPresentation.AutoConnect(text: "Automatic sign-in off", isWarning: false, action: nil))
        #expect(!bar.showsConnect)
        #expect(bar.signingIn == nil)
        #expect(bar.appError == nil)
    }

    @Test("An account not set yet still says the route")
    func noAccount() {
        #expect(SessionBarPresentation(input(username: "  ")).account == "No account yet")
        #expect(SessionBarPresentation(input(route: .rashJump)).route == "rash jump")
    }

    @Test("Dropped: the drop and the next step in the status colour, the whole story in the tooltip, and Connect")
    func dropped() throws {
        let bar = SessionBarPresentation(input(
            clusters: [cluster("AIRE"), cluster("Calder", live: false, upFor: nil, drop: calderDrop)],
            needsConnect: true,
            reconnectAutomatically: true
        ))
        let calder = try #require(bar.lines.last)
        #expect(calder.detail == "dropped 14:05 · sign in to continue")
        #expect(calder.tone == .dropped)
        #expect(calder.help.contains("at 14:05 after 11 h 52 min"))
        #expect(calder.help.hasSuffix("Next: sign in to continue."))
        #expect(bar.showsConnect)
        #expect(bar.autoConnect.text == "Automatic sign-in on, while you're at the Mac")
        #expect(bar.autoConnect.action == nil)
    }

    @Test("A drop found at launch says so in the tooltip")
    func droppedWhileClosed() throws {
        let note = SessionDropNote(when: "before 09:12", lasted: nil, next: "sign in to continue", whileAppClosed: true)
        let bar = SessionBarPresentation(input(clusters: [cluster("Calder", live: false, upFor: nil, drop: note)]))
        let line = try #require(bar.lines.first)
        #expect(line.detail == "dropped before 09:12 · sign in to continue")
        #expect(line.help.contains("ended before 09:12, while the app was not running"))
    }

    @Test("A session up for 11 hours or more suggests a renewal")
    func aging() throws {
        let bar = SessionBarPresentation(input(clusters: [cluster("AIRE", upFor: SessionAge.renewSuggestedAfter + 300)]))
        let line = try #require(bar.lines.first)
        #expect(line.tone == .aging)
        #expect(line.detail == "up 11 h 5 min", "the colour says it; the tooltip says why")
        #expect(line.help.contains("Renew soon"))
        #expect(line.help.contains("Renew All Sessions"))
    }

    @Test("Away with quiet hours: the menu bar's own wording, no action")
    func awayQuietHours() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/London")!
        calendar.locale = Locale(identifier: "en_GB")
        let away = MenuBarAwaySignIn(
            budget: PushBudget(),
            quietHours: QuietHours(isEnabled: true, start: 0, end: 8 * 60),
            waiting: [],
            now: now,
            calendar: calendar
        )
        let bar = SessionBarPresentation(input(reconnectAutomatically: true, away: away))
        #expect(bar.autoConnect.text == "Away sign-in on · quiet hours 00:00–08:00")
        #expect(!bar.autoConnect.isWarning)
        #expect(bar.autoConnect.action == nil)
    }

    @Test("Away, a push unanswered: when it tries again, no action yet")
    func awayUnanswered() {
        let away = MenuBarAwaySignIn(
            budget: PushBudget(),
            quietHours: QuietHours(isEnabled: false, start: 0, end: 0),
            waiting: [(name: "Calder", next: .nextTry(now.addingTimeInterval(900), .pushUnanswered))],
            now: now
        )
        let bar = SessionBarPresentation(input(
            clusters: [cluster("AIRE"), cluster("Calder", live: false, upFor: nil, drop: calderDrop)],
            needsConnect: true,
            reconnectAutomatically: true,
            away: away
        ))
        #expect(bar.autoConnect.text.hasPrefix("Away sign-in: Calder Duo push not answered, next try "))
        #expect(bar.autoConnect.action == nil)
    }

    @Test("Waiting for the user (declined, three unanswered): Sign In Now when the saved password can be sent")
    func waitsForYou() throws {
        var declined = PushBudget()
        declined.stop(.declined)
        var unanswered = PushBudget()
        for minutes in [0.0, 20, 80] {
            unanswered.pushUnanswered(at: now.addingTimeInterval(minutes * 60))
        }
        for (budget, phrase) in [(declined, "push declined"), (unanswered, "3 Duo pushes went unanswered")] {
            let stop = try #require(budget.stop)
            #expect(AutoReconnectPolicy.reason(for: stop, budget: budget).phrase == phrase)
            let away = MenuBarAwaySignIn(budget: budget, quietHours: QuietHours(isEnabled: false, start: 0, end: 0), waiting: [], now: now)
            let bar = SessionBarPresentation(input(reconnectAutomatically: true, away: away, stopPhrase: phrase, offersSignInNow: true))
            #expect(bar.autoConnect.text == "Away sign-in waits for you: \(phrase)")
            #expect(bar.autoConnect.isWarning)
            #expect(bar.autoConnect.action == .signInNow)
            // Without a usable saved password there is nothing to press.
            let none = SessionBarPresentation(input(reconnectAutomatically: true, away: away, stopPhrase: phrase))
            #expect(none.autoConnect.action == nil)
        }
        // At the Mac only, the same wait in its own words.
        let present = SessionBarPresentation(input(reconnectAutomatically: true, stopPhrase: "push declined", offersSignInNow: true))
        #expect(present.autoConnect.text == "Automatic sign-in waits for you: push declined")
        #expect(present.autoConnect.action == .signInNow)
    }

    @Test("Keychain not ready: Allow Now, which comes before Sign In Now")
    func keychainNotReady() {
        let away = MenuBarAwaySignIn(
            budget: PushBudget(),
            quietHours: QuietHours(isEnabled: false, start: 0, end: 0),
            readiness: .notReady([.keychainAccess]),
            waiting: [],
            now: now
        )
        let bar = SessionBarPresentation(input(reconnectAutomatically: true, away: away, offersSignInNow: true, offersKeychainAllow: true))
        #expect(bar.autoConnect.text == "Away sign-in is not ready: allow Keychain access once")
        #expect(bar.autoConnect.isWarning)
        #expect(bar.autoConnect.action == .allowNow)
    }

    @Test("Rash with both dropped: the jump session first, then both drops")
    func rashBothDropped() {
        let bar = SessionBarPresentation(input(
            route: .rashJump,
            jump: SessionBarPresentation.Input.Jump(name: "rash", since: now.addingTimeInterval(-(23 * 3600 + 300))),
            clusters: [
                cluster("AIRE", live: false, upFor: nil, drop: SessionDropNote(when: "14:05", lasted: nil, next: "waiting for you: 3 Duo pushes went unanswered")),
                cluster("Calder", live: false, upFor: nil, drop: calderDrop),
            ],
            needsConnect: true
        ))
        #expect(bar.lines.map(\.name) == ["rash", "AIRE", "Calder"])
        #expect(bar.lines.map(\.tone) == [.aging, .dropped, .dropped])
        #expect(bar.lines[0].detail == "up 23 h 5 min")
        #expect(bar.lines[0].help.hasPrefix("The shared rash jump session was signed in at"))
        #expect(bar.lines[1].detail == "dropped 14:05 · waiting for you: 3 Duo pushes went unanswered")
        #expect(bar.route == "rash jump")
    }

    @Test("Signing in: the step and Cancel instead of Connect")
    func signingIn() {
        let step = SessionBarPresentation.SigningIn(step: "Approve the Duo push on your phone when it arrives.", clusters: "AIRE, then Calder")
        let bar = SessionBarPresentation(input(
            clusters: [cluster("AIRE", live: false, upFor: nil, signingIn: true), cluster("Calder", live: false, upFor: nil, signingIn: true)],
            signingIn: step,
            needsConnect: true
        ))
        #expect(bar.signingIn == step)
        #expect(!bar.showsConnect, "Connect gives way to the running sign-in")
        #expect(bar.lines.map(\.detail) == ["signing in…", "signing in…"])
    }

    @Test("A live session with no known start says live; one not signed in says so")
    func unknownStart() {
        let bar = SessionBarPresentation(input(clusters: [cluster("AIRE", upFor: nil), cluster("Calder", live: false, upFor: nil)]))
        #expect(bar.lines.map(\.detail) == ["live", "not signed in"])
        #expect(bar.lines.map(\.tone) == [.live, .idle])
    }

    @Test("An app-level problem shows until dismissed; blank is none")
    func appError() {
        #expect(SessionBarPresentation(input(appError: " Project root not found \n")).appError == "Project root not found")
        #expect(SessionBarPresentation(input(appError: "  ")).appError == nil)
    }
}

/// The same, built from the preview models the layout tests render: each
/// automatic sign-in state reads the way the menu bar does.
@MainActor
@Suite("Session bar from the model")
struct SessionBarModelTests {
    @Test("Every automatic sign-in state", arguments: PreviewModels.SessionsCardState.allCases)
    func states(state: PreviewModels.SessionsCardState) {
        let model = PreviewModels.sessionsCardModel(state)
        let bar = SessionBarPresentation(model: model, now: model.currentTime)
        #expect(bar.account == "preview-user")
        #expect(bar.route == model.connectionRoute.shortTitle)
        #expect(bar.signingIn == nil)
        switch state {
        case .off:
            #expect(bar.autoConnect.text == "Automatic sign-in off")
            #expect(!bar.showsConnect)
            #expect(bar.lines.allSatisfy { $0.tone == .live })
        case .presentDropped:
            #expect(bar.autoConnect.text == "Automatic sign-in on, while you're at the Mac")
            #expect(bar.lines.last?.tone == .dropped)
            #expect(bar.showsConnect)
        case .awayDeclined, .awayThreeUnanswered:
            #expect(bar.autoConnect.text == MenuBarAwaySignIn(model: model)?.text)
            #expect(bar.autoConnect.isWarning)
            #expect(bar.autoConnect.action == .signInNow)
        case .awayKeychain:
            #expect(bar.autoConnect.text == MenuBarAwaySignIn(model: model)?.text)
            #expect(bar.autoConnect.action == .allowNow)
        case .awayRashBothDropped:
            #expect(bar.lines.map(\.name) == ["rash", "AIRE", "Calder"])
            #expect(bar.lines.dropFirst().allSatisfy { $0.tone == .dropped })
            #expect(bar.autoConnect.action == .signInNow)
        case .awayQuietHours, .awayNoQuietHours, .awayUnanswered:
            #expect(bar.autoConnect.text == MenuBarAwaySignIn(model: model)?.text)
            #expect(bar.autoConnect.action == nil)
            #expect(bar.lines.last?.tone == .dropped)
        }
    }

    @Test("While a cluster signs in: its step, and who follows")
    func signingIn() {
        let model = PreviewModels.fixtureModel { session, snapshot in
            session.installPreviewState(snapshot: snapshot, isLoggedIn: false)
        }
        let aire = model.session(for: .aire)!
        let calder = model.session(for: .calder)!
        PreviewModels.SignInState.signingIn.install(on: aire)
        calder.markLoginQueued()
        let bar = SessionBarPresentation(model: model, now: model.currentTime)
        #expect(bar.signingIn?.clusters == "AIRE, then Calder")
        #expect(bar.signingIn?.step == aire.presentation.detail)
        #expect(!bar.showsConnect)
    }
}

@Suite("Sidebar rows")
struct ClusterSidebarMarkTests {
    @Test("A dot while live, a word otherwise; only a drop is coloured")
    func marks() {
        #expect(ClusterSidebarMark.make(phase: .live, hasDrop: false, isDegraded: false) == .dot(.normal))
        #expect(ClusterSidebarMark.make(phase: .live, hasDrop: false, isDegraded: true) == .dot(.warning))
        #expect(ClusterSidebarMark.make(phase: .loadingFirstSnapshot, hasDrop: false, isDegraded: false) == .dot(.normal))
        #expect(ClusterSidebarMark.make(phase: .signingIn, hasDrop: true, isDegraded: false) == .word("Signing in…", nil))
        #expect(ClusterSidebarMark.make(phase: .queued, hasDrop: false, isDegraded: false) == .word("Signing in…", nil))
        #expect(ClusterSidebarMark.make(phase: .stale, hasDrop: true, isDegraded: false) == .word("Dropped", .critical))
        #expect(ClusterSidebarMark.make(phase: .notConnected, hasDrop: true, isDegraded: false) == .word("Dropped", .critical))
        #expect(ClusterSidebarMark.make(phase: .stale, hasDrop: false, isDegraded: false) == .word("Not connected", nil))
        #expect(ClusterSidebarMark.make(phase: .notConnected, hasDrop: false, isDegraded: false) == .word("Not connected", nil))
        #expect(ClusterSidebarMark.make(phase: .paused, hasDrop: false, isDegraded: false) == .word("Paused", nil))
        #expect(ClusterSidebarMark.make(phase: .off(hasCache: true), hasDrop: false, isDegraded: false) == .word("Off", nil))
        #expect(ClusterSidebarMark.make(phase: .checking, hasDrop: false, isDegraded: false) == .word("Checking…", nil))
        #expect(ClusterSidebarMark.word("Signing in…", nil).spoken == "Signing in")
        #expect(ClusterSidebarMark.dot(.normal).spoken == "live")
    }
}
