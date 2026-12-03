import HPCCore
import AppKit
import SwiftTerm
import SwiftUI

// SwiftTerm exports its own `Color`; without this shadow every bare `Color`
// in the file is ambiguous between SwiftTerm.Color and SwiftUI.Color.
private typealias Color = SwiftUI.Color

/// Terminal tab of one cluster's dashboard: one slim strip of tabs (state
/// dot, title, close; a log tail names its job) over the active terminal,
/// which fills the page. The quick commands are a menu in the tab row
/// (`TerminalTabActions`). Sessions live in the cluster's own `TerminalManager`
/// (`session.terminals`), so switching tabs or clusters never interrupts a
/// running ssh, and everything here — new shells, chips, restarts — goes
/// to this cluster only. The header names the cluster, so an AIRE terminal
/// and a Calder terminal are never mistaken for each other.
struct TerminalDashboard: View {
    @ObservedObject var session: ClusterSession
    @ObservedObject var manager: TerminalManager
    @Environment(\.signInFlow) private var signInFlow

    private var clusterName: String { session.displayName }

    var body: some View {
        let _ = RenderCounter.tick("TerminalDashboard")
        VStack(alignment: .leading, spacing: Spacing.item) {
            if !manager.sessions.isEmpty {
                sessionStrip
            }

            if case .sessionLimit(let limit) = manager.notice {
                SessionLimitBanner(
                    clusterName: clusterName,
                    limit: limit,
                    runningTailCount: manager.runningTailSessions.count,
                    onCloseTails: { manager.closeRunningTails() },
                    onDismiss: { manager.dismissNotice() }
                )
                .transition(AppMotion.slide(.top))
            }

            if let terminal = manager.activeSession {
                TerminalSessionPane(session: terminal) {
                    // Fresh settings, so a restart follows a route or host
                    // change made since the session was opened.
                    manager.restart(terminal, settings: session.settings)
                }
            } else {
                EmptyStateView(content: TerminalEmptyState.make(clusterName: clusterName, phase: session.presentation.phase)) { action in
                    switch action {
                    case .connect:
                        signInFlow?.connect([session.id])
                    default:
                        manager.openShell(settings: session.settings)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .animation(AppMotion.tabSwitch, value: manager.sessions.isEmpty)
        .animation(AppMotion.banner, value: manager.notice)
        // Keyed by cluster: the same view slot is reused when the sidebar
        // switches clusters, so plain onAppear would miss that switch and
        // leave this cluster's terminals at a stale text size.
        .task(id: session.id) {
            manager.adoptSharedFontSize()
        }
    }

    // MARK: Session strip

    /// One slim strip of tabs, hairlines between them.
    private var sessionStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                ForEach(Array(manager.sessions.enumerated()), id: \.element.id) { index, terminal in
                    if index > 0 {
                        Rectangle()
                            .fill(AppColor.hairline)
                            .frame(width: 1, height: 14)
                    }
                    SessionTab(
                        session: terminal,
                        isActive: manager.activeSession?.id == terminal.id,
                        onSelect: { manager.activeSessionID = terminal.id },
                        onClose: { requestClose(terminal) }
                    )
                }
            }
        }
        .animation(AppMotion.tabSwitch, value: manager.sessions.count)
        .accessibilityLabel("\(clusterName) terminal sessions")
    }

    /// Closing a connected shell or command ends whatever runs in it — an
    /// unsaved vim buffer, an `srun --pty` allocation that queued for hours —
    /// so it asks first (unless the person opted out). Tails, finished and
    /// never-connected tabs close at once: nothing is lost.
    private func requestClose(_ terminal: TerminalSession) {
        guard terminal.closingEndsWork, !TerminalCloseConfirmation.isSuppressed else {
            manager.close(terminal)
            return
        }
        TerminalCloseConfirmation.confirm(sessionTitle: terminal.title, clusterName: clusterName) { confirmed in
            if confirmed {
                manager.close(terminal)
            }
        }
    }
}

// MARK: - Terminal pane

private struct TerminalSessionPane: View {
    @ObservedObject var session: TerminalSession
    let onRestart: () -> Void

