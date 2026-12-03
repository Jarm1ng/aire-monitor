import AppKit
import HPCCore
import Foundation
import SwiftUI
import Testing
@testable import AIREMonitorApp

// The cluster page's banner (ShellStatusStrip.swift), the empty and
// waiting states (EmptyStates.swift), the Files footer's legibility,
// the plain vs forced sign-in entry points and the reconnect / route /
// disconnect confirmations (ClusterViews.swift), and the window size
// constants the layout tests share with ContentView. Pure wording tests build `ClusterStatusInput`
// directly; the AppModel tests use preview sessions or `ModelHarness`
// fakes and never reach a helper process.

// MARK: - Status strip

private func failure(
    _ kind: RefreshFailure.Kind,
    message: String = "Calder did not answer",
    detail: String = "ssh: connect to host calder port 22: Operation timed out",
    count: Int = 1
) -> RefreshFailure {
    RefreshFailure(kind: kind, message: message, detail: detail, consecutiveCount: count, date: Date(timeIntervalSince1970: 1_791_892_185))
}

private func input(
    phase: ClusterPresentation.Phase = .live,
    primaryAction: ClusterPresentation.Action? = nil,
    isPaused: Bool = false,
    errorMessage: String? = nil,
    failure: RefreshFailure? = nil,
    schedulerIssue: String? = nil,
    warnings: [String] = []
) -> ClusterStatusInput {
    ClusterStatusInput(
        displayName: "Calder",
        phase: phase,
        presentationDetail: "Background refreshes are paused; the last snapshot stays on screen.",
        primaryAction: primaryAction,
        isPaused: isPaused,
        hasSnapshot: true,
        statusMessage: "Cached snapshot offline • retrying every 40s",
        errorMessage: errorMessage,
        failure: failure,
        schedulerIssue: schedulerIssue,
        warnings: warnings,
        refreshIntervalText: "10s"
    )
}

@Suite("Cluster status banner")
struct ClusterStatusContentTests {
    @Test("The first automatic failure shows at once, not only after the backoff grows")
    func firstFailureShows() throws {
        let content = try #require(ClusterStatusContent.make(input(failure: failure(.transport))))
        #expect(content.text == "Calder did not answer")
        #expect(content.tone == .warning)
        #expect(content.systemImage == "wifi.exclamationmark")
        #expect(content.hint?.contains("Retrying every 10s") == true)
        #expect(content.hint?.contains("in a row") == false)
        #expect(content.action == .pause)
        let details = try #require(content.details)
        #expect(details.contains("First failure"))
        #expect(details.contains("Operation timed out"))
    }

