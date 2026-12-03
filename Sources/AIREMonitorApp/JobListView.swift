import AppKit
import HPCCore
import SwiftUI

// The one job row and its column header, shared by a cluster's Jobs page
// and the overview's "My jobs". The rules (columns, order, wording) live in
// JobList.swift; these views only lay them out.

// MARK: - Column header

/// The header row: each column title sorts by its column; the sorted one
/// carries its direction. Laid out on the same widths as the rows.
struct JobListHeaderRow: View {
    let layout: JobListLayout
    /// nil when the list is not sortable (the overview's short list).
    var sort: Binding<JobListSort>?

    var body: some View {
        HStack(spacing: JobListColumn.spacing) {
            ForEach(layout.columns) { column in
                cell(column)
                    .jobListColumn(column, in: layout)
            }
        }
        .jobListRowWidth()
        .padding(.horizontal, JobListColumn.rowInset)
        .padding(.vertical, Spacing.iconToLabel)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(AppColor.hairline)
                .frame(height: 1)
        }
    }

    @ViewBuilder
    private func cell(_ column: JobListColumn) -> some View {
        if let sort {
            Button {
                withAnimation(AppMotion.selection) {
                    sort.wrappedValue = sort.wrappedValue.toggled(column)
                }
            } label: {
                title(column, sorted: sort.wrappedValue)
            }
            .buttonStyle(.plain)
            .help(Self.help(for: column, sort: sort.wrappedValue))
            .accessibilityLabel("Sort by \(column.spokenTitle)")
            .accessibilityAddTraits(sort.wrappedValue.column == column ? .isSelected : [])
        } else {
            title(column, sorted: nil)
        }
    }

    private func title(_ column: JobListColumn, sorted: JobListSort?) -> some View {
        let isSorted = sorted?.column == column
        return HStack(spacing: Spacing.tight) {
            if column == .usage {
                JobUsageFiguresLayout(gpu: Text("GPU"), cpu: Text("CPU"), memory: Text("Mem"))
            } else {
                Text(column.title)
            }
            if isSorted, let sorted {
                Image(systemName: sorted.ascending ? "chevron.up" : "chevron.down")
                    .font(AppSymbol.control)
                    .accessibilityHidden(true)
            }
        }
        .font(AppFont.caption.weight(isSorted ? .semibold : .regular))
        .foregroundStyle(isSorted ? AppColor.textPrimary : AppColor.textSecondary)
        .lineLimit(1)
        .contentShape(Rectangle())
    }

    /// What the next click does.
    static func help(for column: JobListColumn, sort: JobListSort) -> String {
        let next = sort.toggled(column)
        switch column {
        case .time:
            return next.ascending
                ? "Sort by time: running jobs that end soonest first, then pending jobs that have waited longest"
                : "Sort by time, reversed: running jobs that end last first, then pending jobs submitted most recently"
        case .usage:
            return next.ascending ? "Sort by GPU use (CPU for CPU jobs), lowest first" : "Sort by GPU use (CPU for CPU jobs), highest first"
        default:
            return "Sort by \(column.spokenTitle)" + (next.ascending ? "" : ", reversed")
        }
    }
}

extension JobListColumn {
    /// The title as VoiceOver and tooltips say it.
    var spokenTitle: String {
        switch self {
        case .usage: return "usage"
        case .place: return "where it runs"
        default: return title.lowercased()
        }
    }
}

extension View {
    /// The column's width in `layout`; usage figures sit at its trailing
    /// edge.
    fileprivate func jobListColumn(_ column: JobListColumn, in layout: JobListLayout) -> some View {
        frame(width: layout.width(of: column), alignment: column == .usage ? .trailing : .leading)
    }

    /// A row laid out at explicit column widths takes the width it is
    /// given and asks for no minimum of its own. Otherwise the widths of
    /// the last layout become the page's minimum, and a page that must
    /// narrow (the inspector opening beside it) keeps its old width and
    /// pushes the inspector out of the window; the next layout measures
    /// the new width and fits the columns to it.
    func jobListRowWidth() -> some View {
        frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }
}

/// GPU, CPU and memory side by side on fixed widths, so the figures of
/// every row line up under the header's titles.
struct JobUsageFiguresLayout<Figure: View>: View {
    let gpu: Figure
    let cpu: Figure
    let memory: Figure

    static var figureWidth: CGFloat { 40 }

    var body: some View {
        HStack(spacing: Spacing.iconToLabel) {
            gpu.frame(width: Self.figureWidth, alignment: .trailing)
            cpu.frame(width: Self.figureWidth, alignment: .trailing)
            memory.frame(width: Self.figureWidth, alignment: .trailing)
        }
    }
}

