import HPCCore
import SwiftUI

// MARK: - Jobs page: "Resource use"

/// What each running job is using, sampled on its nodes about once a minute:
/// GPU utilisation and memory, CPUs busy against CPUs allocated, and memory
/// against the job's limit — with a verdict, so an under-used allocation
/// stands out at a glance.
struct JobUsagePanel: View {
    let rows: [JobRow]
    let usage: [String: JobUsageSummary]
    let history: JobUsageHistory
    @Binding var isSampling: Bool
    var onSelect: (Job) -> Void

    private var running: [JobRow] {
        rows.filter { $0.state.occupiesNodes && !$0.job.isArrayRemainder }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                SectionHeader(
                    title: "Resource use",
                    subtitle: isSampling
                        ? "Sampled on the compute nodes about once a minute"
                        : "Sampling is off"
                )
                Spacer(minLength: 8)
                Toggle("Sample", isOn: $isSampling)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .help("Once a minute, while a job of yours runs, the login node reaches its nodes over ssh (allowed only where you have a job) and reads nvidia-smi and the job's cgroup counters. Read-only: no job steps, nothing written; nvidia-smi runs for about a second inside the job's allocation.")
            }
            if running.isEmpty {
                Text("No running jobs.")
                    .font(.caption)
                    .foregroundStyle(AppColor.textSecondary)
            } else if isSampling || !usage.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 300, maximum: 460), spacing: 10, alignment: .top)], spacing: 10) {
                    ForEach(running) { row in
                        Button {
                            onSelect(row.job)
                        } label: {
                            JobUsageCard(
                                row: row,
                                summary: usage[row.job.jobId],
                                series: history.series(for: row.job.jobId)
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Opens job details")
                    }
                }
            }
        }
    }
}

/// One running job's usage: a verdict line, four meters and the GPU trend.
struct JobUsageCard: View {
    let row: JobRow
    let summary: JobUsageSummary?
    let series: [JobUsagePoint]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(row.job.name)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(row.job.displayJobID)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(AppColor.textSecondary)
                Spacer(minLength: 4)
                if let summary {
                    TimelineView(.periodic(from: .now, by: 15)) { context in
                        Text(SessionAge.text(context.date.timeIntervalSince(summary.sampledAt)) + " ago")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            if let summary {
                Label(summary.verdictText, systemImage: verdictIcon(summary))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(verdictColor(summary))
                    .lineLimit(2)

                if summary.allocatedGPUCount > 0 || !summary.gpus.isEmpty {
                    UsageMeterRow(
                        title: "GPU",
                        fraction: summary.meanGPUUtilization.map { $0 / 100 },
                        value: summary.meanGPUUtilization.map { "\(Int($0.rounded()))%" },
                        detail: summary.gpus.isEmpty ? nil : "\(summary.gpus.count) × \(JobUsageSummary.shortGPUName(summary.gpus.first?.name ?? ""))",
                        color: AppColor.inUse,
                        stacked: true
                    )
                    UsageMeterRow(
                        title: "GPU mem",
                        fraction: summary.gpuMemoryFraction,
                        value: summary.gpuMemoryUsedMB.map(Self.gigabytes),
                        detail: summary.gpuMemoryTotalMB.map { "of \(Self.gigabytes($0))" },
                        color: AppColor.inUse,
                        stacked: true
                    )
                }
                UsageMeterRow(
                    title: "CPU",
                    fraction: summary.cpuFraction.map { min($0, 1) },
                    value: summary.cpusBusy.map { String(format: "%.1f", $0) },
                    detail: summary.cpusAllocated.map { "of \($0) cores" },
                    color: AppColor.inUse,
                    stacked: true
                )
                UsageMeterRow(
                    title: "Memory",
                    fraction: summary.memoryFraction,
                    value: summary.memoryUsedMB.map(Self.gigabytes),
                    detail: summary.memoryLimitMB.map { "of \(Self.gigabytes($0))" },
                    color: AppColor.inUse,
                    stacked: true
                )
                if series.count > 1 {
                    JobUsageSparkline(series: series)
                        .frame(height: 40)
                }
                ForEach(summary.notes, id: \.self) { note in
                    Text(note)
                        .font(.caption2)
                        .foregroundStyle(AppColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("Waiting for the first sample…")
                    .font(.caption)
                    .foregroundStyle(AppColor.textSecondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .groupSurface()
        .accessibilityElement(children: .combine)
    }

    private func verdictIcon(_ summary: JobUsageSummary) -> String {
        switch summary.gpuVerdict {
        case .wellUsed: return "checkmark.circle.fill"
        case .someIdle, .mostlyIdle: return "exclamationmark.triangle.fill"
        case .partlyUsed: return "circle.lefthalf.filled"
        case .unknown: return summary.allocatedGPUCount > 0 ? "questionmark.circle" : "cpu"
        }
    }

    private func verdictColor(_ summary: JobUsageSummary) -> Color {
        switch summary.gpuVerdict {
        case .wellUsed: return .green
        case .someIdle, .mostlyIdle: return .orange
        case .partlyUsed: return .yellow
        case .unknown: return .secondary
        }
    }

    static func gigabytes(_ megabytes: Double) -> String {
        megabytes >= 1024 ? String(format: "%.1f GB", megabytes / 1024) : "\(Int(megabytes.rounded())) MB"
    }
}

/// "GPU  ▓▓▓▓▓▓▓░░  92%  4 × H200".
struct UsageMeterRow: View {
    let title: String
    let fraction: Double?
    let value: String?
    let detail: String?
    let color: Color
    /// Fixed width for the detail text, so the bars of one block line up.
    var detailWidth: CGFloat = 96
    /// Label and figures on one line, a full-width bar under them: for the
    /// narrow cards, where a bar beside the text would be a stub.
    var stacked = false

    var body: some View {
        Group {
            if stacked {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.caption)
                            .foregroundStyle(AppColor.textSecondary)
                        Spacer(minLength: 4)
                        Text(value ?? "—")
                            .font(.caption.monospacedDigit().weight(.medium))
                        if let detail {
                            Text(detail)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(AppColor.textSecondary)
                                .lineLimit(1)
                        }
                    }
                    FractionBar(fraction: fraction, color: color)
                        .frame(height: 6)
                }
            } else {
                inline
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue([value, detail].compactMap { $0 }.joined(separator: " "))
    }

    private var inline: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.caption)
                .foregroundStyle(AppColor.textSecondary)
                .frame(width: 58, alignment: .leading)
            FractionBar(fraction: fraction, color: color)
                .frame(height: 7)
            Text(value ?? "—")
                .font(.caption.monospacedDigit().weight(.medium))
                .frame(minWidth: 50, alignment: .trailing)
            if let detail {
                Text(detail)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(AppColor.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(width: detailWidth, alignment: .leading)
            }
        }
    }
}

struct FractionBar: View {
    let fraction: Double?
    let color: Color

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(AppColor.track)
                if let fraction {
                    Capsule()
                        .fill(color.gradient)
                        .frame(width: max(proxy.size.width * min(max(fraction, 0), 1), fraction > 0 ? 3 : 0))
                }
            }
        }
        .animation(AppTheme.softSpring, value: fraction)
    }
}