    @Test("A setup problem says signing in will not help, in red, with the count in Details")
    func configuration() throws {
        let content = try #require(ClusterStatusContent.make(input(failure: failure(
            .configuration,
            message: "Collector script missing at ~/hpc/scripts/hpc_snapshot.py",
            detail: "python3: can't open file",
            count: 3
        ))))
        #expect(content.tone == .critical)
        #expect(content.systemImage == "wrench.and.screwdriver.fill")
        #expect(content.text == "Collector script missing at ~/hpc/scripts/hpc_snapshot.py")
        #expect(content.hint?.hasPrefix("Failed 3 times in a row.") == true)
        #expect(content.hint?.contains("Signing in again will not help") == true)
        #expect(content.details?.contains("3 failures in a row") == true)
        #expect(content.details?.contains("python3: can't open file") == true)
        #expect(content.action == .checkSettings, "no sign-in fixes it: the button opens where the fix is")
        #expect(content.hint?.contains("Project root in Settings > General") == true)
        // Details holds the hint, then the raw output.
        #expect(content.disclosure?.hasPrefix("Failed 3 times in a row.") == true)
        #expect(content.disclosure?.contains("python3: can't open file") == true)
    }

    @Test("A setup problem on a cluster that is not connected never says signing in 'again'")
    func configurationNotConnected() throws {
        let setup = failure(.configuration, message: "Collector script missing at ~/hpc/scripts/hpc_snapshot.py")
        let notConnected = try #require(ClusterStatusContent.make(input(phase: .notConnected, primaryAction: .connect, failure: setup)))
        #expect(notConnected.hint?.hasSuffix("Signing in will not fix it.") == true)
        #expect(notConnected.hint?.contains("again") == false)
        #expect(notConnected.action != .connect)

        // Cached data from an earlier session: there was a sign-in to repeat.
        let stale = try #require(ClusterStatusContent.make(input(phase: .stale, primaryAction: .connect, failure: setup)))
        #expect(stale.hint?.hasSuffix("Signing in again will not help.") == true)
    }

    @Test("Slurm trouble stays calm: the session is live, signing in would not help")
    func clusterSide() throws {
        let content = try #require(ClusterStatusContent.make(input(failure: failure(
            .clusterSide,
            message: "Slurm error on Calder: Section 'jobs' failed with exit 1",
            detail: "squeue: error: Socket timed out"
        ))))
        #expect(content.tone == .warning)
        #expect(content.systemImage == "server.rack")
        #expect(content.hint?.contains("still live") == true)
        #expect(content.action == .pause)
    }

    @Test("A lost connection on cached data offers Connect, its one action")
    func transportStale() throws {
        let content = try #require(ClusterStatusContent.make(input(
            phase: .stale,
            primaryAction: .connect,
            failure: failure(.transport, count: 4)
        )))
        #expect(content.action == .connect)
        #expect(content.hint?.contains("No connection to Calder. Sign in again to refresh.") == true)
        #expect(content.hint?.contains("The last snapshot stays on screen.") == true)
    }

    @Test("Paused: Resume first, the failure that led there kept as a hint")
    func pausedKeepsReason() throws {
        let content = try #require(ClusterStatusContent.make(input(
            phase: .paused,
            primaryAction: .resume,
            isPaused: true,
            failure: failure(.transport, count: 6)
        )))
        #expect(content.action == .resume)
        #expect(content.tone == .unavailable)
        #expect(content.hint == "Before the pause: Calder did not answer")
        #expect(content.details?.contains("6 failures in a row") == true)
    }

    @Test("A manual refresh that failed is shown once, with the failure's wording")
    func manualRefreshDeduplicated() throws {
        let raw = "ssh: connect to host calder port 22: Operation timed out"
        let content = try #require(ClusterStatusContent.make(input(
            errorMessage: raw,
            failure: failure(.transport, detail: raw)
        )))
        #expect(content.text == "Calder did not answer")
        #expect(content.tone == .critical)
        #expect(content.details?.components(separatedBy: "Operation timed out").count == 2)
    }

    @Test("A different error (a failed sign-in) keeps its own line over an older failure")
    func unrelatedErrorWins() throws {
        let content = try #require(ClusterStatusContent.make(input(
            phase: .stale,
            primaryAction: .connect,
            errorMessage: "Calder rejected the password.\nTry again.",
            failure: failure(.transport)
        )))
        #expect(content.text == "Calder rejected the password.")
        #expect(content.tone == .critical)
        #expect(content.details == "Calder rejected the password.\nTry again.")
        #expect(content.action == .connect)
    }

    @Test("A sign-in in progress wins: progress and Cancel, nothing else")
    func signingInWins() throws {
        let content = try #require(ClusterStatusContent.make(input(phase: .signingIn, failure: failure(.transport))))
        #expect(content.showsProgress)
        #expect(content.action == .cancelSignIn)
    }

    @Test("Cancel sign-in says what else it stops: never 'nothing else is affected' for the running sign-in")
    func cancelSignInHelp() throws {
        let running = try #require(ClusterStatusContent.make(input(phase: .signingIn)))
        let runningHelp = try #require(running.cancelSignInHelp)
        #expect(runningHelp.contains("clusters queued by the same Connect or Reconnect are skipped too"))
        #expect(!runningHelp.contains("nothing else"))
        // A cluster queued by a separate Connect is its own chain link and
        // still signs in (and pushes Duo) after this cancel; only the
        // session bar's Cancel stops every link.
        #expect(!runningHelp.contains("no further Duo push"))
        #expect(runningHelp.contains("Cancel in the session bar stops every queued sign-in"))

        let queued = try #require(ClusterStatusContent.make(input(phase: .queued)))
        #expect(queued.action == .cancelSignIn)
        #expect(queued.cancelSignInHelp == "Take Calder out of the sign-in queue; the other sign-ins go ahead")
    }

    @Test("Nothing to say: no strip")
    func quiet() {
        #expect(ClusterStatusContent.make(input()) == nil)
        #expect(ClusterStatusContent.make(input(phase: .off(hasCache: true), failure: failure(.configuration))) == nil)
    }

    @Test("Without a failure record, a scheduler issue and collector warnings still show")
    func fallbacks() {
        let issue = ClusterStatusContent.make(input(schedulerIssue: "Slurm error on Calder: Section 'nodes' failed", warnings: ["w1"]))
        #expect(issue?.systemImage == "server.rack")
        #expect(issue?.details == "w1")
        let warnings = ClusterStatusContent.make(input(warnings: ["a", "b"]))
        #expect(warnings?.text == "2 collector warnings; the rest of the Calder snapshot is fine")
    }

    @Test("Same-report detection does not swallow unrelated errors")
    func describes() {
        let record = failure(.transport, message: "Calder did not answer", detail: "ssh: timeout")
        #expect(record.describes("Calder did not answer"))
        #expect(record.describes("ssh: timeout"))
        #expect(record.describes("Refresh failed\n\nssh: timeout"))
        #expect(!record.describes("Could not cancel Calder job 42 — permission denied"))
    }
}