// MARK: - Row

/// One job: state, (cluster,) name and id, where it runs or why it waits,
/// its walltime, and the last usage sample. Plain data, so SwiftUI skips
/// rows that did not change.
struct JobListRowView: View, Equatable {
    let item: JobListItem
    let layout: JobListLayout
    let isSelected: Bool
    /// The list has keyboard focus: the selection takes the accent.
    let isFocused: Bool
    let cancelStatus: JobCancelStatus?
    /// The section the row is listed under, nil on a list without headers:
    /// a state word that only repeats the header is not toned.
    let section: JobListSection.Kind?

    @Environment(\.colorScheme) private var colorScheme

    /// What the row draws (`JobListItem.Shown`), not the whole job: a
    /// refresh moves every running job's elapsed time, while its row
    /// changes only each minute.
    nonisolated static func == (lhs: JobListRowView, rhs: JobListRowView) -> Bool {
        lhs.item.shown == rhs.item.shown && lhs.layout == rhs.layout && lhs.isSelected == rhs.isSelected
            && lhs.isFocused == rhs.isFocused && lhs.cancelStatus == rhs.cancelStatus
            && lhs.section == rhs.section
    }

    var body: some View {
        let _ = RenderCounter.tick("JobListRowView")
        // A queued row says how long its job has waited, in its time
        // column, its tooltip and its spoken sentence: such a row follows
        // the minute on its own clock. Every other row draws only its job's
        // figures, so it re-renders when they change.
        if item.showsWait {
            TimelineView(.everyMinute) { context in
                content(now: context.date)
            }
        } else {
            content(now: Date())
        }
    }

    /// The row as of `now`: the waited text, the tooltips' "in 2 h" and the
    /// spoken sentence read it.
    private func content(now: Date) -> some View {
        HStack(spacing: JobListColumn.spacing) {
            ForEach(layout.columns) { column in
                cell(column, now: now)
                    .jobListColumn(column, in: layout)
            }
        }
        .jobListRowWidth()
        .padding(.horizontal, JobListColumn.rowInset)
        .padding(.vertical, Spacing.iconToLabel)
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                    .fill(isFocused ? AnyShapeStyle(Color.accentColor.opacity(Opacity.selectionStrong)) : AnyShapeStyle(AppColor.selectionFill))
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(item.job.name), job \(item.job.displayJobID)")
        .accessibilityValue(accessibilityValue(now: now))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    @ViewBuilder
    private func cell(_ column: JobListColumn, now: Date) -> some View {
        switch column {
        case .state:
            stateCell
        case .cluster:
            HStack(spacing: Spacing.iconToLabel) {
                ClusterBadge(profile: item.profile, size: 16)
                Text(item.profile.displayName)
                    .font(AppFont.supporting)
                    .lineLimit(1)
            }
        case .job:
            HStack(spacing: Spacing.iconToLabel) {
                // Middle truncation keeps the end of the name, which tells
                // pipeline stages apart ("sweep-baseli…-score").
                Text(item.job.name.isEmpty ? missingValuePlaceholder : item.job.name)
                    .font(AppFont.body)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item.job.name)
                // The id never truncates: the name gives way first.
                Text(item.job.displayJobID)
                    .font(AppFont.identifier)
                    .foregroundStyle(AppColor.textSecondary)
                    .lineLimit(1)
                    .fixedSize()
                    .help(idHelp)
            }
        case .place:
            // A node list keeps both ends ("gpu0…12"); a reason reads from
            // its start.
            Text(item.placeText)
                .font(AppFont.supporting)
                .foregroundStyle(item.row.isHeld ? AppColor.textPrimary : AppColor.textSecondary)
                .lineLimit(1)
                .truncationMode(item.row.state.occupiesNodes ? .middle : .tail)
                .help(placeHelp)
        case .time:
            timeCell(now: now)
        case .usage:
            usageCell
        }
    }

    // MARK: Cells

    @ViewBuilder
    private var stateCell: some View {
        switch cancelStatus {
        case .cancelling:
            StatusDotLabel(text: "Cancelling", color: AppColor.unavailable, showsProgress: true)
                .help("scancel is on its way to \(item.profile.displayName)")
        case .sent:
            StatusDotLabel(text: "Cancel sent", color: AppColor.unavailable)
                .help(JobCancelWording.statusText(.sent, clusterName: item.profile.displayName))
        case .failed(let message):
            StatusDotLabel(text: "Cancel failed", color: StatusTone.critical.color)
                .help(message)
        case nil:
            StatusDotLabel(
                text: item.stateWord,
                color: item.stateTone.color,
                isHollow: item.stateTone.isHollow,
                textColor: item.stateWordRepeatsHeader(in: section) ? AppColor.textSecondary : nil
            )
            .help(item.stateHelp)
        }
    }