/// GPU utilisation (and GPU memory) over the recent samples.
struct JobUsageSparkline: View {
    let series: [JobUsagePoint]

    /// GPU utilisation and GPU memory, or CPU for samples with no GPU
    /// figure, in percent; each line joins the samples that have it.
    var lines: [ChartLine] {
        [
            ChartLine(id: "GPU", color: ChartSeries.gpu, runs: [series.compactMap { point in point.gpuUtilization.map { (point.date, $0) } }]),
            ChartLine(id: "GPU memory", color: ChartSeries.gpuMemory.opacity(0.7), runs: [series.compactMap { point in point.gpuMemoryFraction.map { (point.date, $0 * 100) } }]),
            ChartLine(id: "CPU", color: ChartSeries.cpu, runs: [series.compactMap { point in
                point.gpuUtilization == nil ? point.cpuFraction.map { (point.date, $0 * 100) } : nil
            }])
        ]
    }

    var body: some View {
        GeometryReader { geometry in
            let dates = series.map(\.date)
            let mapping = PlotMapping(
                plot: CGRect(origin: .zero, size: geometry.size).insetBy(dx: 0, dy: 1),
                start: dates.min() ?? Date(),
                end: dates.max() ?? Date(),
                values: 0...100
            )
            ZStack {
                ForEach(lines) { line in
                    line.path(in: mapping)
                        .stroke(line.color, style: StrokeStyle(lineWidth: line.lineWidth, lineCap: .round, lineJoin: .round))
                }
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Recent utilisation")
    }
}

// MARK: - Job details

/// Per node and per GPU, with the trend since the app started watching.
struct JobUsageDetailSection: View {
    let summary: JobUsageSummary?
    let series: [JobUsagePoint]
    let isSampling: Bool

    var body: some View {
        DetailSection(title: "Resource use", systemImage: "gauge.with.dots.needle.67percent") {
            if let summary {
                Label(summary.verdictText, systemImage: "info.circle")
                    .font(.callout.weight(.medium))
                if let sustained = sustainedText {
                    Text(sustained)
                        .font(.caption)
                        .foregroundStyle(AppColor.textSecondary)
                }
                if series.count > 1 {
                    trendChart
                        .frame(height: 120)
                        .padding(.vertical, 4)
                }
                ForEach(summary.nodes) { node in
                    nodeBlock(node)
                }
            } else {
                Text(isSampling
                     ? "Not sampled yet — the first sample arrives within about a minute of the job starting."
                     : "Sampling is off (Resource use on the Jobs page).")
                    .font(.caption)
                    .foregroundStyle(AppColor.textSecondary)
            }
        }
    }

    private var sustainedText: String? {
        let values = series.compactMap(\.gpuUtilization)
        guard values.count > 2, let first = series.first?.date, let last = series.last?.date else {
            return nil
        }
        let mean = values.reduce(0, +) / Double(values.count)
        return "Average GPU utilisation \(Int(mean.rounded()))% over the last \(SessionAge.text(last.timeIntervalSince(first))) (\(values.count) samples)."
    }

    /// The four metrics in percent, each line joining the samples that
    /// have it, as `trendChart` draws them.
    var trendLines: [ChartLine] {
        func line(_ name: String, _ color: Color, _ value: (JobUsagePoint) -> Double?) -> ChartLine {
            ChartLine(id: name, color: color, monotone: false, runs: [series.compactMap { point in value(point).map { (point.date, $0) } }])
        }
        return [
            line("GPU utilisation", ChartSeries.gpu) { $0.gpuUtilization },
            line("GPU memory", ChartSeries.gpuMemory) { $0.gpuMemoryFraction.map { $0 * 100 } },
            line("CPU", ChartSeries.cpu) { $0.cpuFraction.map { $0 * 100 } },
            line("Memory", ChartSeries.memory) { $0.memoryFraction.map { $0 * 100 } }
        ]
    }

    private var trendChart: some View {
        let lines = trendLines
        return VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geometry in
                let dates = series.map(\.date)
                let start = dates.min() ?? Date()
                let end = dates.max() ?? Date()
                let valueTicks: [Double] = [0, 50, 100]
                let labelWidth = valueTicks.map { ChartLabelMetrics.width(of: "\(Int($0))%") }.max() ?? 0
                let mapping = PlotMapping(
                    plot: ChartLabelMetrics.plot(in: geometry.size, trailing: labelWidth, timeLabels: true),
                    start: start,
                    end: end,
                    values: 0...100
                )
                ZStack(alignment: .topLeading) {
                    ChartAxes(
                        mapping: mapping,
                        timeTicks: AxisTicks.dates(from: start, to: end, desiredCount: 4),
                        valueTicks: valueTicks,
                        valueText: { "\(Int($0))%" },
                        timeGridOpacity: 0.25,
                        valueGridOpacity: 0.15,
                        labelsAfterDashedLines: true
                    )
                    ForEach(lines) { line in
                        line.path(in: mapping)
                            .stroke(line.color, style: StrokeStyle(lineWidth: line.lineWidth, lineCap: .round, lineJoin: .round))
                    }
                }
            }
            ChartLegend(entries: lines.map { ($0.id, $0.color) })
        }
    }

