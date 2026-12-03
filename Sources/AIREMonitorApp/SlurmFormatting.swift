import HPCCore
import Foundation
import SwiftUI

// MARK: - Slurm state (presentation)

/// Colour and label layer for Slurm states. Parsing lives in HPCCore
/// (`JobState`, `NodeStateInfo`), which keeps the job and node vocabularies
/// apart; this enum only maps them onto the dashboard palette. Counting and
/// availability decisions never go through this type — they use
/// `JobState` / `NodeStateInfo.isAvailable` directly.
enum SlurmState: Equatable {
    /// A node that accepts no work: out of the pool, grey.
    case unavailable
    /// A job that ended badly (FAILED, TIMEOUT, CANCELLED, OUT_OF_MEMORY…):
    /// a fault, red. Kept apart from `unavailable` so no surface has to
    /// remember to repaint it.
    case failed
    case mixed
    case allocated
    case completing
    case running
    /// Queued in the ordinary way: waiting is normal, so no warning tone.
    case pending
    /// Pending and held by the user or an administrator: it starts only
    /// once released.
    case held
    /// Pending and can never start as it stands (`SlurmPendingReason.neverStarts`).
    case neverStarts
    case suspended
    case idle
    case finished
    /// A job that left the queue (sacct's record, "Finished · last 24 h"),
    /// in the warning tone: timed out, node failure, preempted, deadline.
    case endedWarning
    /// A job that left the queue, neutral: completed, cancelled, the rest.
    case ended
    case unknown

    init(node raw: String) {
        self.init(node: NodeStateInfo(raw))
    }

    init(node info: NodeStateInfo) {
        guard info.isAvailable else {
            self = info.base == .unknown && !info.notResponding ? .unknown : .unavailable
            return
        }
        switch info.base {
        case .mixed: self = .mixed
        case .allocated: self = .allocated
        case .completing: self = .completing
        case .idle, .planned: self = .idle
        default: self = .unknown
        }
    }

    init(job raw: String) {
        self.init(job: JobState(raw))
    }

    /// A job's state with its reason: the one decision every surface that
    /// draws a job's dot or word reads (the Jobs list, the inspectors, the
    /// overview's My jobs). A held job and one that can never start read
    /// apart from an ordinary queued one.
    init(job: Job) {
        let state = job.jobState
        if state.isPending, let reason = job.pendingReason {
            if reason.isHeld {
                self = .held
                return
            }
            if reason.neverStarts {
                self = .neverStarts
                return
            }
        }
        self.init(job: state)
    }

    init(job state: JobState) {
        switch state {
        case .running, .configuring: self = .running
        case .pending, .requeued: self = .pending
        case .suspended: self = .suspended
        case .completing: self = .completing
        case .finished(let raw): self = raw == "COMPLETED" || raw == "CD" ? .finished : .failed
        case .other: self = .unknown
        }
    }

    /// For views that receive a bare state string: job states are matched
    /// exactly first (they are long upper-case words), anything else is read
    /// as a node state. Only for colouring a pill; dashboards that know
    /// whether a string is a job or a node state use the specific init.
    init(parsing raw: String) {
        if case .other = JobState(raw) {
            self.init(node: raw)
        } else {
            self.init(job: raw)
        }
    }

    /// Node occupancy is capacity, not health, in the capacity colours of
    /// every meter: idle green, allocated the in-use colour, mixed (partly
    /// allocated) a paler in-use — the same "paler means partly used" ramp
    /// as the node map's cells. No occupancy state takes a status
    /// tone, so orange keeps meaning a warning (a degraded partition, a full
    /// GPU pool, a held job or one that will never start) instead of
    /// matching half of a healthy fleet. An ordinary queued job is not a
    /// warning: it takes the secondary colour and a hollow ring.
    var color: Color {
        switch self {
        case .unavailable:
            // Grey, like every "accepts no work" figure (GPU meters, the
            // Capacity's unavailable count, `AppColor.unavailable`): a drained or down
            // node is out of the pool, not an alarm.
            return AppColor.unavailable
        case .failed:
            return StatusTone.critical.color
        case .mixed:
            return AppColor.partlyInUse
        case .pending:
            // The secondary text colour with a hollow ring: queued is the
            // ordinary case, neither a warning nor the grey of a node
            // that accepts no work.
            return AppColor.textSecondary
        case .held, .neverStarts:
            return StatusTone.warning.color
        case .suspended:
            return .yellow
        case .allocated:
            return AppColor.inUse
        case .completing, .running, .idle, .finished:
            return .green
        case .endedWarning:
            return StatusTone.warning.color
        case .ended:
            return AppColor.textSecondary
        case .unknown:
            return .secondary
        }
    }