// MARK: - Empty and waiting states

@MainActor
@Suite("Empty and waiting states")
struct EmptyStateTests {
    private func cluster(
        _ phase: ClusterPresentation.Phase,
        detail: String = "Sign in to load jobs, GPUs and storage from Calder.",
        failure: RefreshFailure? = nil,
        error: String? = nil,
        terminals: Int = 0
    ) -> EmptyStateContent {
        ClusterEmptyState.make(ClusterEmptyState.Input(
            clusterName: "Calder",
            phase: phase,
            presentationDetail: detail,
            failure: failure,
            errorMessage: error,
            runningTerminals: terminals
        ))
    }

    @Test("Not connected: a title, the one line and Connect")
    func notConnected() {
        let content = cluster(.notConnected)
        #expect(content.title == "Not connected to Calder")
        #expect(content.line == "Sign in to load jobs, GPUs and storage from Calder.")
        #expect(content.action == .connect)
        #expect(content.action?.isProminent == true)
        #expect(!content.showsProgress)
        #expect(!content.line.contains("\n"))
    }

    @Test("A failed sign-in or refresh replaces the line, and Connect stays")
    func failures() {
        let error = cluster(.notConnected, failure: failure(.transport), error: "Duo push declined for Calder.\nApprove the next one.")
        #expect(error.line == "Duo push declined for Calder.")
        #expect(error.help == "Duo push declined for Calder.\nApprove the next one.")
        #expect(error.action == .connect)

        let lost = cluster(.stale, failure: failure(.transport, count: 3))
        #expect(lost.line == "Calder did not answer")
        #expect(lost.help?.contains("3 failures in a row") == true)
        #expect(lost.action == .connect)
    }

    @Test("A setup problem: the fix comes first, and the button opens Settings where it is, not a sign-in")
    func setupProblem() {
        let content = cluster(.notConnected, failure: failure(.configuration, message: "Collector script missing at ~/hpc/scripts/hpc_snapshot.py"))
        #expect(content.title == "Fix the setup on this Mac")
        #expect(content.line == "Collector script missing at ~/hpc/scripts/hpc_snapshot.py")
        #expect(content.action == .checkSetup)
        #expect(content.action?.title == "Check Settings…")
        #expect(content.action?.isProminent == false)
        #expect(content.help?.contains("Project root in Settings > General, under Advanced") == true)
        #expect(content.help?.contains("still costs a Duo push") == true)
    }

