import HPCCore
import SwiftUI

// MARK: - Content

/// A page with nothing to show yet, or waiting on something: a symbol (a
/// spinner while something is under way), a title, one line and at most one
/// button, centred. No numbered steps, no card. Built from plain values so
/// every state is unit-tested; `EmptyStateView` draws it.
struct EmptyStateContent: Equatable {
    enum Action: Equatable {
        /// Connect, through the window's `SignInFlow` (sheet or direct).
        case connect
        case cancelSignIn
        case turnOn
        case resume
        /// Opens Settings > General with its Advanced rows, where the
        /// project root (what every setup problem on this Mac is about) is.
        case checkSetup
        case openShell
        case openHome

        var title: String {
            switch self {
            case .connect: return "Connect"
            case .cancelSignIn: return "Cancel"
            case .turnOn: return "Turn on monitoring"
            case .resume: return "Resume"
            case .checkSetup: return "Check Settings…"
            case .openShell: return "New shell"
            case .openHome: return "Open home"
            }
        }

        /// The way forward is prominent; stopping or checking is not.
        var isProminent: Bool {
            switch self {
            case .cancelSignIn, .checkSetup:
                return false
            default:
                return true
            }
        }
    }

    let systemImage: String
    var showsProgress = false
    let title: String
    let line: String
    var action: Action?
    /// The whole story when the line is a first line or a summary.
    var help: String?
}

/// The cluster page while it has no tabs to show: not connected, signing
/// in, checking, off, paused, or a setup problem on this Mac. Every title
/// and action follows the shared `ClusterPresentation`, so the page agrees
/// with the sidebar row, the overview card and the menu bar.
enum ClusterEmptyState {
    struct Input {
        var clusterName: String
        var phase: ClusterPresentation.Phase
        var presentationDetail: String
        /// The last refresh failure, unless it was only "no session yet"
        /// for a cluster nobody signed in to.
        var failure: RefreshFailure?
        /// An error from something the user did (a sign-in that failed).
        var errorMessage: String?
        var runningTerminals = 0
    }

    static func make(_ input: Input) -> EmptyStateContent {
        let name = input.clusterName
        switch input.phase {
        case .off(let hasCache):
            var help = "\(name) is not being polled."
            if hasCache {
                help += " Its last snapshot is hidden while monitoring is off, so days-old jobs never pass for current ones."
            }
            let line = input.runningTerminals > 0
                ? "\(input.runningTerminals) terminal session\(input.runningTerminals == 1 ? " is" : "s are") still running; turn monitoring on to reach \(input.runningTerminals == 1 ? "it" : "them")."
                : "Turn it on to load \(name)'s jobs, GPUs and storage."
            return EmptyStateContent(systemImage: "power", title: "\(name) monitoring is off", line: line, action: .turnOn, help: help)
        case .paused:
            return EmptyStateContent(systemImage: "pause.circle", title: "\(name) monitoring is paused", line: input.presentationDetail, action: .resume)
        case .signingIn, .queued:
            let isQueued = input.phase == .queued
            return EmptyStateContent(
                systemImage: "person.badge.key",
                showsProgress: true,
                title: isQueued ? "Waiting to sign in to \(name)" : "Signing in to \(name)",
                line: input.presentationDetail,
                action: .cancelSignIn,
                help: "Cancel: " + ClusterStatusContent.cancelSignInHelp(clusterName: name, isQueued: isQueued)
            )
        case .checking:
            // A probe is about to confirm (or rule out) a live session:
            // Connect here would force a sign-in that tears it down.
            return EmptyStateContent(systemImage: "antenna.radiowaves.left.and.right", showsProgress: true, title: "Checking \(name)", line: input.presentationDetail)
        case .loadingFirstSnapshot, .live:
            return EmptyStateContent(systemImage: "server.rack", showsProgress: true, title: "Loading \(name)", line: "Collecting the first \(name) snapshot…")
        case .notConnected, .stale:
            break
        }
        if let failure = input.failure, failure.kind == .configuration {
            // No sign-in fixes it, and one still costs a Duo push: the
            // button opens where the fix is.
            return EmptyStateContent(
                systemImage: "wrench.and.screwdriver",
                title: "Fix the setup on this Mac",
                line: failure.message,
                action: .checkSetup,
                help: "\(failure.message)\n\nCheck Project root in Settings > General, under Advanced: it must be your checkout of this repository. A sign-in before the fix still costs a Duo push, and no snapshot loads."
            )
        }
        let error = input.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let error, !error.isEmpty, !(input.failure?.describes(error) ?? false) {
            return EmptyStateContent(
                systemImage: "exclamationmark.triangle",
                title: "Not connected to \(name)",
                line: ClusterStatusContent.firstLine(error),
                action: .connect,
                help: error
            )
        }
        if let failure = input.failure {
            return EmptyStateContent(
                systemImage: "wifi.exclamationmark",
                title: "Not connected to \(name)",
                line: failure.message,
                action: .connect,
                help: failure.detailsText(userMessage: nil)
            )
        }
        return EmptyStateContent(
            systemImage: "bolt.horizontal.circle",
            title: "Not connected to \(name)",
            line: input.presentationDetail,
            action: .connect,
            help: "Sign in to \(name); a session that is still open is reused without a Duo push."
        )
    }

    /// A tab that needs a snapshot, while the session is up but none has
    /// landed yet: Terminal and Files already work.
    static func firstSnapshot(clusterName: String, tab: DashboardTab, isLoading: Bool) -> EmptyStateContent {
        let verb = tab == .jobs ? "appear" : "appears"
        return EmptyStateContent(
            systemImage: tab.systemImage,
            showsProgress: isLoading,
            title: isLoading ? "Collecting the first \(clusterName) snapshot" : "No \(clusterName) snapshot yet",
            line: "\(tab.title) \(verb) as soon as it lands; Terminal and Files work already.",
            action: .openShell
        )
    }
}