    var body: some View {
        // The status bar sits BELOW the terminal, never over it: the last
        // rows are exactly where ssh prints its final error ("Shared
        // connection to … closed.") and where the not-connected message
        // appears. SwiftTerm keeps the cursor row visible as it shrinks.
        VStack(spacing: Spacing.item) {
            TerminalHostView(session: session)
                .id(session.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // Round the dark terminal surface itself so its corners never
                // poke square into the card's rounded chrome.
                .clipShape(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))

            if let bar = statusBarContent {
                statusBar(bar)
            }
        }
        // The terminal fills the page: no card around it.
        .animation(AppMotion.banner, value: session.status)
        .animation(AppMotion.banner, value: session.isConnectionStalled)
    }

    private struct StatusBarContent {
        let presentation: TerminalStatusPresentation
        let text: String
        let showsAction: Bool
    }

    /// nil while the session is healthy. A normal connect takes well under a
    /// second, so "connecting" only earns a bar once it has stalled.
    private var statusBarContent: StatusBarContent? {
        let presentation = session.statusPresentation
        switch session.status {
        case .running:
            return nil
        case .connecting:
            guard session.isConnectionStalled else {
                return nil
            }
            return StatusBarContent(
                presentation: TerminalStatusPresentation(
                    label: "no response",
                    tone: .warning,
                    systemImage: "hourglass",
                    actionTitle: nil,
                    help: presentation.help
                ),
                text: "No response from \(session.clusterName) yet — its SSH session may be stale after a sleep "
                    + "or network change. Use Connect to sign in to \(session.clusterName) again.",
                showsAction: false
            )
        case .exited, .sessionUnavailable:
            return StatusBarContent(presentation: presentation, text: presentation.label, showsAction: true)
        }
    }

    private func statusBar(_ content: StatusBarContent) -> some View {
        let presentation = content.presentation
        return HStack(spacing: Spacing.item) {
            Image(systemName: presentation.systemImage)
                .foregroundStyle(presentation.tone.color)
                .accessibilityHidden(true)
            Text(content.text)
                .font(AppFont.caption.monospacedDigit().weight(.medium))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Spacing.item)
            if content.showsAction, let actionTitle = presentation.actionTitle {
                Button(actionTitle, action: onRestart)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .accessibilityLabel("\(actionTitle) \(session.title) on \(session.clusterName)")
            }
        }
        .padding(.horizontal, Spacing.group)
        .padding(.vertical, Spacing.iconToLabel)
        .groupSurface(padding: 0)
        .help(presentation.help)
        .transition(AppMotion.slide(.bottom))
        // .contain (not .combine) keeps the button its own element, so
        // VoiceOver can reach Restart/Retry directly.
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(session.title): \(content.text). \(presentation.help)")
    }
}

/// Hosts the session's long-lived `LocalProcessTerminalView`. Recreated per
/// session via `.id(session.id)` so switching sessions swaps NSViews while
/// the underlying processes keep running.
private struct TerminalHostView: NSViewRepresentable {
    let session: TerminalSession

    func makeNSView(context: Context) -> HPCTerminalView {
        let view = session.terminalView
        DispatchQueue.main.async {
            view.window?.makeFirstResponder(view)
        }
        return view
    }

    func updateNSView(_ nsView: HPCTerminalView, context: Context) {}
}

// MARK: - Session tab

private struct SessionTab: View {
    @ObservedObject var session: TerminalSession
    let isActive: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    @State private var isHovered = false
    /// The close button shows while the keyboard is on it, so its focus
    /// ring is seen.
    @FocusState private var closeFocused: Bool