    @Test("Settings opens on the tab whose Advanced rows hold the fix, and shows them")
    func settingsAdvanced() throws {
        #expect(SettingsTab.general.advancedKey == SettingsTab.generalAdvancedKey)
        #expect(SettingsTab.account.advancedKey == SettingsTab.accountAdvancedKey)
        #expect(SettingsTab.sessions.advancedKey == nil)
        #expect(SettingsTab.notifications.advancedKey == nil)
        #expect(SettingsTab.generalAdvancedKey != SettingsTab.accountAdvancedKey)
    }

    @Test("Waiting states spin; a sign-in offers Cancel, a check offers nothing")
    func waiting() {
        let signingIn = cluster(.signingIn, detail: "Approve the Duo push on your phone when it arrives.")
        #expect(signingIn.showsProgress)
        #expect(signingIn.title == "Signing in to Calder")
        #expect(signingIn.line == "Approve the Duo push on your phone when it arrives.")
        #expect(signingIn.action == .cancelSignIn)
        #expect(signingIn.help?.contains("skipped too") == true)

        let queued = cluster(.queued, detail: "Calder signs in next — Duo pushes arrive one at a time.")
        #expect(queued.title == "Waiting to sign in to Calder")
        #expect(queued.action == .cancelSignIn)

        // A probe may be about to confirm a live session: no Connect.
        let checking = cluster(.checking, detail: "Looking for an open Calder session…")
        #expect(checking.showsProgress)
        #expect(checking.action == nil)
    }

    @Test("Off and paused offer the one thing that brings the cluster back")
    func offAndPaused() {
        let off = cluster(.off(hasCache: true))
        #expect(off.action == .turnOn)
        #expect(off.help?.contains("hidden while monitoring is off") == true)
        #expect(cluster(.off(hasCache: false), terminals: 2).line == "2 terminal sessions are still running; turn monitoring on to reach them.")
        #expect(cluster(.paused, detail: "No snapshot has been collected yet.").action == .resume)
    }

    @Test("Before the first snapshot: the tab waits, and a shell works already")
    func firstSnapshot() {
        let loading = ClusterEmptyState.firstSnapshot(clusterName: "Calder", tab: .capacity, isLoading: true)
        #expect(loading.showsProgress)
        #expect(loading.title == "Collecting the first Calder snapshot")
        #expect(loading.line == "Capacity appears as soon as it lands; Terminal and Files work already.")
        #expect(ClusterEmptyState.firstSnapshot(clusterName: "Calder", tab: .jobs, isLoading: false).line.hasPrefix("Jobs appear"))
        #expect(loading.action == .openShell)
        #expect(ClusterEmptyState.firstSnapshot(clusterName: "Calder", tab: .storage, isLoading: false).line.hasPrefix("Storage appears"))
    }

    @Test("No shells: New Shell while live, Connect otherwise, nothing while signing in")
    func terminal() {
        #expect(TerminalEmptyState.make(clusterName: "AIRE", phase: .live).action == .openShell)
        #expect(TerminalEmptyState.make(clusterName: "AIRE", phase: .paused).action == .openShell)
        #expect(TerminalEmptyState.make(clusterName: "AIRE", phase: .notConnected).action == .connect)
        #expect(TerminalEmptyState.make(clusterName: "AIRE", phase: .off(hasCache: false)).action == .connect)
        let signingIn = TerminalEmptyState.make(clusterName: "AIRE", phase: .signingIn)
        #expect(signingIn.action == nil)
        #expect(signingIn.showsProgress)
    }

    @Test("No files yet: Open Home while live, Connect otherwise; the shared home in the tooltip")
    func files() {
        let live = FilesEmptyState.make(clusterName: "Calder", isLoggedIn: true, spaces: "home and scratch", sharingNote: "note")
        #expect(live.action == .openHome)
        #expect(live.line.contains("home and scratch"))
        #expect(live.help == "note")
        #expect(FilesEmptyState.make(clusterName: "Calder", isLoggedIn: false, spaces: "home", sharingNote: "").action == .connect)
        #expect(FilesEmptyState.sharingNote(for: .calder).hasPrefix("Home is shared"))
    }

