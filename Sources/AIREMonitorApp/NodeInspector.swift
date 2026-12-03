import HPCCore
import SwiftUI

// A node in the inspector (the Capacity page): its GPU slots, CPUs,
// memory, power, state and reason, and my jobs there, each opening the
// job on the Jobs page.

struct NodeInspector: View {
    @ObservedObject var session: ClusterSession
    let nodeName: String?
    /// Opens a job of mine running on the node (its Slurm id).
    let onOpenJob: (String) -> Void

    var body: some View {
        let nodes = session.snapshot?.nodes ?? []
        if let nodeName, let node = nodes.first(where: { $0.node == nodeName }) {
            let now = Date()
            let windows = ReservationSchedule.windows(session.scheduling.reservations.rows ?? [], now: now)
            NodeInspectorContent(
                profile: session.profile,
                node: node,
                coverage: NodeMetricCoverage(nodes: nodes),
                jobs: Self.jobs(on: node.node, in: session.snapshot?.jobs ?? []),
                reservations: (ReservationSchedule.windowsByNode(windows)[node.node] ?? []).map {
                    ReservationSchedule.line($0, now: now, clusterNodes: Set(nodes.map(\.node)))
                },
                onOpenJob: onOpenJob
            )
            .id(node.node)
        } else {
            JobInspectorPlaceholder(text: nodeName == nil ? "No node selected" : "This node is no longer listed")
        }
    }

    /// My jobs on `node`: those holding it now, by their expanded node
    /// list (never a substring match: gpu1 is not gpu10).
    static func jobs(on node: String, in jobs: [Job]) -> [Job] {
        jobs
            .filter { job in
                guard job.jobState.occupiesNodes else {
                    return false
                }
                let list = (job.nodeList?.isEmpty == false ? job.nodeList : nil) ?? job.reasonOrNodeList
                return expandNodeList(list).contains(node)
            }
            .sorted(by: jobDisplayOrder)
    }
}