    var body: some View {
        let presentation = session.statusPresentation
        let label = TerminalTabLabel.make(kind: session.kind, title: session.title, clusterName: session.clusterName)
        HStack(spacing: Spacing.iconToLabel) {
            // The tab itself is a button, so the keyboard (Full Keyboard
            // Access) reaches it; the close button sits beside it, not in it.
            Button(action: onSelect) {
                HStack(spacing: Spacing.iconToLabel) {
                    Group {
                        if session.status == .connecting {
                            ProgressView()
                                .controlSize(.mini)
                                .frame(width: 9, height: 9)
                        } else {
                            Circle()
                                .fill(presentation.tone.color)
                                .frame(width: 6, height: 6)
                        }
                    }
                    .accessibilityHidden(true)
                    if let systemImage = label.systemImage {
                        Image(systemName: systemImage)
                            .font(AppFont.caption)
                            .foregroundStyle(AppColor.textSecondary)
                            .accessibilityHidden(true)
                    }
                    Text(label.text)
                        .font(AppFont.caption.weight(isActive ? .semibold : .regular))
                        .foregroundStyle(isActive ? AppColor.textPrimary : AppColor.textSecondary)
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(label.text) on \(session.clusterName), \(presentation.label)")
            .accessibilityAddTraits(isActive ? [.isSelected] : [])
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(AppSymbol.control)
                    .imageScale(.small)
                    // The glyph stays small; the hit area does not.
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(AppColor.textSecondary)
            .focused($closeFocused)
            .opacity(isActive || isHovered || closeFocused ? 1 : 0)
            .help(session.closingEndsWork ? "Close (asks first: the session is still running)" : "Close")
            .accessibilityLabel("Close \(label.text) on \(session.clusterName)")
        }
        .padding(.leading, Spacing.item)
        .padding(.trailing, Spacing.tight)
        .padding(.vertical, Spacing.tight)
        .background {
            if isActive {
                RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                    .fill(AppColor.selectionFill)
            } else if isHovered {
                RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                    .fill(AppColor.hoverFill)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
        .onHover { isHovered = $0 }
        .help("\(label.help) — \(presentation.label). \(presentation.help)")
        .animation(AppMotion.selection, value: isActive)
        .animation(AppMotion.selection, value: isHovered)
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Session limit

/// Shown instead of starting ssh when the cluster already has
/// `TerminalManager.maxConcurrentSessions` running tabs. Without it the new
/// tab would die with "exited (255)" and the collector, sharing the same
/// connection, would be refused alongside it.
private struct SessionLimitBanner: View {
    let clusterName: String
    let limit: Int
    let runningTailCount: Int
    let onCloseTails: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.item) {
            Image(systemName: "rectangle.stack.badge.minus")
                .foregroundStyle(StatusTone.warning.color)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Spacing.hairline) {
                Text("Close a tab first")
                    .font(AppFont.caption.weight(.semibold))
                Text(
                    "\(clusterName) already has \(limit) terminal sessions open. Each tab uses one of the "
                        + "cluster connection's limited sessions, which the monitor and file transfers need too."
                )
                .font(AppFont.caption)
                .foregroundStyle(AppColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Spacing.item)
            if runningTailCount > 0 {
                Button(runningTailCount == 1 ? "Close 1 log tail" : "Close \(runningTailCount) log tails", action: onCloseTails)
                    .controlSize(.small)
                    .help("Log tails never end on their own; the logs stay on \(clusterName).")
            }
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(AppFont.caption.weight(.semibold))
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(AppColor.textSecondary)
            .accessibilityLabel("Dismiss")
        }
        .groupSurface(padding: Spacing.group)
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Close confirmation

/// Asks before a tab's running session is ended. AppKit's alert (not a
/// SwiftUI dialog) for its "Don't ask again" checkbox on macOS 13.
@MainActor
enum TerminalCloseConfirmation {
    static let suppressionDefaultsKey = "TerminalSkipCloseConfirmation"

    static var isSuppressed: Bool {
        UserDefaults.standard.bool(forKey: suppressionDefaultsKey)
    }

    static func confirm(
        sessionTitle: String,
        clusterName: String,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Close “\(sessionTitle)” on \(clusterName)?"
        alert.informativeText = "Its SSH session and anything running in it — an editor, an interactive job — will end."
        let closeButton = alert.addButton(withTitle: "Close")
        closeButton.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don’t ask again"
        let finish: @MainActor (NSApplication.ModalResponse) -> Void = { response in
            let confirmed = response == .alertFirstButtonReturn
            if confirmed, alert.suppressionButton?.state == .on {
                UserDefaults.standard.set(true, forKey: suppressionDefaultsKey)
            }
            completion(confirmed)
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            alert.beginSheetModal(for: window) { response in
                MainActor.assumeIsolated {
                    finish(response)
                }
            }
        } else {
            finish(alert.runModal())
        }
    }
}

// MARK: - Styling

extension TerminalStatusPresentation.Tone {
    /// Status colours only.
    var color: SwiftUI.Color {
        switch self {
        case .live: return StatusTone.normal.color
        case .progress: return AppColor.textSecondary
        case .neutral: return AppColor.textSecondary
        case .warning: return StatusTone.warning.color
        case .failure: return StatusTone.critical.color
        }
    }
}