    @ViewBuilder
    private func timeCell(now: Date) -> some View {
        if let finished = item.finished {
            // When it ended: a time that does not move with the clock.
            Text(finished.endDate.map { "ended " + SchedulingText.moment($0, sameDayAs: now) } ?? missingValuePlaceholder)
                .font(AppFont.caption.monospacedDigit())
                .foregroundStyle(AppColor.textSecondary)
                .lineLimit(1)
                .help(finishedTimeHelp(finished))
        } else if let walltime = item.walltime {
            HStack(spacing: Spacing.iconToLabel) {
                CapsuleMeter(
                    fraction: walltime.fraction,
                    color: walltime.isNearLimit ? AppColor.warningFill : AppColor.inUse,
                    height: MeterSize.row
                )
                .frame(width: Self.meterWidth)
                Text(walltime.text)
                    .font(AppFont.caption.monospacedDigit())
                    .foregroundStyle(walltime.isNearLimit ? StatusTone.warning.color.legibleText(in: colorScheme) : AppColor.textSecondary)
                    .lineLimit(1)
            }
            .help(timeHelp(walltime, now: now))
        } else if let waited = item.waitedText(now: now) {
            Text(waited)
                .font(AppFont.caption.monospacedDigit())
                .foregroundStyle(AppColor.textSecondary)
                .lineLimit(1)
                .help(pendingTimeHelp(now: now))
        } else {
            Text(item.row.state.isPending ? missingValuePlaceholder : elapsedText(item.job.elapsed))
                .font(AppFont.caption.monospacedDigit())
                .foregroundStyle(AppColor.textSecondary)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private var usageCell: some View {
        if item.row.state.occupiesNodes {
            let usage = item.usage
            JobUsageFiguresLayout(
                gpu: figure(usage?.gpuPercent),
                cpu: figure(usage?.cpuPercent),
                memory: figure(usage?.memoryPercent)
            )
            .help(usage == nil ? "Not sampled yet: the first sample arrives within about a minute" : "Last sample: GPU utilisation, CPUs busy of those allocated, memory of the job's limit")
        } else {
            Color.clear.frame(height: 1)
        }
    }

    private func figure(_ percent: Double?) -> some View {
        Text(JobUsageFigures.text(percent))
            .font(AppFont.caption.monospacedDigit())
            .foregroundStyle(percent == nil ? AppColor.textSecondary : AppColor.textPrimary)
            .lineLimit(1)
    }

    static let meterWidth: CGFloat = 36

    // MARK: Help and accessibility

    private var idHelp: String {
        if item.job.isArrayRemainder {
            return "\(pluralized(item.row.multiplicity, "queued task")) of array \(item.job.jobId)"
        }
        return "Job \(item.job.jobId) on \(item.profile.displayName)"
    }

    private var placeHelp: String {
        if let maintenance = item.maintenance {
            return maintenance.sentence(limit: item.job.timeLimit) + " · partition \(item.job.partition)"
        }
        if item.finished != nil {
            return item.row.nodeListText.map { "Partition \(item.job.partition), ran on \($0)" } ?? "Partition \(item.job.partition); it never started"
        }
        if let reason = item.row.reason, !item.row.state.occupiesNodes {
            return "\(reason.explanation) (Slurm reason: \(reason.raw)) · partition \(item.job.partition)"
        }
        if let nodes = item.row.nodeListText {
            return "Partition \(item.job.partition), running on \(nodes)"
        }
        return "Partition \(item.job.partition)"
    }

    private func timeHelp(_ walltime: JobWalltime, now: Date) -> String {
        var text = "Elapsed \(elapsedText(item.job.elapsed)) of its limit \(walltime.limitText)"
        if let end = item.endDate {
            text += "; reaches the limit \(SlurmTimestamp.distanceText(to: end, now: now)) (\(end.formatted(date: .abbreviated, time: .shortened)))"
        }
        if walltime.isNearLimit {
            text += ". Slurm stops the job at its limit."
        }
        return text
    }

    private func finishedTimeHelp(_ finished: FinishedJob) -> String {
        var parts: [String] = []
        if let end = finished.endDate {
            parts.append("Ended \(end.formatted(date: .abbreviated, time: .shortened))")
        }
        let walltime = JobWalltime(elapsed: finished.elapsed ?? "", limit: finished.timeLimit ?? "")
        parts.append("ran \(walltime.text)")
        if let exit = finished.exitText {
            parts.append(exit)
        }
        return parts.joined(separator: " · ")
    }

    private func pendingTimeHelp(now: Date) -> String {
        var parts: [String] = []
        if let submitted = item.submitDate {
            parts.append("Submitted \(submitted.formatted(date: .abbreviated, time: .shortened))")
        }
        if let expected = item.job.startTime.flatMap(SlurmTimestamp.parse), expected > now {
            parts.append("Slurm expects it to start \(SlurmTimestamp.distanceText(to: expected, now: now)) (an estimate)")
        }
        parts.append("limit \(formatSlurmTimeLimit(item.job.timeLimit))")
        return parts.joined(separator: " · ")
    }

    private func accessibilityValue(now: Date) -> String {
        var parts = [item.spokenSentence(clusterName: layout.columns.contains(.cluster) ? item.profile.displayName : nil, now: now)]
        if let usage = item.usage {
            parts.append("GPU \(JobUsageFigures.text(usage.gpuPercent)), CPU \(JobUsageFigures.text(usage.cpuPercent)), memory \(JobUsageFigures.text(usage.memoryPercent))")
        }
        if let cancelStatus {
            parts.append(JobCancelWording.statusText(cancelStatus, clusterName: item.profile.displayName))
        }
        return parts.joined(separator: ", ")
    }
}

/// "Running 3": a section's title and how many jobs it holds.
struct JobListSectionHeader: View {
    let section: JobListSection
    /// A section that opens and closes (Finished): its header is the
    /// disclosure button.
    var isExpanded: Binding<Bool>? = nil

    var body: some View {
        let _ = RenderCounter.tick("JobListSectionHeader")
        if let isExpanded {
            Button {
                withAnimation(AppMotion.disclosure) {
                    isExpanded.wrappedValue.toggle()
                }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.iconToLabel) {
                    Image(systemName: "chevron.right")
                        .font(AppFont.caption.weight(.semibold))
                        .foregroundStyle(AppColor.textSecondary)
                        .rotationEffect(.degrees(isExpanded.wrappedValue ? 90 : 0))
                    titleAndCount
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, JobListColumn.rowInset)
            .padding(.top, Spacing.group)
            .padding(.bottom, Spacing.tight)
            .accessibilityLabel(section.title)
            .accessibilityValue("\(section.countText), \(isExpanded.wrappedValue ? "shown" : "hidden")")
            .accessibilityAddTraits(.isHeader)
            .help(isExpanded.wrappedValue ? "Hide your jobs that ended in the last 24 hours" : "Show your jobs that ended in the last 24 hours, as Slurm's accounting recorded them")
        } else {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.iconToLabel) {
                titleAndCount
            }
            .padding(.horizontal, JobListColumn.rowInset)
            .padding(.top, Spacing.group)
            .padding(.bottom, Spacing.tight)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
        }
    }

    @ViewBuilder
    private var titleAndCount: some View {
        Text(section.title)
            .font(AppFont.bodyEmphasised)
        Text(section.countText)
            .font(AppFont.caption.monospacedDigit())
            .foregroundStyle(AppColor.textSecondary)
        Spacer(minLength: 0)
    }
}

// MARK: - Rows with selection and keys

/// The list's rows under their section headers, with the selection, the
/// keys (up and down move, Return opens the inspector) and each row's
/// context menu. Lives inside the page's scroll view.
struct JobListRows<Menu: View>: View {
    let sections: [JobListSection]
    let layout: JobListLayout
    @Binding var selection: JobReference?
    /// Draw a "Running 3" header above each section.
    var showsSectionHeaders = true
    /// The Finished section's rows are listed only while this is true;
    /// its header opens and closes it. nil: always listed.
    var finishedExpanded: Binding<Bool>? = nil
    var cancelStatus: (JobListItem) -> JobCancelStatus? = { _ in nil }
    /// A click on a row, or Return: show the job in the inspector.
    var onOpen: (JobListItem) -> Void
    /// After the selection moved by keyboard, so the page can scroll the
    /// row into view.
    var onKeyboardMove: (JobReference) -> Void = { _ in }
    @ViewBuilder var menu: (JobListItem) -> Menu