    @Test("Every state is one line under its title")
    func oneLine() {
        let phases: [ClusterPresentation.Phase] = [.off(hasCache: false), .notConnected, .checking, .queued, .signingIn, .loadingFirstSnapshot, .live, .paused, .stale]
        for phase in phases {
            let content = cluster(phase)
            #expect(!content.title.isEmpty)
            #expect(!content.line.contains("\n"), "\(phase)")
        }
    }
}

// MARK: - Files footer legibility

@MainActor
@Suite("Files footer legibility")
struct FilesFooterLegibilityTests {
    /// WCAG relative luminance of an sRGB colour.
    private func luminance(_ color: NSColor) -> Double {
        func channel(_ value: CGFloat) -> Double {
            let v = Double(value)
            return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(color.redComponent) + 0.7152 * channel(color.greenComponent) + 0.0722 * channel(color.blueComponent)
    }

    private func contrast(_ a: NSColor, _ b: NSColor) -> Double {
        let (la, lb) = (luminance(a), luminance(b))
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    @Test("The capped-listing warning reads at 4.5:1 or better on the light window background")
    func cappedListingLegible() throws {
        // Sampled from the light Files render behind the footer.
        let background = NSColor(srgbRed: 246 / 255, green: 252 / 255, blue: 253 / 255, alpha: 1)
        let light = try #require(NSColor(FilesDashboard.itemsSummaryColor(truncated: true, in: .light)).usingColorSpace(.sRGB))
        #expect(contrast(light, background) >= 4.5)
        // Plain system orange, which the footer used before, measures about 2:1.
        let plain = try #require(NSColor(Color.orange).usingColorSpace(.sRGB))
        #expect(contrast(plain, background) < 3)
        // Dark mode keeps an orange legible on macOS 14's lighter dark
        // window too; an uncapped listing is quiet secondary text, the
        // app's legible secondary in both schemes.
        let darkBackground = TextContrast.background(isDark: true)
        let dark = TextContrast.resolved(FilesDashboard.itemsSummaryColor(truncated: true, in: .dark), isDark: true)
        #expect(contrast(TextContrast.composite(dark, over: darkBackground), darkBackground) >= 4.5)
        #expect(FilesDashboard.itemsSummaryColor(truncated: false, in: .dark) == AppColor.textSecondary)
        #expect(FilesDashboard.itemsSummaryColor(truncated: false, in: .light) == Color.secondary.legibleText(in: .light))
        #expect(FilesDashboard.itemsSummaryColor(truncated: false, in: .light) != Color.secondary)
    }
}

// MARK: - Confirmation wording

private func sessionWork(
    _ id: ClusterID,
    live: Bool = true,
    terminals: Int = 0,
    transfers: Int = 0
) -> SessionWork {
    SessionWork(
        clusterID: id,
        clusterName: id == .aire ? "AIRE" : "Calder",
        isLive: live,
        runningTerminals: terminals,
        activeTransfers: transfers
    )
}

@Suite("Session confirmation wording")
struct SessionConfirmationWordingTests {
    @Test("The terminal line never claims kinds of work it did not count")
    func terminalKindsAreExamples() {
        let two = SessionActionConfirmation(kind: .reconnect, work: [sessionWork(.aire, terminals: 2), sessionWork(.calder)], usesJumpHost: false)
        #expect(two.message.contains(
            "Open terminals there close: 2 running sessions (2 on AIRE), including whatever runs in them, "
                + "such as a shell, a job-log tail, unsaved edits or an srun allocation."
        ))
        #expect(!two.message.contains("including shells"))
        let one = SessionActionConfirmation(kind: .disconnect, work: [sessionWork(.calder, terminals: 1)], usesJumpHost: false)
        #expect(one.message.contains("1 running session, including whatever runs in it, such as"))
    }

