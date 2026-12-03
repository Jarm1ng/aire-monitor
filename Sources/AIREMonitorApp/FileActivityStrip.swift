import HPCCore
import AppKit
import SwiftUI

/// The right side of the Files page's bottom strip, in the session bar's
/// language: the latest error first; then transfers and background
/// operations as one line with the one action that fits ("Uploading 3
/// items · 42 %", Cancel), each item's own progress and buttons in the
/// popover; then the latest message. Observes `FileActivity` on its own so
/// progress ticks never re-render the listing.
struct FilesActivityStatus: View {
    @ObservedObject var activity: FileActivity
    let banner: FileBrowserModel.Banner?
    let onBannerAction: (FileBrowserModel.Banner.Action) -> Void
    let onDismissBanner: () -> Void

    @State private var showsDetail = false
    @State private var showsMessage = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let line = FileActivityLine.make(
            transfers: activity.transfers.map(Self.snapshot),
            operations: activity.operations.map { FileActivityLine.Operation(title: $0.title, done: $0.done, total: $0.total) }
        )
        HStack(spacing: Spacing.iconToLabel) {
            if let banner, banner.isError {
                message(banner)
            } else if let line {
                activityLine(line)
            } else if let banner {
                message(banner)
            }
        }
        .lineLimit(1)
        // When what the strip shows changes, not on every progress tick.
        .animation(AppMotion.banner, value: Self.shown(line: line, banner: banner))
    }

    /// What the strip shows: an error, the activity line, a message, or
    /// nothing.
    nonisolated static func shown(line: FileActivityLine?, banner: FileBrowserModel.Banner?) -> Int {
        if let banner, banner.isError {
            return 1
        }
        if line != nil {
            return 2
        }
        return banner == nil ? 0 : 3
    }

    nonisolated static func snapshot(_ item: FileActivity.TransferItem) -> FileActivityLine.Transfer {
        let phase: FileActivityLine.Transfer.Phase
        switch item.phase {
        case .waiting: phase = .waiting
        case .running: phase = .running
        case .done: phase = .done
        case .failed: phase = .failed
        case .cancelled: phase = .cancelled
        }
        return FileActivityLine.Transfer(
            isUpload: item.direction == .upload,
            phase: phase,
            transferredBytes: item.transferredBytes,
            totalBytes: item.totalBytes,
            hasLocalFile: item.localURL != nil
        )
    }

    // MARK: Transfers and operations

    @ViewBuilder
    private func activityLine(_ line: FileActivityLine) -> some View {
        let isWorking = activity.transfers.contains(where: \.isActive) || !activity.operations.isEmpty
        if isWorking {
            ProgressView()
                .controlSize(.mini)
                .accessibilityHidden(true)
        } else {
            Image(systemName: line.isFailure ? "xmark.circle" : "checkmark.circle")
                .font(AppFont.caption)
                .foregroundStyle(line.isFailure ? StatusTone.critical.color : AppColor.textSecondary)
                .accessibilityHidden(true)
        }
        Button {
            showsDetail = true
        } label: {
            Text(line.text)
                .font(AppFont.caption.monospacedDigit())
                .foregroundStyle(line.isFailure ? StatusTone.critical.color.legibleText(in: colorScheme) : AppColor.textSecondary)
                .truncationMode(.middle)
        }
        .buttonStyle(.plain)
        .help("Show each transfer and operation")
        .popover(isPresented: $showsDetail, arrowEdge: .top) {
            FileActivityDetail(activity: activity)
        }
        .accessibilityLabel("File activity")
        .accessibilityValue(line.text)
        if let action = line.action {
            activityButton(action)
        }
    }

    @ViewBuilder
    private func activityButton(_ action: FileActivityLine.Action) -> some View {
        switch action {
        case .cancelTransfers:
            Button("Cancel") {
                for transfer in activity.transfers where transfer.isActive {
                    activity.cancelTransfer(transfer.id)
                }
            }
            .controlSize(.small)
            .help("Stop every transfer still running or waiting; finished ones stay")
        case .cancelOperation:
            if let operation = activity.operations.first, !operation.cancelRequested {
                Button("Cancel") {
                    activity.cancelOperation(operation.id)
                }
                .controlSize(.small)
                .help(OperationRow.cancelHelp(operation.kind))
            }
        case .showInFinder:
            Button("Show in Finder") {
                let urls = activity.transfers.filter { $0.phase == .done }.compactMap(\.localURL)
                activity.revealDownloads(urls)
            }
            .controlSize(.small)
        case .details:
            Button("Details") {
                showsDetail = true
            }
            .controlSize(.small)
        }
    }

    // MARK: Messages

    @ViewBuilder
    private func message(_ banner: FileBrowserModel.Banner) -> some View {
        Image(systemName: banner.isError ? "exclamationmark.triangle.fill" : "checkmark.circle")
            .font(AppFont.caption)
            .foregroundStyle(banner.isError ? StatusTone.critical.color : AppColor.textSecondary)
            .accessibilityHidden(true)
        Button {
            showsMessage = true
        } label: {
            Text(banner.message)
                .font(AppFont.caption)
                .foregroundStyle(banner.isError ? StatusTone.critical.color.legibleText(in: colorScheme) : AppColor.textSecondary)
                .truncationMode(.tail)
        }
        .buttonStyle(.plain)
        .help(banner.message)
        .popover(isPresented: $showsMessage, arrowEdge: .top) {
            Text(banner.message)
                .font(AppFont.body)
                .textSelection(.enabled)
                .padding(Spacing.groupLarge)
                .frame(maxWidth: 420, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityLabel(banner.isError ? "Error" : "Message")
        .accessibilityValue(banner.message)
        if let action = banner.action {
            Button(Self.title(of: action)) {
                onBannerAction(action)
            }
            .controlSize(.small)
        }
        Button(action: onDismissBanner) {
            Image(systemName: "xmark")
                .font(AppSymbol.control)
                .imageScale(.small)
        }
        .buttonStyle(.plain)
        .foregroundStyle(AppColor.textSecondary)
        .help("Dismiss")
        .accessibilityLabel("Dismiss message")
    }

    static func title(of action: FileBrowserModel.Banner.Action) -> String {
        switch action {
        case .reveal:
            return "Show"
        case .openTrash:
            return "Open Trash"
        }
    }
}

/// The popover behind the activity line: every transfer and background
/// operation with its own progress and buttons.
struct FileActivityDetail: View {
    @ObservedObject var activity: FileActivity

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.item) {
            Text("Transfers and operations")
                .font(AppFont.bodyEmphasised)
            if activity.transfers.isEmpty && activity.operations.isEmpty {
                Text("Nothing running.")
                    .font(AppFont.caption)
                    .foregroundStyle(AppColor.textSecondary)
            }
            ForEach(activity.operations) { operation in
                OperationRow(operation: operation) {
                    activity.cancelOperation(operation.id)
                }
            }
            ForEach(activity.transfers) { transfer in
                TransferRow(
                    item: transfer,
                    onCancel: { activity.cancelTransfer(transfer.id) },
                    onDismiss: { activity.dismissTransfer(transfer.id) },
                    onReveal: { activity.revealInFinder(transfer.id) }
                )
            }
        }
        .padding(Spacing.groupLarge)
        .frame(minWidth: 320, maxWidth: 520, alignment: .leading)
    }
}