struct NodeInspectorContent: View {
    let profile: ClusterProfile
    let node: NodeSummary
    let coverage: NodeMetricCoverage
    let jobs: [Job]
    /// Current and coming reservations that hold the node, as lines.
    var reservations: [String] = []
    let onOpenJob: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let role = NodeClass.role(of: node, on: profile)
        let state = NodeCellState(node: node, role: role)
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.groupLarge) {
                header(role: role, state: state)
                if node.gpuCount > 0 {
                    Divider()
                    gpus
                }
                Divider()
                cpusAndMemory
                Divider()
                myJobs
                Divider()
                details
            }
            .padding(Spacing.groupLarge)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Node \(node.node) details")
    }

    // MARK: Header

    private func header(role: PartitionRole, state: NodeCellState) -> some View {
        VStack(alignment: .leading, spacing: Spacing.iconToLabel) {
            Text(node.node)
                .font(AppFont.sectionTitle)
                .textSelection(.enabled)
            HStack(spacing: Spacing.iconToLabel) {
                Text(NodeClass.title(for: role))
                    .font(AppFont.supporting)
                    .foregroundStyle(AppColor.textSecondary)
                Text("·")
                    .foregroundStyle(AppColor.textSecondary)
                ClusterBadge(profile: profile, size: 16)
                Text(profile.displayName)
                    .font(AppFont.supporting)
            }
            // One state phrase: the map's own word in the map's colour, with
            // Slurm's reason beside it. Slurm's word ("mix") is under
            // Details.
            HStack(alignment: .firstTextBaseline, spacing: Spacing.item) {
                StatusDotLabel(text: state.title, color: NodeCellView.fill(state))
                    .help(state.help)
                if let reason {
                    Text(reason)
                        .font(AppFont.supporting)
                        .foregroundStyle(AppColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .help("Slurm's reason for the node's state (\(node.stateInfo.legendText))")
                }
            }
            // Who set the reason, and when ("Drained by root · 11 Oct …").
            if let author = NodeDetailText.reasonAuthor(node) {
                Text(author)
                    .font(AppFont.caption)
                    .foregroundStyle(AppColor.textSecondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var reason: String? {
        let text = node.reason.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty || text.lowercased() == "none" ? nil : text
    }

    // MARK: GPUs

    private var gpus: some View {
        let slots = GPUSlotKind.slots(for: node)
        let model = slurmGPUModelDisplayName(from: node.gres) ?? "GPU"
        return InspectorSection("GPUs") {
            HStack(spacing: Spacing.tight) {
                ForEach(Array(slots.enumerated()), id: \.offset) { index, slot in
                    RoundedRectangle(cornerRadius: Radius.cell, style: .continuous)
                        .fill(slot.color)
                        .overlay {
                            if slot == .unavailable {
                                HatchMark()
                                    .stroke(Color.primary.opacity(Opacity.dimmed), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                            }
                        }
                        .overlay {
                            RoundedRectangle(cornerRadius: Radius.cell, style: .continuous)
                                .strokeBorder(Color.primary.opacity(slot == .unknown ? Opacity.partial : Opacity.track), style: StrokeStyle(lineWidth: 1, dash: slot == .unknown ? [2, 2] : []))
                        }
                        .frame(width: 22, height: 22)
                        .help("GPU \(index): \(Self.slotText(slot))")
                        .accessibilityLabel("GPU \(index)")
                        .accessibilityValue(Self.slotText(slot))
                }
            }
            InspectorRow(label: "In use", value: node.knownGPUAllocated.map { "\(min($0, node.gpuCount)) of \(node.gpuCount) \(model)" } ?? "\(node.gpuCount) \(model), allocation unknown", monospaced: false)
            let stranded = slots.filter { $0 == .stranded }.count
            if stranded > 0 {
                Text("\(pluralized(stranded, "idle GPU")) stranded: the node's CPUs are all taken, so no job can start on \(stranded == 1 ? "it" : "them").")
                    .font(AppFont.caption)
                    .foregroundStyle(AppColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    static func slotText(_ slot: GPUSlotKind) -> String {
        switch slot {
        case .allocated: return "in use"
        case .idle: return "idle"
        case .stranded: return "idle, but the node's CPUs are full"
        case .unavailable: return "on a node that accepts no work"
        case .unknown: return "allocation unknown"
        }
    }

    // MARK: CPUs and memory

    private var cpusAndMemory: some View {
        InspectorSection("CPUs and memory") {
            if let total = node.cpuTotal {
                let idle = node.cpuIdle ?? max(total - (node.cpuAllocated ?? 0) - (node.cpuOther ?? 0), 0)
                meterRow(
                    label: "CPUs",
                    value: "\(groupedNumber(total - idle)) of \(groupedNumber(total)) in use",
                    fraction: total > 0 ? Double(total - idle) / Double(total) : nil
                )
            } else {
                InspectorRow(label: "CPUs", value: nil)
            }
            if let total = node.memoryMB {
                if let free = coverage.unallocatedMemoryMB(for: node) {
                    meterRow(
                        label: "Memory",
                        value: "\(formatMemoryGB(Double(total - free) / 1024)) of \(formatMemoryGB(Double(total) / 1024)) allocated",
                        fraction: total > 0 ? Double(total - free) / Double(total) : nil
                    )
                } else {
                    InspectorRow(label: "Memory", value: formatMemoryGB(Double(total) / 1024), help: "This cluster does not allocate memory as a resource, so only the node's size is known.", monospaced: false)
                }
            }
            if let watts = coverage.watts(for: node) {
                let average = node.averageWatts.map { " · average \(groupedNumber($0)) W" } ?? ""
                InspectorRow(label: "Power", value: "\(groupedNumber(watts)) W\(average)", monospaced: false)
            }
            if let load = node.cpuLoad {
                InspectorRow(label: "Load", value: String(format: "%.1f", load), monospaced: false)
            }
        }
    }

    private func meterRow(label: String, value: String, fraction: Double?) -> some View {
        InspectorRow(label: label) {
            VStack(alignment: .leading, spacing: Spacing.tight) {
                Text(value)
                    .font(AppFont.supporting.monospacedDigit())
                CapsuleMeter(fraction: fraction, color: AppColor.inUse, height: MeterSize.row)
            }
        }
    }

    // MARK: My jobs

    private var myJobs: some View {
        InspectorSection("Your jobs here") {
            if jobs.isEmpty {
                Text("None of your jobs runs on this node.")
                    .font(AppFont.caption)
                    .foregroundStyle(AppColor.textSecondary)
            } else {
                ForEach(jobs) { job in
                    Button {
                        onOpenJob(job.jobId)
                    } label: {
                        HStack(spacing: Spacing.iconToLabel) {
                            StatusDot(color: SlurmState(job: job).color, isHollow: SlurmState(job: job).isHollow)
                            Text(job.name.isEmpty ? missingValuePlaceholder : job.name)
                                .font(AppFont.body)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(job.displayJobID)
                                .font(AppFont.identifier)
                                .foregroundStyle(AppColor.textSecondary)
                                .fixedSize()
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right")
                                .font(AppSymbol.control)
                                .foregroundStyle(AppColor.textSecondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Show job \(job.jobId) on the Jobs page")
                }
            }
        }
    }

    // MARK: Details

    private var details: some View {
        let now = Date()
        return InspectorSection("Details") {
            ForEach(Array(reservations.enumerated()), id: \.offset) { _, line in
                InspectorRow(label: "Reserved", value: line, help: "A current or coming Slurm reservation that holds this node", monospaced: false)
            }
            if let hardware = NodeDetailText.hardware(node) {
                InspectorRow(label: "Hardware", value: hardware, help: "Sockets × cores × threads, memory, and GPUs per model", monospaced: false)
            }
            InspectorRow(label: "Partitions", value: node.partitions.joined(separator: ", "))
            InspectorRow(label: "Gres", value: node.gres == "(null)" ? nil : node.gres)
            InspectorRow(label: "Features", value: node.features == "(null)" ? nil : node.features)
            if let active = NodeDetailText.activeFeatures(node) {
                InspectorRow(label: "Active features", value: active)
            }
            if let disk = NodeDetailText.temporaryDisk(node) {
                InspectorRow(label: "Local disk", value: disk, help: "The node's temporary disk (TmpDisk)", monospaced: false)
            }
            if let boot = NodeDetailText.moment(node.bootTime, now: now) {
                InspectorRow(label: "Up since", value: boot, monospaced: false)
            }
            if let busy = NodeDetailText.moment(node.lastBusyTime, now: now) {
                InspectorRow(label: "Last busy", value: busy, help: "When the node last ran a job", monospaced: false)
            }
            InspectorRow(label: "Slurm state", value: node.stateLong ?? node.state)
        }
    }
}
