import HPCCore
import Foundation
import Testing
@testable import AIREMonitorApp

/// Connect's "sheet or direct" decision, the sheet's own Connect check, and
/// the window's flow around them (through the model fakes).
@Suite("Sign-in sheet")
struct ConnectDecisionTests {
    private func decide(
        username: String = "user1",
        route: ConnectionRoute = .directVPN,
        jumpHostname: String = "",
        rememberPassword: Bool = true,
        hasSavedPassword: Bool = true,
        savedPasswordRejected: Bool = false
    ) -> ConnectDecision {
        ConnectDecision.decide(
            username: username,
            route: route,
            jumpHostname: jumpHostname,
            rememberPassword: rememberPassword,
            hasSavedPassword: hasSavedPassword,
            savedPasswordRejected: savedPasswordRejected
        )
    }

    @Test("A usable saved password signs in at once")
    func savedPasswordSignsIn() {
        #expect(decide() == .signIn)
        #expect(decide(route: .rashJump, jumpHostname: "rash.example.org") == .signIn)
        // The jump host only matters on the rash route.
        #expect(decide(route: .directVPN, jumpHostname: " ") == .signIn)
    }

    @Test("Connect signs in at once exactly when an empty field would send the saved password")
    func signsInExactlyWithAUsableSavedPassword() {
        for remember in [false, true] {
            for saved in [false, true] {
                for rejected in [false, true] {
                    let decision = decide(rememberPassword: remember, hasSavedPassword: saved, savedPasswordRejected: rejected)
                    // AppModel.savedPasswordWillBeUsed, spelled out.
                    let usable = remember && saved && !rejected
                    #expect((decision == .signIn) == usable, "remember \(remember), saved \(saved), rejected \(rejected)")
                }
            }
        }
    }

    @Test("The sheet says why it opened, in the sign-in's own order")
    func reasons() {
        #expect(decide(username: "  ") == .sheet(.noUsername))
        #expect(decide(route: .rashJump, jumpHostname: "") == .sheet(.noJumpHost))
        #expect(decide(rememberPassword: false) == .sheet(.rememberOff))
        #expect(decide(savedPasswordRejected: true) == .sheet(.savedPasswordRejected))
        #expect(decide(hasSavedPassword: false) == .sheet(.noSavedPassword))
        // Remember off comes before a rejected flag, as in the "password
        // required" message the sign-in itself would show.
        #expect(decide(rememberPassword: false, savedPasswordRejected: true) == .sheet(.rememberOff))
        #expect(decide(username: "", route: .rashJump, rememberPassword: false) == .sheet(.noUsername))
    }

    @Test("Each reason has one line, coloured only for a refusal or a rejected saved password")
    func reasonLines() {
        let reasons: [SignInSheetReason] = [
            .userAsked, .noUsername, .noJumpHost, .rememberOff, .noSavedPassword, .savedPasswordRejected,
            .refused("AIRE rejected the password. Check it and sign in again."),
        ]
        for reason in reasons {
            #expect(!reason.message.isEmpty)
            #expect(!reason.message.contains("\n"))
        }
        #expect(SignInSheetReason.refused("x").message == "x")
        #expect(SignInSheetReason.refused("x").tone == .critical)
        #expect(SignInSheetReason.savedPasswordRejected.tone == .warning)
        #expect(SignInSheetReason.noSavedPassword.tone == nil)
        #expect(SignInSheetReason.userAsked.symbol == nil)
    }

    @Test("The sheet's Connect is enabled only when the sign-in could start")
    func sheetCanConnect() {
        func can(
            username: String = "user1",
            route: ConnectionRoute = .directVPN,
            jumpHostname: String = "",
            typed: String = "",
            saved: Bool = false
        ) -> Bool {
            ConnectDecision.sheetCanConnect(
                username: username,
                route: route,
                jumpHostname: jumpHostname,
                typedPassword: typed,
                savedPasswordWillBeUsed: saved
            )
        }
        #expect(can(typed: "secret"))
        #expect(can(saved: true), "an empty field sends the saved password")
        #expect(!can(), "nothing to send")
        #expect(!can(username: " ", typed: "secret"))
        #expect(!can(route: .rashJump, typed: "secret"))
        #expect(can(route: .rashJump, jumpHostname: "rash.example.org", typed: "secret"))
    }
}

@MainActor
@Suite("Sign-in flow")
struct SignInFlowTests {
    private let sharedAccount = "\(AppModel.keychainAccountPrefix)\(testUsername)"