// MARK: - Transfer row

private struct TransferRow: View {
    let item: FileActivity.TransferItem
    let onCancel: () -> Void
    let onDismiss: () -> Void
    let onReveal: () -> Void

    @State private var showsFailure = false

    var body: some View {
        HStack(spacing: Spacing.iconToLabel) {
            Image(systemName: item.direction == .upload ? "arrow.up.circle" : "arrow.down.circle")
                .foregroundStyle(AppColor.textSecondary)
                .accessibilityHidden(true)
            Text(item.filename)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 260, alignment: .leading)
            Spacer(minLength: Spacing.item)
            statusView
        }
        .font(AppFont.caption)
        .help(accessibilitySummary)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilitySummary)
    }

    @ViewBuilder
    private var statusView: some View {
        switch item.phase {
        case .waiting:
            Text("Waiting…")
                .foregroundStyle(AppColor.textSecondary)
            cancelButton

        case .running:
            if item.cancelRequested {
                ProgressView()
                    .controlSize(.mini)
                Text("Cancelling…")
                    .foregroundStyle(AppColor.textSecondary)
            } else {
                if let fraction = item.fractionCompleted {
                    ProgressView(value: fraction)
                        .progressViewStyle(.linear)
                        .frame(width: 54)
                } else {
                    ProgressView()
                        .controlSize(.mini)
                }
                Text(progressText)
                    .font(AppFont.caption.monospacedDigit())
                    .foregroundStyle(AppColor.textSecondary)
                cancelButton
            }

        case .done:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(AppColor.textSecondary)
                .accessibilityHidden(true)
            if item.localURL != nil {
                Button(action: onReveal) {
                    Image(systemName: "magnifyingglass")
                        .font(AppSymbol.control)
                        .imageScale(.small)
                }
                .buttonStyle(.plain)
                .foregroundStyle(AppColor.textSecondary)
                .help("Show in Finder")
                .accessibilityLabel("Show \(item.filename) in Finder")
            }

        case .cancelled:
            Text("Cancelled")
                .foregroundStyle(AppColor.textSecondary)

        case .failed(let message):
            Image(systemName: "xmark.circle.fill")
                .foregroundStyle(StatusTone.critical.color)
                .accessibilityHidden(true)
            Button {
                showsFailure = true
            } label: {
                Text(message)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 220, alignment: .leading)
                    .legibleForeground(StatusTone.critical.color)
            }
            .buttonStyle(.plain)
            .help("Show the full error")
            .popover(isPresented: $showsFailure, arrowEdge: .top) {
                Text(message)
                    .font(AppFont.body)
                    .textSelection(.enabled)
                    .padding(Spacing.groupLarge)
                    .frame(maxWidth: 420, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(AppSymbol.control)
                    .imageScale(.small)
            }
            .buttonStyle(.plain)
            .foregroundStyle(AppColor.textSecondary)
            .accessibilityLabel("Dismiss failed transfer")
        }
    }

    private var cancelButton: some View {
        Button(action: onCancel) {
            Image(systemName: "xmark.circle.fill")
                .font(AppFont.caption)
        }
        .buttonStyle(.plain)
        .foregroundStyle(AppColor.textSecondary)
        .help(item.phase == .waiting ? "Remove from the queue" : "Cancel this transfer")
        .accessibilityLabel("Cancel \(item.direction == .upload ? "upload" : "download") of \(item.filename)")
    }

    /// "42% · 12.3 MB/s", or bytes so far when the size is unknown.
    @MainActor
    private var progressText: String {
        var parts: [String] = []
        if let fraction = item.fractionCompleted {
            parts.append("\(Int((fraction * 100).rounded(.down)))%")
        } else if item.transferredBytes > 0 {
            parts.append(FileDisplay.byteText(item.transferredBytes))
        } else {
            parts.append("Starting…")
        }
        if let rate = item.bytesPerSecond, rate > 0 {
            parts.append(FileDisplay.rateText(rate))
        }
        return parts.joined(separator: " · ")
    }

    private var accessibilitySummary: String {
        let direction = item.direction == .upload
            ? "Upload of \(item.filename) to \(item.clusterName)"
            : "Download of \(item.filename) from \(item.clusterName)"
        switch item.phase {
        case .waiting:
            return "\(direction) waiting for a free transfer slot"
        case .running:
            return "\(direction) in progress"
        case .done:
            return "\(direction) finished"
        case .cancelled:
            return "\(direction) cancelled"
        case .failed(let message):
            return "\(direction) failed: \(message)"
        }
    }
}