    /// A ring instead of a dot: ordinary waiting.
    var isHollow: Bool {
        self == .pending
    }

    var label: String {
        switch self {
        case .unavailable:
            return "Unavailable"
        case .failed:
            return "Failed"
        case .mixed:
            return "Mixed"
        case .allocated:
            return "Allocated"
        case .completing:
            return "Completing"
        case .running:
            return "Running"
        case .pending:
            return "Pending"
        case .held:
            return "Held"
        case .neverStarts:
            return "Won't start"
        case .suspended:
            return "Suspended"
        case .idle:
            return "Idle"
        case .finished:
            return "Finished"
        case .endedWarning, .ended:
            return "Ended"
        case .unknown:
            return "Unknown"
        }
    }
}

// MARK: - Node state wording

extension NodeStateInfo {
    /// Order of node states in legends and state bars: busy, then idle, then
    /// the unavailable flavours — so a red "down" segment never lands
    /// between the allocated and mixed ones the way an alphabetical sort
    /// put it.
    var displayRank: Int {
        if isAvailable {
            switch base {
            case .allocated: return 0
            case .mixed: return 1
            case .completing: return 2
            case .planned: return 3
            case .idle: return 4
            default: return 5
            }
        }
        // Unavailable: still-busy draining nodes first, then out-of-service
        // flavours roughly by how long they tend to last.
        switch base {
        case .draining: return 10
        case .mixed, .allocated, .completing: return 11
        case .idle, .planned: return 12
        case .drained: return 13
        case .reserved, .maintenance: return 14
        case .booting, .rebooting, .poweredDown: return 15
        case .down, .failing, .failed: return 16
        default: return 17
        }
    }

    /// Short words for the trailing flags, for legends: "not responding",
    /// "maintenance", "planned".
    var shortFlagWords: [String] {
        var words: [String] = []
        if notResponding { words.append("not responding") }
        if maintenanceReservation { words.append("maintenance") }
        if plannedByBackfill && base != .planned { words.append("planned") }
        if powerSaving { words.append("powered down") }
        if poweringDown { words.append("powering down") }
        if rebootPending { words.append("reboot pending") }
        return words
    }

    /// Legend text: "Mixed · planned", "Drained · not responding", "Down ·
    /// maintenance". The raw code belongs in the tooltip (`helpText`).
    var legendText: String {
        ([displayLabel] + shortFlagWords).joined(separator: " · ")
    }

    /// "drain* — Drained: not responding" for tooltips, keeping the raw
    /// Slurm code visible for people who know it.
    var helpText: String {
        let flags = flagDescriptions
        let meaning = flags.isEmpty ? displayLabel : "\(displayLabel): \(flags.joined(separator: ", "))"
        let raw = self.raw.trimmingCharacters(in: .whitespaces)
        return raw.isEmpty ? meaning : "\(raw) — \(meaning)"
    }
}

/// squeue's elapsed column as text: "1:11:17" -> "1 h 11 min". Unparsable
/// values are returned unchanged.
func elapsedText(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
        return missingValuePlaceholder
    }
    guard let seconds = slurmElapsedSeconds(trimmed) else {
        return trimmed
    }
    return slurmDurationText(seconds: seconds)
}

func cpuText(_ node: NodeSummary) -> String {
    guard let allocated = node.cpuAllocated, let total = node.cpuTotal else {
        return missingValuePlaceholder
    }
    return "\(allocated)/\(total)"
}

/// "2/3" allocated of configured GPUs; "?/3" when the snapshot carries no
/// allocation for the node (unknown is never shown as zero).
func gpuText(_ node: NodeSummary) -> String {
    let total = node.gpuCount
    guard total > 0 else {
        return missingValuePlaceholder
    }
    guard let allocated = node.knownGPUAllocated else {
        return "?/\(total)"
    }
    return "\(min(allocated, total))/\(total)"
}

// MARK: - Status capsule

/// A state the dashboards derive themselves (a partition's Default mark):
/// the dot and status-coloured word of `StatusDotLabel`, with its help as
/// the spoken value.
struct StatusCapsule: View {
    let text: String
    let color: Color
    var help: String?

    var body: some View {
        StatusDotLabel(text: text, color: color)
            .help(help ?? "")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("State")
            .accessibilityValue(help.map { "\(text), \($0)" } ?? text)
    }
}
