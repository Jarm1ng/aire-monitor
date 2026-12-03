import HPCCore
import SwiftUI

/// The sidebar: navigation only — Overview, then one row per cluster — with
/// the session bar pinned at the bottom. Signing in lives in the session
/// bar and the sign-in sheet; the account and how sessions are kept and
/// shared, in the Settings window.
struct AppSidebar: View {
    @ObservedObject var model: AppModel

    @Environment(\.drawsSidebarSelection) private var drawsSelection

    var body: some View {
        let _ = RenderCounter.tick("AppSidebar")
        List(selection: drawsSelection ? .constant(nil) : selection) {
            Label("Overview", systemImage: "square.grid.2x2")
                .font(AppFont.bodyEmphasised)
                .tag(SidebarSelection.overview)
                .help("Overview (⌘0)")
                .sidebarSelectionStandIn(drawsSelection, isSelected: model.selection == .overview)

            Section("Clusters") {
                ForEach(Array(model.sessions.enumerated()), id: \.element.id) { index, session in
                    ClusterSidebarRow(
                        model: model,
                        session: session,
                        hasDrop: model.lastDrops[session.id] != nil,
                        shortcutHint: index < 9 ? "⌘\(index + 1)" : nil
                    )
                    .tag(SidebarSelection.cluster(session.id))
                    .sidebarSelectionStandIn(drawsSelection, isSelected: model.selection == .cluster(session.id))
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            SessionBar(model: model)
        }
    }

    /// The list never clears the selection: a click on empty space keeps
    /// the page.
    private var selection: Binding<SidebarSelection?> {
        Binding(
            get: { model.selection },
            set: { newValue in
                if let newValue {
                    model.selection = newValue
                }
            }
        )
    }
}

// MARK: - Cluster row

/// One cluster: its avatar, name, state (a dot while live, a word
/// otherwise) and one summary line. Its context menu holds the cluster's
/// session actions.
private struct ClusterSidebarRow: View {
    let model: AppModel
    @ObservedObject var session: ClusterSession
    let hasDrop: Bool
    let shortcutHint: String?

    @Environment(\.backgroundProminence) private var prominence
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let _ = RenderCounter.tick("ClusterSidebarRow")
        let presentation = session.presentation
        let mark = ClusterSidebarMark.make(phase: presentation.phase, hasDrop: hasDrop, isDegraded: session.schedulerIssue != nil)
        let summary = summary(presentation)

        HStack(spacing: Spacing.item) {
            ClusterBadge(profile: session.profile, size: 24)
            VStack(alignment: .leading, spacing: Spacing.hairline) {
                HStack(spacing: Spacing.iconToLabel) {
                    Text(session.displayName)
                        .font(AppFont.bodyEmphasised)
                        .lineLimit(1)
                    Spacer(minLength: Spacing.tight)
                    markView(mark)
                }
                SidebarSummaryLine(parts: summary.parts)
                    .font(AppFont.caption)
                    .foregroundStyle(secondaryText)
            }
        }
        .padding(.vertical, Spacing.hairline)
        .help(rowHelp(summary: summary.text))
        .contextMenu {
            ClusterSessionActions(model: model, session: session, includesPrimary: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(session.displayName), \(mark.spoken), \(summary.spoken)")
    }

    @ViewBuilder
    private func markView(_ mark: ClusterSidebarMark) -> some View {
        switch mark {
        case .dot(let tone):
            Circle()
                .fill(tone.color)
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
        case .word(let word, let tone):
            Text(word)
                .font(AppFont.caption)
                .foregroundStyle(wordStyle(tone))
                .lineLimit(1)
                .fixedSize()
        }
    }

    /// On the selected row of the focused list the system draws white text
    /// on the accent colour; the hierarchical styles follow it there. The
    /// one place the system's secondary style stays: AppColor.textSecondary
    /// is grey and would not.
    private var secondaryText: AnyShapeStyle {
        prominence == .increased ? AnyShapeStyle(.secondary) : AnyShapeStyle(AppColor.textSecondary)
    }

    private func wordStyle(_ tone: StatusTone?) -> AnyShapeStyle {
        guard prominence != .increased, let tone else {
            return secondaryText
        }
        return AnyShapeStyle(tone.color.legibleText(in: colorScheme))
    }

    /// The queue while there is data ("7 running · 6 pending"); otherwise
    /// what the state needs, never zeros.
    private func summary(_ presentation: ClusterPresentation) -> ClusterSidebarSummary {
        switch presentation.phase {
        case .signingIn:
            return ClusterSidebarSummary(text: presentation.detail)
        case .queued:
            return ClusterSidebarSummary(text: "Signs in next")
        case .loadingFirstSnapshot:
            return ClusterSidebarSummary(text: "Collecting the first snapshot…")
        default:
            break
        }
        guard session.isEnabled, let snapshot = session.snapshot else {
            return ClusterSidebarSummary(text: session.settings.hostname)
        }
        return ClusterSidebarSummary(jobs: snapshot.jobs, fleet: session.gpuFleet)
    }

    private func rowHelp(summary: String) -> String {
        var lines = [shortcutHint.map { "\(session.displayName) (\($0))" } ?? session.displayName]
        if session.isEnabled, let snapshot = session.snapshot {
            lines.append(JobQueueCounts(jobs: snapshot.jobs).summary)
            lines.append(contentsOf: session.gpuFleet.pools.map(\.idleFigureSummary))
        } else {
            lines.append(summary)
        }
        return lines.joined(separator: "\n")
    }
}

/// A cluster row's state: a dot while live (orange while Slurm itself
/// fails over a healthy connection), a word otherwise — "Signing in…",
/// "Dropped", "Paused", "Off", "Not connected". Only a drop is coloured.
enum ClusterSidebarMark: Equatable {
    case dot(StatusTone)
    /// The word, and its colour (nil: secondary text).
    case word(String, StatusTone?)

    static func make(phase: ClusterPresentation.Phase, hasDrop: Bool, isDegraded: Bool) -> ClusterSidebarMark {
        switch phase {
        case .live, .loadingFirstSnapshot:
            return .dot(isDegraded ? .warning : .normal)
        case .signingIn, .queued:
            return .word("Signing in…", nil)
        case .paused:
            return .word("Paused", nil)
        case .off:
            return .word("Off", nil)
        case .checking:
            return .word("Checking…", nil)
        case .notConnected, .stale:
            return hasDrop ? .word("Dropped", .critical) : .word("Not connected", nil)
        }
    }

    /// For VoiceOver: the dot has no word of its own.
    var spoken: String {
        switch self {
        case .dot(let tone):
            return tone == .normal ? "live" : "live, Slurm not answering"
        case .word(let word, _):
            return word.replacingOccurrences(of: "…", with: "")
        }
    }
}

/// What a cluster's sidebar row says under its name: the queue on one
/// line — "9 running · 1 pending · 11 held", the overview's
/// `JobQueueCounts` wording, so a held job is never counted as pending.
/// VoiceOver also hears the idle GPUs, which the row leaves to the
/// toolbar and the overview.
struct ClusterSidebarSummary: Equatable {
    let text: String
    /// The line's parts in order: where the row is too narrow for all of
    /// them, the last ones are dropped whole (`SidebarSummaryLine`).
    let parts: [String]
    /// The same for VoiceOver: no "?" or "+" to read out.
    let spoken: String

    /// A state with no figures (the host, "Collecting the first snapshot…").
    init(text: String) {
        self.text = text
        parts = [text]
        spoken = text
    }

    init(jobs: [Job], fleet: GPUFleet) {
        parts = JobQueueCounts(jobs: jobs).summaryParts()
        text = parts.joined(separator: " · ")
        var spoken = [parts.joined(separator: ", ")]
        if let gpus = fleet.primaryIdleSpokenText {
            spoken.append(gpus)
        }
        self.spoken = spoken.joined(separator: "; ")
    }
}

/// A cluster row's summary line. Where the row is too narrow for every
/// part, the last ones are dropped whole ("5 running · 17 pending", the
/// held count left to the row's tooltip, which names the whole queue),
/// never cut inside a figure. A single part (a host, a state) truncates
/// at its end.
private struct SidebarSummaryLine: View {
    let parts: [String]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            ForEach(Array(stride(from: parts.count, through: 1, by: -1)), id: \.self) { count in
                Text(parts.prefix(count).joined(separator: " · "))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }
}

// MARK: - Offscreen renders

private struct DrawsSidebarSelectionKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Offscreen renders only (the README's window shots). The list draws
    /// its selection with a material that a layer render paints solid
    /// black, so with this set the list selects nothing and the selected
    /// row draws the selection fill itself: the look of the sidebar while
    /// the page has the focus.
    var drawsSidebarSelection: Bool {
        get { self[DrawsSidebarSelectionKey.self] }
        set { self[DrawsSidebarSelectionKey.self] = newValue }
    }
}

private extension View {
    @ViewBuilder
    func sidebarSelectionStandIn(_ isOn: Bool, isSelected: Bool) -> some View {
        if isOn {
            listRowBackground(
                RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                    .fill(isSelected ? AppColor.selectionFill : SurfaceFill.clear)
                    .padding(.horizontal, Spacing.group)
            )
        } else {
            self
        }
    }
}