// MARK: - Operation row

private struct OperationRow: View {
    let operation: FileActivity.BackgroundOperation
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: Spacing.iconToLabel) {
            Image(systemName: operation.kind == .delete ? "trash" : "arrow.right.doc.on.clipboard")
                .foregroundStyle(operation.kind == .delete ? StatusTone.critical.color : StatusTone.warning.color)
                .accessibilityHidden(true)
            Text(operation.title)
                .lineLimit(1)
                .frame(maxWidth: 260, alignment: .leading)
            Spacer(minLength: Spacing.item)
            if operation.total > 1 {
                ProgressView(value: Double(operation.done), total: Double(max(operation.total, 1)))
                    .progressViewStyle(.linear)
                    .frame(width: 54)
                Text("\(operation.done) of \(operation.total)")
                    .font(AppFont.caption.monospacedDigit())
                    .foregroundStyle(AppColor.textSecondary)
            } else {
                ProgressView()
                    .controlSize(.mini)
            }
            if operation.unansweredPolls > 0 {
                Text("waiting for \(operation.clusterName)…")
                    .legibleForeground(StatusTone.warning.color)
            }
            if operation.cancelRequested {
                Text("Cancelling…")
                    .foregroundStyle(AppColor.textSecondary)
            } else {
                Button(action: onCancel) {
                    Image(systemName: "xmark.circle.fill")
                        .font(AppFont.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(AppColor.textSecondary)
                .help(cancelHelp)
                .accessibilityLabel("Cancel: \(operation.title)")
            }
        }
        .font(AppFont.caption)
        .help(helpText)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(operation.title) on \(operation.clusterName), \(operation.done) of \(operation.total) done")
    }

    private var cancelHelp: String {
        Self.cancelHelp(operation.kind)
    }

    static func cancelHelp(_ kind: FileActivity.BackgroundOperation.Kind) -> String {
        kind == .delete
            ? "Stop deleting. Items already removed are gone; the rest stay."
            : "Stop copying. Items already copied stay in the home trash; the rest stay where they are."
    }

    private var helpText: String {
        var text = "\(operation.title) on \(operation.clusterName). Runs on the login node, so it continues even if "
            + "the app quits or the connection drops."
        if let current = operation.current {
            text += "\nNow: \(current)"
        }
        return text
    }
}