    @Test("A reconnect says a missed push leaves the cluster signed out: the old session closes first")
    func reconnectFailureConsequence() {
        let single = SessionActionConfirmation(kind: .reconnect, work: [sessionWork(.calder)], usesJumpHost: false)
        #expect(single.message.hasPrefix(
            "Reconnecting replaces the Calder SSH session with a fresh sign-in: one Duo push. "
                + "The old session closes first: if the push is missed or declined, Calder stays signed out."
        ))
        let both = SessionActionConfirmation(kind: .reconnect, work: [sessionWork(.aire), sessionWork(.calder, live: false)], usesJumpHost: true)
        #expect(both.message.contains(
            "plus one for the rash jump host if its session has closed. "
                + "Each old session closes first: a cluster whose push is missed or declined stays signed out."
        ))
        // Nothing open to lose: no claim about an old session.
        let idle = SessionActionConfirmation(kind: .reconnect, work: [sessionWork(.calder, live: false)], usesJumpHost: false)
        #expect(!idle.message.contains("old session"))
        // Only a reconnect forces a teardown before signing in.
        let disconnect = SessionActionConfirmation(kind: .disconnect, work: [sessionWork(.calder, terminals: 1)], usesJumpHost: false)
        #expect(!disconnect.message.contains("old session"))
    }

    @Test("A disconnect that closes the rash jump master too says so, with both approvals to get back")
    func disconnectClosingJumpHost() {
        let closing = SessionActionConfirmation(
            kind: .disconnect,
            work: [sessionWork(.aire, transfers: 1)],
            usesJumpHost: true,
            closesJumpHost: true
        )
        #expect(closing.message.hasPrefix(
            "This ends the SSH session to AIRE and the rash jump host session, which no other cluster uses now. "
                + "Signing in again needs two Duo approvals: one for rash, then one for AIRE."
        ))
        // On rash but still shared with another cluster: rash stays open.
        let shared = SessionActionConfirmation(kind: .disconnect, work: [sessionWork(.aire, transfers: 1)], usesJumpHost: true)
        #expect(shared.message.hasPrefix("This ends the SSH session to AIRE. Signing in again needs a new Duo approval."))
        #expect(!shared.message.contains("rash"))
    }
}

// MARK: - Plain vs forced sign-in

@MainActor
@Suite("Plain sign-in and confirmed reconnect")
struct SignInEntryPointTests {
    private func model() -> AppModel {
        PreviewModels.fixtureModel { session, snapshot in
            session.installPreviewState(snapshot: snapshot, isLoggedIn: session.id == .aire)
        }
    }

    @Test("Reconnect… always asks, live or not, and starts nothing by itself")
    func reconnectAlwaysConfirms() throws {
        let model = model()
        let live = try #require(model.reconnectConfirmation([.aire]))
        #expect(live.kind == .reconnect)
        #expect(live.clusterIDs == [.aire])
        let notLive = try #require(model.reconnectConfirmation([.calder]))
        #expect(notLive.kind == .reconnect)
        #expect(model.sessions.allSatisfy { !$0.isLoginQueued && !$0.isLoggingIn })
    }

    @Test("Connect on a live cluster cannot replace it silently: it becomes a confirmed reconnect")
    func connectOnLiveConfirms() throws {
        let model = model()
        let confirmation = try #require(model.signInOrConfirm([.aire]))
        #expect(confirmation.kind == .reconnect)
        #expect(model.sessions.allSatisfy { !$0.isLoginQueued && !$0.isLoggingIn })
    }

    @Test("Connect on a cluster that is not live signs in plainly, with no dialog")
    func connectSignsInPlainly() {
        let model = model()
        // No username: the plain sign-in stops at its first check, which
        // proves the path taken without starting any helper.
        model.username = ""
        #expect(model.signInOrConfirm([.calder]) == nil)
        #expect(model.errorMessage == "Username is required.")
        #expect(model.sessions.allSatisfy { !$0.isLoginQueued && !$0.isLoggingIn })
    }