    @FocusState private var isFocused: Bool

    var body: some View {
        let _ = RenderCounter.tick("JobListRows")
        let order = JobListNavigation.order(of: listed)
        // No clock around the rows: a pending row's "waiting 2 h 05" ticks
        // on its own, so a minute passing re-renders that text, not the list.
        VStack(alignment: .leading, spacing: 0) {
            ForEach(sections) { section in
                if showsSectionHeaders {
                    if section.kind == .finished, let finishedExpanded {
                        JobListSectionHeader(section: section, isExpanded: finishedExpanded)
                    } else {
                        JobListSectionHeader(section: section)
                    }
                }
                if isListed(section) {
                    ForEach(section.items) { item in
                        row(item, section: showsSectionHeaders ? section.kind : nil)
                    }
                }
            }
        }
        .focusable()
        .focused($isFocused)
        .focusEffectDisabled()
        .onMoveCommand { direction in
            let step: Int
            switch direction {
            case .up: step = -1
            case .down: step = 1
            default: return
            }
            if let moved = JobListNavigation.moved(selection, by: step, in: order) {
                selection = moved
                onKeyboardMove(moved)
            }
        }
        .onKeyPress(.return) {
            guard let selection, let item = listed.lazy.flatMap(\.items).first(where: { $0.id == selection }) else {
                return .ignored
            }
            onOpen(item)
            return .handled
        }
    }

