import HPCCore
import SwiftUI

// The scheduling details' own small views: a queued job's priority parts,
// the final record of a job that left the queue, the quiet line in the
// place of a query that does not answer, and the node map's mark for a
// node in a reservation. The rules are in SchedulingDetails.swift.

/// A queued job's priority as one thin stacked bar of its parts, their
/// figures, and one sentence (`PriorityBreakdown`).
struct PriorityBreakdownView: View {
    let breakdown: PriorityBreakdown
    /// When sprio answered.
    var answeredAt: Date?

    var body: some View {
        let sum = max(breakdown.parts.reduce(0) { $0 + $1.value }, 1)
        VStack(alignment: .leading, spacing: Spacing.iconToLabel) {
            Text(groupedNumber(Int(breakdown.total.rounded())))
                .font(AppFont.supporting.monospacedDigit())
            if !breakdown.parts.isEmpty {
                GeometryReader { proxy in
                    let gaps = CGFloat(max(breakdown.parts.count - 1, 0)) * Spacing.hairline
                    let width = max(proxy.size.width - gaps, 0)
                    HStack(spacing: Spacing.hairline) {
                        ForEach(Array(breakdown.parts.enumerated()), id: \.element.id) { index, part in
                            Rectangle()
                                .fill(RefreshTimingBar.shade(index))
                                .frame(width: max(width * part.value / sum, 1))
                                .help("\(part.label): \(groupedNumber(Int(part.value.rounded())))")
                        }
                    }
                }
                .frame(height: MeterSize.row)
                .clipShape(Capsule())
                // Each part stays on one line: the legend wraps between parts.
                Text(breakdown.parts
                    .map { "\($0.label) \(groupedNumber(Int($0.value.rounded())))".replacingOccurrences(of: " ", with: "\u{00A0}") }
                    .joined(separator: " · "))
                    .font(AppFont.caption.monospacedDigit())
                    .foregroundStyle(AppColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(breakdown.sentence)
                .font(AppFont.caption)
                .foregroundStyle(AppColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Priority")
        .accessibilityValue("\(groupedNumber(Int(breakdown.total.rounded()))). \(breakdown.sentence)")
        .help(PriorityBreakdown.help(answeredAt: answeredAt))
    }
}

/// A job that left the queue, as Slurm's accounting recorded it.
struct FinalRecordNote: View {
    let record: FinishedJob

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let outcome = record.outcome
        VStack(alignment: .leading, spacing: Spacing.hairline) {
            Label("Left the queue", systemImage: "tray")
                .font(AppFont.bodyEmphasised)
            Text(record.summary(now: Date()))
                .font(AppFont.caption)
                .foregroundStyle(outcome.tone == .ended ? AppColor.textSecondary : outcome.tone.color.legibleText(in: colorScheme))
                .fixedSize(horizontal: false, vertical: true)
            Text("From Slurm's accounting (sacct), asked every 5 minutes.")
                .font(AppFont.caption)
                .foregroundStyle(AppColor.textSecondary)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The quiet line in the place of a scheduling query that does not answer:
/// no banner, no attention row, no notification.
struct SchedulingUnavailableCaption: View {
    /// What would be here: "Reservations", "Finished · last 24 h".
    let what: String

    var body: some View {
        Text("\(what): \(SchedulingDetails.unavailableText)")
            .font(AppFont.caption)
            .foregroundStyle(AppColor.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .help("This cluster's Slurm did not answer this read-only query lately. The app asks again on its own, less often while it keeps failing; nothing else is affected.")
    }
}

/// A node held by a current or coming reservation: a small flag in the
/// cell's top right corner.
struct ReservationCornerMark: Shape {
    func path(in rect: CGRect) -> Path {
        let side = rect.width * 0.45
        var path = Path()
        path.move(to: CGPoint(x: rect.maxX - side, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + side))
        path.closeSubpath()
        return path
    }
}
