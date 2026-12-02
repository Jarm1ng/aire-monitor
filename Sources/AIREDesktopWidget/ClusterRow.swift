import HPCCore
import HPCDesign
import SwiftUI

/// One cluster as the overview's block shows it (HPCDesign's
/// `ClusterBlockView`): its state, my jobs, idle GPUs per model with the
/// meter, and the fullest space, in the app's tokens, colour roles and
/// words. Figures that are not live are dimmed and the state says how old
/// they are; what counts as live is the feed's own rule.
struct ClusterRow: View {
    @ObservedObject var feed: ClusterFeed

    var body: some View {
        // Re-rendered every 30 s, so a cached block's age keeps counting.
        TimelineView(.periodic(from: .now, by: WidgetLayout.ageRefreshInterval)) { context in
            ClusterBlockView(model: feed.blockModel(now: context.date), accent: feed.identity.accentColor)
        }
        .widgetSurface()
        .help(feed.statusHelp)
    }
}

extension ClusterFeed {
    /// The block's model, from the feed's snapshot and status.
    func blockModel(now: Date) -> ClusterBlockModel {
        ClusterBlockModel.make(
            name: displayName,
            monogram: identity.monogram,
            stateText: stateText(now: now),
            stateTone: status.tone,
            isStale: snapshot != nil && status != .live,
            snapshot: snapshot
        )
    }

    /// "Live", "Cached · 12 min ago", "Paused in the app".
    func stateText(now: Date) -> String {
        switch status {
        case .live:
            return "Live"
        case .cached:
            return snapshotDate.map { "Cached · \(SlurmTimestamp.ageText(from: $0, now: now))" } ?? "Cached"
        case .connecting:
            return "Connecting"
        case .offline:
            return "Offline"
        case .paused:
            return "Paused in the app"
        case .off:
            return "Off in the app"
        }
    }

    /// Errors and notices first, with when the widget retries; otherwise
    /// the collector's warnings (an enrichment step such as storage or job
    /// details that failed while the core data is fine). Tooltip only.
    var statusHelp: String {
        if let message = errorMessage ?? notice {
            var lines = [message]
            if status.isUserChoice {
                lines.append("The widget never collects a cluster the app has paused or switched off.")
            }
            if let next = nextAutomaticAttempt {
                lines.append("Next attempt at \(next.formatted(date: .omitted, time: .standard)).")
            }
            return lines.joined(separator: "\n")
        }
        let base = remoteName ?? "login node"
        let warnings = snapshot?.warnings ?? []
        guard !warnings.isEmpty else {
            return base
        }
        let shown = warnings.prefix(3).joined(separator: "\n")
        let more = warnings.count > 3 ? "\n(+\(warnings.count - 3) more)" : ""
        return "\(base)\n\(shown)\(more)"
    }
}

extension WidgetDataStatus {
    /// The app's status tone for the block's state dot.
    var tone: StatusTone {
        switch self {
        case .live: return .normal
        case .cached: return .warning
        case .offline: return .critical
        case .connecting, .paused, .off: return .unavailable
        }
    }
}

/// Shown until the app has written at least one cluster directory.
struct EmptyClustersCard: View {
    let onOpenApp: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "server.rack")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("No clusters yet")
                    .font(.callout.weight(.semibold))
                Text("Open Leeds HPC Monitor and connect; each cluster appears here after its first snapshot.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button("Open Monitor", action: onOpenApp)
                .controlSize(.small)
                .help("Open Leeds HPC Monitor")
                .accessibilityLabel("Open Leeds HPC Monitor")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .widgetSurface()
    }
}

/// Shown instead of any cluster row when the widget cannot find the
/// checkout it reads `.runtime/` from (a bundle copied out of the project,
/// or launched with no usable working directory). Nothing else would work,
/// and "connect in the app" would send the user the wrong way.
struct MissingProjectCard: View {
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "folder.badge.questionmark")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(WidgetPalette.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Cannot find the Leeds HPC checkout")
                    .font(.callout.weight(.semibold))
                Text("Launch the widget from Leeds HPC Monitor, or set HPC_PROJECT_ROOT to the project folder.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .widgetSurface()
        .accessibilityElement(children: .combine)
    }
}