    @Test("Switched-off clusters are never targets")
    func disabledIgnored() throws {
        let model = model()
        let calder = try #require(model.session(for: .calder))
        calder.isEnabled = false
        #expect(model.reconnectConfirmation([.calder]) == nil)
        #expect(model.signInOrConfirm([.calder]) == nil)
        #expect(model.errorMessage == nil)
    }
}

// MARK: - Route change and disconnect

/// The route picker and Disconnect through fakes: no helper process, no
/// SSH (`ModelHarness` gives every session a `FakeBackend`).
@MainActor
@Suite("Route change and disconnect confirmations")
struct RouteChangeConfirmationTests {
    private func otherRoute(than route: ConnectionRoute) -> ConnectionRoute {
        route == .directVPN ? .rashJump : .directVPN
    }

    @Test("With live sessions the route switch asks first and closes nothing until confirmed")
    func liveSessionsConfirm() async throws {
        let harness = try ModelHarness()
        harness.model.start()
        try await waitUntil("both live") { harness.model.sessions.allSatisfy { $0.isLoggedIn && !$0.refreshInFlight } }
        let original = harness.model.connectionRoute
        let target = otherRoute(than: original)

        let confirmation = try #require(harness.model.changeRouteOrConfirm(to: target))
        #expect(confirmation.kind == .changeRoute(target))
        #expect(confirmation.clusterIDs == [.aire, .calder])
        #expect(confirmation.work.allSatisfy { $0.isLive && !$0.hasRunningWork })
        await settle()
        #expect(harness.model.connectionRoute == original)
        #expect(harness.backend(.aire).stopMasterCalls.isEmpty && harness.backend(.calder).stopMasterCalls.isEmpty)

        harness.model.perform(confirmation)
        #expect(harness.model.connectionRoute == target)
        try await waitUntil("previous masters closed") {
            harness.backend(.aire).stopMasterCalls.count == 1 && harness.backend(.calder).stopMasterCalls.count == 1
        }
        harness.model.prepareForTermination()
    }

    @Test("With nothing live, running or transferring the route switches at once")
    func nothingToLoseSwitches() throws {
        let harness = try ModelHarness()
        let target = otherRoute(than: harness.model.connectionRoute)
        #expect(harness.model.changeRouteOrConfirm(to: target) == nil)
        #expect(harness.model.connectionRoute == target)
        // Picking the current route is no change at all.
        #expect(harness.model.changeRouteOrConfirm(to: target) == nil)
    }

    @Test("A switched-off cluster keeps its master on a route change, so it is not named")
    func disabledNotNamed() async throws {
        let harness = try ModelHarness()
        harness.model.start()
        try await waitUntil("both live") { harness.model.sessions.allSatisfy { $0.isLoggedIn && !$0.refreshInFlight } }
        harness.session(.calder).isEnabled = false
        let confirmation = try #require(harness.model.changeRouteOrConfirm(to: otherRoute(than: harness.model.connectionRoute)))
        #expect(confirmation.clusterIDs == [.aire])
        harness.model.prepareForTermination()
    }

    @Test("The disconnect dialog closes the rash jump master exactly when disconnect() would")
    func disconnectJumpHostFollowsModel() async throws {
        var preferences = AppPreferences()
        preferences.route = .rashJump
        let harness = try ModelHarness(preferences: preferences)
        harness.model.start()
        try await waitUntil("both live") { harness.model.sessions.allSatisfy { $0.isLoggedIn && !$0.refreshInFlight } }

        let shared = try #require(harness.model.disconnectConfirmation(.aire))
        #expect(shared.kind == .disconnect)
        #expect(shared.usesJumpHost)
        #expect(!shared.closesJumpHost, "Calder still rides the jump master")

        harness.model.disconnect(.calder)
        try await waitUntil("Calder stopped") { harness.backend(.calder).stopMasterCalls.count == 1 && !harness.session(.calder).isLoggedIn }
        let last = try #require(harness.model.disconnectConfirmation(.aire))
        #expect(last.closesJumpHost)
        #expect(last.message.contains("two Duo approvals"))
        harness.model.prepareForTermination()
    }