    @ViewBuilder
    private func nodeBlock(_ node: JobNodeUsage) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(node.node)
                .font(.caption.weight(.semibold).monospaced())
            ForEach(node.gpus) { gpu in
                UsageMeterRow(
                    title: "GPU \(gpu.index.map(String.init) ?? "?")",
                    fraction: gpu.utilizationPercent.map { $0 / 100 },
                    value: gpu.utilizationPercent.map { "\(Int($0.rounded()))%" },
                    detail: gpuDetail(gpu),
                    color: AppColor.inUse,
                    detailWidth: 240
                )
            }
            UsageMeterRow(
                title: "CPU",
                fraction: node.cpusBusy.flatMap { busy in node.cpusAllocated.map { min(busy / Double(max($0, 1)), 1) } },
                value: node.cpusBusy.map { String(format: "%.1f", $0) },
                detail: node.cpusAllocated.map { "of \($0) cores" },
                color: AppColor.inUse,
                detailWidth: 240
            )
            UsageMeterRow(
                title: "Memory",
                fraction: node.memoryUsedMB.flatMap { used in node.memoryLimitMB.map { min(used / max($0, 1), 1) } },
                value: node.memoryUsedMB.map(JobUsageCard.gigabytes),
                detail: memoryDetail(node),
                color: AppColor.inUse,
                detailWidth: 240
            )
            if let note = node.note {
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(AppColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 4)
    }

    private func gpuDetail(_ gpu: GPUUsage) -> String {
        var parts: [String] = []
        if let used = gpu.memoryUsedMB, let total = gpu.memoryTotalMB {
            parts.append("\(JobUsageCard.gigabytes(used)) / \(JobUsageCard.gigabytes(total))")
        }
        if let watts = gpu.powerWatts {
            parts.append("\(Int(watts.rounded())) W")
        }
        if let temperature = gpu.temperatureC {
            parts.append("\(Int(temperature.rounded()))°C")
        }
        return parts.joined(separator: " · ")
    }

    private func memoryDetail(_ node: JobNodeUsage) -> String? {
        var parts: [String] = []
        if let limit = node.memoryLimitMB {
            parts.append("of \(JobUsageCard.gigabytes(limit))")
        }
        if let peak = node.memoryPeakMB {
            parts.append("peak \(JobUsageCard.gigabytes(peak))")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
