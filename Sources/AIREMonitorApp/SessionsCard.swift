import HPCCore
import SwiftUI

/// The sidebar's "Sessions" card: how long each SSH session has been up
/// (so a renewal before a long unattended stretch is an informed choice),
/// Renew all, what a drop did, and how the sessions are shared with
/// Terminal and Claude sessions.
struct SessionsCard: View {
    @ObservedObject var model: AppModel
    @Binding var confirmation: SessionActionConfirmation?
    @State private var showsSharingDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.group) {
            HStack(alignment: .firstTextBaseline) {
                SectionTitle(title: "Sessions", subtitle: "Time since each sign-in")
                Spacer(minLength: Spacing.item)
                Button("Renew all…") {
                    confirmation = model.renewConfirmation()
                }
                .controlSize(.small)
                .disabled(model.isAnyLoginActive || model.enabledSessions.isEmpty)
                .help("Sign in to every session again from scratch, so each starts a fresh clock — e.g. before leaving jobs running overnight. One Duo push per session; asks first.")
            }

            // Ages tick by themselves; passes refresh the start times.
            TimelineView(.periodic(from: .now, by: 30)) { context in
                VStack(alignment: .leading, spacing: Spacing.iconToLabel) {
                    ForEach(rows(now: context.date)) { row in
                        SessionAgeRow(row: row)
                    }
                }
            }

            Divider()

            Toggle("Share with Terminal and Claude sessions", isOn: $model.shareSessions)
                .toggleStyle(.checkbox)
                .disabled(model.isAwayModeOn)
                .help(model.isAwayModeOn ? SessionsSettingsText.sharingLockedHelp : SessionsSettingsText.sharingHelp)
            if model.isAwayModeOn {
                Text(SessionsSettingsText.sharingLockedNote)
                    .font(AppFont.caption)
                    .foregroundStyle(AppColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.shareSessions {
                sharingSummary
            }

            Toggle("Sign in again after a drop", isOn: $model.reconnectAutomatically)
                .toggleStyle(.checkbox)
                .help(SessionsSettingsText.reconnectHelp)
            VStack(alignment: .leading, spacing: Spacing.iconToLabel) {
                Toggle("Also while I'm away", isOn: $model.reconnectWhileAway)
                    .toggleStyle(.checkbox)
                    .disabled(!model.reconnectAutomatically)
                    .help(SessionsSettingsText.awayHelp)
                if model.isAwayModeOn {
                    VStack(alignment: .leading, spacing: Spacing.iconToLabel) {
                        QuietHoursControls(quietHours: $model.quietHours)
                        RetryWaitControl(minutes: $model.retryWaitMinutes)
                    }
                    .padding(.leading, Spacing.pageMargin)
                }
            }
            .padding(.leading, Spacing.pageMargin)
            if let readiness = readinessNote {
                VStack(alignment: .leading, spacing: Spacing.tight) {
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.item) {
                        Text(readiness)
                            .font(AppFont.caption)
                            .foregroundStyle(Color.orange.legibleText(in: colorScheme))
                            .fixedSize(horizontal: false, vertical: true)
                        if model.autoConnectReadiness.missing.contains(.keychainAccess) {
                            Button("Allow now") {
                                model.allowKeychainAccessNow()
                            }
                            .controlSize(.small)
                            .help(SessionsSettingsText.allowNowHelp)
                        }
                    }
                    if let hint = model.keychainAllowHint {
                        Text(hint)
                            .font(AppFont.caption)
                            .foregroundStyle(AppColor.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Text(reconnectFootnote)
                .font(AppFont.caption)
                .foregroundStyle(AppColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if let budgetNote {
                Text(budgetNote)
                    .font(AppFont.caption)
                    .foregroundStyle(Color.orange.legibleText(in: colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(AppFont.body)
        .groupSurface()
    }

    @Environment(\.colorScheme) private var colorScheme

    /// While away and not armed: what it waits for.
    private var readinessNote: String? {
        guard case .notReady(let missing) = model.autoConnectReadiness else {
            return nil
        }
        return SessionsSettingsText.readinessNote(missing)
    }

    // MARK: Rows

    struct Row: Identifiable {
        enum Tone {
            case live
            case aging
            case dropped
            case idle
        }
        let id: String
        let name: String
        let detail: String
        let tone: Tone
        let help: String
    }

    private func rows(now: Date) -> [Row] {
        var rows: [Row] = []
        let report = model.sharingReport
        let clusterNames = Set(model.sessions.map(\.id.rawValue))
        // The shared jump master first: every tunnelled cluster rides it.
        for status in report.sessions where !clusterNames.contains(status.name) {
            rows.append(liveRow(id: status.name, name: status.displayName, since: status.since, now: now, jump: true))
        }
        for session in model.enabledSessions {
            if let status = report.session(named: session.id.rawValue), session.isLoggedIn {
                rows.append(liveRow(id: status.name, name: session.displayName, since: status.since, now: now, jump: false))
            } else {
                rows.append(notLiveRow(session, now: now))
            }
        }
        return rows
    }

    private func liveRow(id: String, name: String, since: Date?, now: Date, jump: Bool) -> Row {
        guard let since else {
            return Row(id: id, name: name, detail: "Live", tone: .live, help: "Live; its start time is unknown.")
        }
        let age = now.timeIntervalSince(since)
        let aging = age >= SessionAge.renewSuggestedAfter
        let started = since.formatted(date: .omitted, time: .shortened)
        return Row(
            id: id,
            name: name,
            detail: "up \(SessionAge.text(age))" + (aging ? " — renew soon" : ""),
            tone: aging ? .aging : .live,
            help: (jump ? "The shared rash jump session, signed in at \(started)." : "Signed in at \(started).")
                + (aging ? " Sessions have ended about 12 h after the VPN session began; Renew all starts every clock over." : "")
        )
    }

    private func notLiveRow(_ session: ClusterSession, now: Date) -> Row {
        let name = session.displayName
        guard let drop = model.lastDrops[session.id], !session.isLoggedIn else {
            let detail = session.isLoggingIn || session.isLoginQueued ? "signing in…" : "not signed in"
            return Row(id: session.id.rawValue, name: name, detail: detail, tone: .idle, help: "")
        }
        let note = SessionDropNote.make(drop: drop, next: model.reconnectNext(for: session.id, now: now), now: now, calendar: model.wallCalendar)
        let lasted = note.lasted.map { " after \($0)" } ?? ""
        return Row(
            id: session.id.rawValue,
            name: name,
            detail: note.cardText,
            tone: .dropped,
            help: note.whileAppClosed
                ? "The \(name) session ended \(note.atText), while the app was not running."
                : "The \(name) session ended on its own at \(note.when)\(lasted) (sleep, a network change or the VPN ending)."
        )
    }

    // MARK: Sharing

    @ViewBuilder
    private var sharingSummary: some View {
        let report = model.sharingReport
        let linked = report.aliases.filter { $0.state == .linked }.map(\.alias)
        let held = report.aliases.filter {
            if case .heldByOtherSession = $0.state { return true }
            return false
        }
        VStack(alignment: .leading, spacing: Spacing.tight) {
            if report.sessions.isEmpty {
                Text("Nothing to share until a session is live.")
            } else if linked.isEmpty {
                Text("No ~/.ssh/config alias matches yet; use `hpc-session run <name> -- <command>` or `ssh -S ~/.ssh/ctl/<name>.sock <host>`.")
            } else {
                Text(linked.map { "ssh \($0)" }.joined(separator: " · "))
                    .textSelection(.enabled)
            }
            if !held.isEmpty {
                Text("\(held.map(\.alias).joined(separator: ", ")): your own session holds \(held.count == 1 ? "it" : "them") — linked once \(held.count == 1 ? "it ends" : "they end").")
            }
            DisclosureGroup(isExpanded: $showsSharingDetails) {
                sharingDetails
                    .padding(.top, Spacing.tight)
            } label: {
                Text("Details")
            }
        }
        .font(AppFont.caption)
        .foregroundStyle(AppColor.textSecondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var sharingDetails: some View {
        VStack(alignment: .leading, spacing: Spacing.tight) {
            ForEach(model.sharingReport.sessions) { status in
                if let link = status.stableLinkPath {
                    Text("\(status.displayName): \((link as NSString).abbreviatingWithTildeInPath)")
                        .textSelection(.enabled)
                }
            }
            ForEach(model.sharingReport.aliases) { alias in
                Text("ssh \(alias.alias): \(SessionsSettingsText.describe(alias.state))")
            }
            Text("Claude sessions: `scripts/hpc-session status`, `wait <name>`, `run <name> -- <command>` never prompt, and `run --wait S` waits for a down session to come back. `ssh -O exit <alias>` would close the app's session too.")
        }
    }

    private var reconnectFootnote: String {
        SessionsSettingsText.reconnectFootnote(
            reconnectAutomatically: model.reconnectAutomatically,
            awayModeOn: model.isAwayModeOn,
            passwordUsable: model.rememberPassword && model.hasSavedPassword && !model.savedPasswordRejected,
            route: model.connectionRoute
        )
    }

    /// While away: the push budget, once it holds anything back.
    private var budgetNote: String? {
        guard model.isAwayModeOn else {
            return nil
        }
        return SessionsSettingsText.budgetNote(
            model.autoReconnect.budget,
            retryWait: TimeInterval(model.retryWaitMinutes * 60),
            now: model.currentTime,
            calendar: model.wallCalendar
        )
    }
}

/// "Try again after [15 min]": R, the wait after a first unanswered push
/// while away (3R after a second; a third stops automatic sign-in).
struct RetryWaitControl: View {
    @Binding var minutes: Int

    var body: some View {
        HStack(spacing: Spacing.iconToLabel) {
            Text("Try again after")
            Picker("Try again after", selection: $minutes) {
                ForEach(PushBudget.retryWaitChoices, id: \.self) { choice in
                    Text("\(choice) min").tag(choice)
                }
            }
            .labelsHidden()
            .fixedSize()
        }
        .help(Self.help)
    }

    static let help = "After a Duo push nobody answers, the next automatic push waits this long, the one after three times as long, and a third unanswered push stops automatic sign-in until you sign in. Coming back to the Mac during a wait tries at once."
}

/// "Quiet hours [00:00] to [08:00]": no automatic sign-in in between. Times
/// are the Mac's wall clock, so a window may cross midnight.
struct QuietHoursControls: View {
    @Binding var quietHours: QuietHours

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.tight) {
            HStack(spacing: Spacing.iconToLabel) {
                Toggle("Quiet hours", isOn: $quietHours.isEnabled)
                    .toggleStyle(.checkbox)
                    .fixedSize()
                    .help("No automatic sign-in between these times (your Mac's local time), even if the Mac seems in use; a session that drops then signs in again when they end.")
                DatePicker("Quiet hours start", selection: time(\.start), displayedComponents: .hourAndMinute)
                    .labelsHidden()
                    .datePickerStyle(.field)
                    .fixedSize()
                    .disabled(!quietHours.isEnabled)
                Text("to")
                    .foregroundStyle(AppColor.textSecondary)
                DatePicker("Quiet hours end", selection: time(\.end), displayedComponents: .hourAndMinute)
                    .labelsHidden()
                    .datePickerStyle(.field)
                    .fixedSize()
                    .disabled(!quietHours.isEnabled)
            }
            Text(Self.caption(quietHours))
                .font(AppFont.caption)
                .foregroundStyle(AppColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    static func caption(_ quietHours: QuietHours) -> String {
        guard quietHours.isEnabled else {
            return "No quiet hours: a Duo push may come at any time of day or night."
        }
        guard quietHours.isEffective else {
            return "Start and end are the same, so there are no quiet hours."
        }
        return "No automatic sign-in from \(clock(quietHours.start)) to \(clock(quietHours.end)); a drop then waits until \(clock(quietHours.end))."
    }

    /// A minute of the day in the user's time format ("08:00", "8:00 AM").
    static func clock(_ minute: Int) -> String {
        QuietHours.localClock(minute, calendar: .autoupdatingCurrent)
    }

    private func time(_ keyPath: WritableKeyPath<QuietHours, Int>) -> Binding<Date> {
        Binding(
            get: { QuietHours.date(forMinute: quietHours[keyPath: keyPath], calendar: .current) },
            set: { quietHours[keyPath: keyPath] = QuietHours.minuteOfDay($0, calendar: .current) }
        )
    }
}

private struct SessionAgeRow: View {
    let row: SessionsCard.Row
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: Spacing.item) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(row.name)
                .font(AppFont.bodyEmphasised)
                .frame(minWidth: 52, alignment: .leading)
            Text(row.detail)
                .font(AppFont.caption.monospacedDigit())
                // Tinted text in light mode is darkened to stay readable.
                .foregroundStyle(row.tone == .aging || row.tone == .dropped ? color.legibleText(in: colorScheme) : AppColor.textSecondary)
                // A drop says when, how long it lasted and what happens
                // next ("waiting for you: 3 Duo pushes went unanswered").
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .help(row.help)
        .accessibilityElement(children: .combine)
    }

    private var color: Color {
        switch row.tone {
        case .live: return .green
        case .aging: return .orange
        case .dropped: return .red
        case .idle: return .gray
        }
    }
}