    private func isListed(_ section: JobListSection) -> Bool {
        section.kind != .finished || (finishedExpanded?.wrappedValue ?? true)
    }

    /// The sections whose rows are listed: the keys move through these.
    private var listed: [JobListSection] {
        sections.filter(isListed)
    }

    private func row(_ item: JobListItem, section: JobListSection.Kind?) -> some View {
        JobListRowView(
            item: item,
            layout: layout,
            isSelected: selection == item.id,
            isFocused: isFocused,
            cancelStatus: cancelStatus(item),
            section: section
        )
        .equatable()
        .id(item.id)
        .onTapGesture {
            selection = item.id
            isFocused = true
            onOpen(item)
        }
        .contextMenu {
            menu(item)
        }
        .accessibilityAction {
            selection = item.id
            onOpen(item)
        }
    }
}

// MARK: - Context menu

/// The row's menu: first the job it acts on ("name · id"), then copy the
/// id, tail the output, browse the working directory, cancel. Disabled the
/// way the inspector's buttons are.
struct JobRowMenu: View {
    let item: JobListItem
    let actions: JobActions

    var body: some View {
        let job = item.job
        // What the menu acts on: a menu's text line is shown, not chosen.
        Text(JobListFormat.menuTitle(for: job))
        Divider()
        Button("Copy Job ID") {
            JobActions.copy(job.jobId)
        }
        Divider()
        Button("Tail Output") {
            actions.tailOutput(job)
        }
        .disabled(!actions.canTail(job))
        Button("Browse Workdir") {
            actions.browseWorkDir(job)
        }
        .disabled(!actions.canBrowse(job))
        Divider()
        Button(JobCancelWording(job: job, clusterName: item.profile.displayName, runningSiblings: []).menuTitle, role: .destructive) {
            actions.cancel(job)
        }
        .disabled(!actions.canCancel(job))
    }
}

/// What can be done to a job of one cluster, wired by the page that shows
/// it. Remote work goes through the cluster's session.
struct JobActions {
    var tailOutput: (Job) -> Void
    var browseWorkDir: (Job) -> Void
    var cancel: (Job) -> Void
    /// The job is no longer in the queue: nothing remote can be done.
    var isGone: (Job) -> Bool = { _ in false }
    var cancelStatus: (Job) -> JobCancelStatus? = { _ in nil }

    /// A pending job has no output yet, and an array remainder never has
    /// one of its own (each task writes its own once it starts).
    func canTail(_ job: Job) -> Bool {
        !isGone(job) && !job.isArrayRemainder && !(job.stdoutPath ?? "").isEmpty && !job.jobState.isPending
    }

    func canBrowse(_ job: Job) -> Bool {
        !(job.workDir ?? "").isEmpty
    }

    func canCancel(_ job: Job) -> Bool {
        !isGone(job) && cancelStatus(job) != .cancelling
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Why Tail output is off, or what it does.
    func tailHelp(_ job: Job) -> String {
        if isGone(job) {
            return "This job is no longer in the queue"
        }
        if job.isArrayRemainder {
            return "Each task writes its own output once it starts"
        }
        if (job.stdoutPath ?? "").isEmpty {
            return "This job has no stdout path"
        }
        if job.jobState.isPending {
            return "Output file is created when the job starts"
        }
        return "Follow the job's stdout in the Terminal tab"
    }

    func browseHelp(_ job: Job) -> String {
        guard let workDir = job.workDir, !workDir.isEmpty else {
            return "This job has no working directory"
        }
        return "Open \(workDir) in the Files tab"
    }
}