/// The Terminal tab with no shell open.
enum TerminalEmptyState {
    static func make(clusterName name: String, phase: ClusterPresentation.Phase) -> EmptyStateContent {
        switch phase {
        case .live, .loadingFirstSnapshot:
            return EmptyStateContent(
                systemImage: "terminal",
                title: "No shells open",
                line: "Open a shell on the \(name) login node over the live session, with no password or Duo push. ⌘ Return opens one.",
                action: .openShell
            )
        case .paused:
            return EmptyStateContent(
                systemImage: "terminal",
                title: "No shells open",
                line: "Monitoring is paused, but a shell still works over a live session. ⌘ Return opens one.",
                action: .openShell
            )
        case .checking:
            return EmptyStateContent(
                systemImage: "terminal",
                showsProgress: true,
                title: "Checking \(name)'s session",
                line: "If it is still open, a shell uses it at once, with no password or Duo push.",
                action: .openShell
            )
        case .signingIn, .queued:
            return EmptyStateContent(
                systemImage: "terminal",
                showsProgress: true,
                title: "Signing in to \(name)",
                line: "Shells open over the new session without another Duo push."
            )
        case .off, .notConnected, .stale:
            return EmptyStateContent(
                systemImage: "terminal",
                title: "Connect to open a shell",
                line: "Shells use \(name)'s SSH session and never ask for a password.",
                action: .connect,
                help: "A shell checks for \(name)'s session first; New shell can still try one."
            )
        }
    }
}

/// The Files tab before its first listing.
enum FilesEmptyState {
    /// Which of the spaces are shared, from the profile's storage kinds
    /// rather than hard-coded paths: the tooltip.
    static func sharingNote(for profile: ClusterProfile) -> String {
        let hasClusterOnlySpaces = profile.storage.contains {
            !StorageKind(label: $0.label).isSharedAcrossClusters
        }
        let shared = "Home is shared: the same files on \(FileBrowserModel.sharedHomeClusterList)"
        return hasClusterOnlySpaces
            ? "\(shared); the other spaces belong to \(profile.displayName) alone."
            : "\(shared)."
    }

    /// `spaces`: "home, scratch, and flash".
    static func make(clusterName name: String, isLoggedIn: Bool, spaces: String, sharingNote: String) -> EmptyStateContent {
        if isLoggedIn {
            return EmptyStateContent(
                systemImage: "folder",
                title: "Browse \(name)'s files",
                line: "Your \(spaces) spaces over the live session, with no password or Duo push.",
                action: .openHome,
                help: sharingNote
            )
        }
        return EmptyStateContent(
            systemImage: "folder",
            title: "Connect to browse \(name)'s files",
            line: "The file browser uses \(name)'s SSH session.",
            action: .connect,
            help: sharingNote
        )
    }
}

// MARK: - Views

/// The cluster page without tabs: `ClusterEmptyState` for its session.
struct ClusterEmptyStateView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var session: ClusterSession

    @Environment(\.signInFlow) private var signInFlow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let presentation = session.presentation
        let content = ClusterEmptyState.make(ClusterEmptyState.Input(
            clusterName: session.displayName,
            phase: presentation.phase,
            presentationDetail: presentation.detail,
            failure: shownFailure,
            errorMessage: session.errorMessage,
            runningTerminals: session.terminals.sessions.filter(\.isRunning).count
        ))
        EmptyStateView(
            content: content,
            // Switching a cluster on mid-sign-in would queue its probe
            // behind a chain it is not part of.
            isActionDisabled: content.action == .turnOn && model.isAnyLoginActive
        ) { action in
            perform(action, content: content)
        }
        .animation(AppMotion.tabSwitch, value: presentation.phase)
    }

    /// The expected "no session yet" of a cluster nobody signed in to is
    /// not a failure worth a line.
    private var shownFailure: RefreshFailure? {
        guard let failure = session.lastRefreshFailure else {
            return nil
        }
        if failure.kind == .transport, session.lastFailureWasMissingMaster {
            return nil
        }
        return failure
    }

    private func perform(_ action: EmptyStateContent.Action, content: EmptyStateContent) {
        switch action {
        case .connect:
            signInFlow?.connect([session.id])
        case .cancelSignIn:
            session.cancelLogin()
        case .turnOn:
            session.isEnabled = true
        case .resume:
            session.togglePause()
        case .checkSetup:
            SettingsTab.general.open(with: openSettings, showingAdvanced: true)
        case .openShell, .openHome:
            break
        }
    }
}

/// Draws one `EmptyStateContent` with the system's unavailable-content
/// layout.
struct EmptyStateView: View {
    let content: EmptyStateContent
    var isActionDisabled = false
    let onAction: (EmptyStateContent.Action) -> Void

    var body: some View {
        ContentUnavailableView {
            Label {
                Text(content.title)
            } icon: {
                if content.showsProgress {
                    ProgressView()
                } else {
                    Image(systemName: content.systemImage)
                }
            }
        } description: {
            Text(content.line)
        } actions: {
            if let action = content.action {
                actionButton(action)
            }
        }
        // Centred in whatever space the page leaves it.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .help(content.help ?? content.line)
    }

    @ViewBuilder
    private func actionButton(_ action: EmptyStateContent.Action) -> some View {
        let button = Button(action.title, role: action == .cancelSignIn ? .cancel : nil) {
            onAction(action)
        }
        .disabled(isActionDisabled)
        if action.isProminent {
            button.buttonStyle(.borderedProminent)
        } else {
            button.buttonStyle(.bordered)
        }
    }
}