    @Test("On the direct route a disconnect never mentions the jump host")
    func disconnectDirectRoute() async throws {
        var preferences = AppPreferences()
        preferences.route = .directVPN
        let harness = try ModelHarness(preferences: preferences)
        harness.model.start()
        try await waitUntil("both live") { harness.model.sessions.allSatisfy { $0.isLoggedIn && !$0.refreshInFlight } }
        let confirmation = try #require(harness.model.disconnectConfirmation(.calder))
        #expect(!confirmation.usesJumpHost && !confirmation.closesJumpHost)
        #expect(!confirmation.message.contains("rash"))
        harness.model.prepareForTermination()
    }

    @Test("Disconnect with no terminal or transfer runs at once; the session's work is read from the model")
    func disconnectWithoutWork() async throws {
        let harness = try ModelHarness()
        harness.model.start()
        try await waitUntil("both live") { harness.model.sessions.allSatisfy { $0.isLoggedIn && !$0.refreshInFlight } }
        let work = try #require(harness.model.sessionWork(on: [.aire]).first)
        #expect(work == SessionWork(clusterID: .aire, clusterName: "AIRE", isLive: true, runningTerminals: 0, activeTransfers: 0))

        #expect(harness.model.disconnectOrConfirm(.aire) == nil)
        try await waitUntil("AIRE stopped") { harness.backend(.aire).stopMasterCalls.count == 1 }
        // A reconnect always asks, and its message now covers transfers too.
        let reconnect = try #require(harness.model.reconnectConfirmation([.calder]))
        #expect(reconnect.work.map(\.clusterID) == [.calder])
        harness.model.prepareForTermination()
    }
}

// MARK: - Keyboard navigation

@Suite("Next and previous cluster")
struct ClusterNavigationTests {
    private let clusters: [ClusterID] = [.aire, .calder]

    @Test("⇧⌘] and ⇧⌘[ step through the clusters in sidebar order and wrap around")
    func steps() {
        #expect(ClusterNavigation.next(from: .cluster(.aire), in: clusters) == .cluster(.calder))
        #expect(ClusterNavigation.next(from: .cluster(.calder), in: clusters) == .cluster(.aire))
        #expect(ClusterNavigation.previous(from: .cluster(.aire), in: clusters) == .cluster(.calder))
        #expect(ClusterNavigation.previous(from: .cluster(.calder), in: clusters) == .cluster(.aire))
    }

    @Test("From the overview: the first cluster forward, the last one back")
    func fromOverview() {
        #expect(ClusterNavigation.next(from: .overview, in: clusters) == .cluster(.aire))
        #expect(ClusterNavigation.previous(from: .overview, in: clusters) == .cluster(.calder))
        #expect(ClusterNavigation.next(from: .overview, in: []) == .overview)
        #expect(ClusterNavigation.next(from: .cluster(.aire), in: [.aire]) == .cluster(.aire))
    }
}

// MARK: - Window size

@Suite("Window size constants")
struct WindowSizeTests {
    @Test("The detail column keeps 660 pt beside the sidebar's ideal width, under the toolbar")
    @MainActor
    func detailSize() {
        #expect(ContentView.minimumWindowSize == CGSize(width: 880, height: 600))
        #expect(ContentView.sidebarMinimumWidth == 200)
        #expect(ContentView.sidebarIdealWidth == 220)
        #expect(ContentView.sidebarMaximumWidth == 280)
        #expect(ContentView.minimumDetailSize.width == 660)
        #expect(ContentView.minimumDetailSize.width == ContentView.minimumWindowSize.width - ContentView.sidebarIdealWidth)
        #expect(ContentView.minimumDetailSize.height == ContentView.minimumWindowSize.height - ContentView.toolbarHeight)
        #expect(ContentView.minimumContentHeight == ContentView.minimumDetailSize.height)
        #expect(MinimumWindowLayoutTests.detailWidth == ContentView.minimumDetailSize.width)
        #expect(MinimumWindowLayoutTests.detailHeight == ContentView.minimumDetailSize.height)
    }
}