    @Test("Connect with a saved password signs in at once; without one it opens the sheet and sends nothing")
    func connectDecides() async throws {
        let saved = try ModelHarness(credentials: FakeCredentialStore(items: [sharedAccount: "saved-password"]))
        saved.model.refreshSavedPasswordStatus()
        try await waitUntil("saved password found") { saved.model.hasSavedPassword }
        let flow = SignInFlow(model: saved.model)
        flow.connect([.aire])
        #expect(flow.sheet == nil)
        #expect(saved.session(.aire).isLoginQueued || saved.session(.aire).isLoggingIn)
        try await saved.waitForLoginsToFinish()
        #expect(saved.backend(.aire).loginCalls.map(\.password) == ["saved-password"])
        #expect(saved.backend(.calder).loginCalls.isEmpty)

        let empty = try ModelHarness()
        empty.model.refreshSavedPasswordStatus()
        await settle()
        let sheetFlow = SignInFlow(model: empty.model)
        sheetFlow.connect([.aire])
        #expect(sheetFlow.sheet?.reason == .noSavedPassword)
        #expect(!empty.model.isAnyLoginActive)
        #expect(empty.model.errorMessage == nil, "the sheet asks instead of an error")

        // Typed in the sheet: Connect signs in with it, and the field does
        // not keep it.
        empty.model.password = "typed-password"
        sheetFlow.submit(try #require(sheetFlow.sheet))
        #expect(sheetFlow.sheet == nil)
        #expect(empty.model.password.isEmpty)
        try await empty.waitForLoginsToFinish()
        #expect(empty.backend(.aire).loginCalls.map(\.password) == ["typed-password"])
        #expect(empty.backend(.calder).loginCalls.isEmpty, "only the cluster whose Connect opened the sheet")
    }

    @Test("The menu bar's Connect goes through the window's own flow, and shows the window only when a sheet waits")
    func menuConnectUsesWindowFlow() async throws {
        let saved = try ModelHarness(credentials: FakeCredentialStore(items: [sharedAccount: "saved-password"]))
        saved.model.refreshSavedPasswordStatus()
        try await waitUntil("saved password found") { saved.model.hasSavedPassword }
        // Before the window exists, the request waits for it.
        let asked = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(saved.model.connectThroughWindow([.aire], now: asked))
        #expect(saved.model.pendingConnect?.ids == [.aire])
        #expect(!saved.model.isAnyLoginActive)
        // The window never appeared: a minute later the request is gone,
        // and it is not kept for the next time the window opens.
        #expect(saved.model.takePendingConnect(now: asked.addingTimeInterval(60)) == nil)
        #expect(saved.model.pendingConnect == nil)
        // Taken as the window appears, once.
        #expect(saved.model.connectThroughWindow([.aire], now: asked))
        #expect(saved.model.takePendingConnect(now: asked.addingTimeInterval(1)) == [.aire])
        #expect(saved.model.takePendingConnect(now: asked.addingTimeInterval(2)) == nil)
        #expect(PendingConnect(ids: [.calder], askedAt: asked).ids(at: asked.addingTimeInterval(PendingConnect.lifetime)) == [.calder])
        #expect(PendingConnect(ids: [.calder], askedAt: asked).ids(at: asked.addingTimeInterval(-5)) == nil)
        #expect(!saved.model.isAnyLoginActive)
        // With the window's flow: a usable saved password signs in at once,
        // the window stays as it is.
        let flow = SignInFlow(model: saved.model)
        saved.model.windowSignInFlow = flow
        #expect(!saved.model.connectThroughWindow([.aire]))
        #expect(saved.session(.aire).isLoginQueued || saved.session(.aire).isLoggingIn)
        try await saved.waitForLoginsToFinish()
        #expect(saved.backend(.aire).loginCalls.map(\.password) == ["saved-password"])

        // Without one, the window's sheet asks, and the window is shown.
        let empty = try ModelHarness()
        empty.model.refreshSavedPasswordStatus()
        await settle()
        let sheetFlow = SignInFlow(model: empty.model)
        empty.model.windowSignInFlow = sheetFlow
        #expect(empty.model.connectThroughWindow([.calder]))
        #expect(sheetFlow.sheet?.reason == .noSavedPassword)
        #expect(!empty.model.isAnyLoginActive)
    }

    @Test("A rejected password opens the sheet again with the cluster's words")
    func refusalReopensTheSheet() async throws {
        let harness = try ModelHarness(credentials: FakeCredentialStore(items: [sharedAccount: "old-password"]))
        harness.model.refreshSavedPasswordStatus()
        try await waitUntil("saved password found") { harness.model.hasSavedPassword }
        harness.backend(.aire).enqueueLogin(.failure(MonitorError.passwordRejected("Password was rejected by AIRE")))

        let flow = SignInFlow(model: harness.model)
        flow.connect()
        try await harness.waitForLoginsToFinish()
        let refusal = try #require(harness.model.passwordRefusal)
        #expect(refusal.message == "AIRE rejected the password. Check it and sign in again.")

        // What the window does when the refusal arrives.
        harness.model.password = "leftover"
        flow.present(refusal)
        #expect(flow.sheet?.reason == .refused(refusal.message))
        #expect(harness.model.password.isEmpty, "the sheet opens with an empty password field")
        // Next time Connect asks too: the saved password is flagged.
        #expect(harness.model.connectDecision == .sheet(.savedPasswordRejected))

        // The new password works: the refusal is gone.
        harness.model.password = "new-password"
        flow.submit(try #require(flow.sheet))
        try await harness.waitForLoginsToFinish()
        #expect(harness.backend(.aire).loginCalls.map(\.password) == ["old-password", "new-password"])
        #expect(harness.model.passwordRefusal == nil)
    }

    @Test("An automatic sign-in that is refused leaves no refusal for the sheet")
    func automaticRefusalIsNotShown() async throws {
        let calendar = Calendar(identifier: .gregorian)
        let start = try #require(calendar.date(from: DateComponents(
            timeZone: TimeZone(identifier: "Europe/London"), year: 2026, month: 12, day: 1, hour: 10, minute: 0
        )))
        let h = try ReconnectHarness(away: false, start: start)
        defer { h.stop() }
        h.presence.value = true
        try await h.start()
        h.backend(.aire).enqueueLogin(.failure(MonitorError.passwordRejected("Password was rejected by AIRE")))
        try await h.drop(.aire)
        try await waitUntil("automatic attempt refused") {
            h.backend(.aire).loginCalls.count == 1 && !h.model.isAnyLoginActive
        }
        await settle()
        #expect(h.model.savedPasswordRejected)
        #expect(h.model.passwordRefusal == nil, "nobody asked for this sign-in at the Mac: no sheet pops up")
    }

    @Test("Cancel closes the sheet, forgets what was typed and clears the refusal")
    func cancelForgetsTypedPassword() throws {
        let harness = try ModelHarness()
        let flow = SignInFlow(model: harness.model)
        flow.signInWithAnotherAccount()
        #expect(flow.sheet?.reason == .userAsked)
        harness.model.password = "typed"
        flow.cancel()
        #expect(flow.sheet == nil)
        #expect(harness.model.password.isEmpty)
        #expect(harness.model.passwordRefusal == nil)
    }

    @Test("A confirmed Reconnect with no password to send asks for one, then reconnects with it")
    func confirmedReconnectAsksForPassword() async throws {
        let harness = try ModelHarness()
        harness.model.refreshSavedPasswordStatus()
        await settle()
        harness.session(.aire).installPreviewState(snapshot: makeSnapshot(cluster: .aire), isLoggedIn: true)
        let flow = SignInFlow(model: harness.model)

        let confirmation = try #require(harness.model.reconnectConfirmation([.aire]))
        flow.perform(confirmation)
        let request = try #require(flow.sheet)
        #expect(request.reason == .noSavedPassword)
        #expect(harness.backend(.aire).loginCalls.isEmpty, "nothing is sent before the password is typed")

        harness.model.password = "typed-password"
        flow.submit(request)
        try await harness.waitForLoginsToFinish()
        let call = try #require(harness.backend(.aire).loginCalls.last)
        #expect(call.password == "typed-password")
        #expect(call.forceReplace, "still the confirmed reconnect")
        #expect(harness.model.password.isEmpty)
    }

    @Test("From the sheet, clusters that are all live are replaced only after asking, once the sheet has closed")
    func sheetThenConfirmation() throws {
        let harness = try ModelHarness()
        for id in [ClusterID.aire, .calder] {
            harness.session(id).installPreviewState(snapshot: makeSnapshot(cluster: id), isLoggedIn: true)
        }
        let flow = SignInFlow(model: harness.model)
        flow.signInWithAnotherAccount()
        harness.model.password = "typed-password"
        flow.submit(try #require(flow.sheet))
        #expect(flow.sheet == nil)
        #expect(flow.confirmation == nil, "never over the closing sheet")
        #expect(harness.model.password == "typed-password", "kept for the answer")

        flow.sheetDismissed()
        #expect(flow.confirmation?.kind == .reconnect)
        #expect(flow.confirmation?.clusterIDs == [.aire, .calder])
        #expect(!harness.model.isAnyLoginActive, "nothing replaced before the answer")

        // The dialog's Cancel: the binding clears it, then the flow forgets
        // what was typed.
        flow.confirmation = nil
        flow.dialogCancelled()
        #expect(harness.model.password.isEmpty)
        #expect(harness.backend(.aire).loginCalls.isEmpty)
    }

    @Test("Connect to clusters that are all live only asks to replace them")
    func connectToLiveAsksFirst() async throws {
        let harness = try ModelHarness(credentials: FakeCredentialStore(items: [sharedAccount: "saved-password"]))
        harness.model.refreshSavedPasswordStatus()
        try await waitUntil("saved password found") { harness.model.hasSavedPassword }
        harness.session(.aire).installPreviewState(snapshot: makeSnapshot(cluster: .aire), isLoggedIn: true)
        let flow = SignInFlow(model: harness.model)
        flow.connect([.aire])
        #expect(flow.confirmation?.kind == .reconnect)
        #expect(flow.sheet == nil)
        #expect(!harness.model.isAnyLoginActive)
        #expect(harness.backend(.aire).loginCalls.isEmpty)
    }
}
