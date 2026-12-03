import HPCCore
import SwiftUI

// What a running job uses on its nodes, sampled about once a minute: the
// list's three small figures (JobListView) and, in the inspector, the
// verdict, the trend since the app started watching, and each node's GPUs,
// CPUs and memory.

// MARK: - Trend

/// The inspector's usage chart: GPU utilisation, GPU memory, CPU and
/// memory, in percent, each line joining the samples that have it.
struct JobUsageTrend: Equatable {
    let series: [JobUsagePoint]

    var lines: [ChartLine] {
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

    /// What VoiceOver hears for the chart: its span, then each line's
    /// latest, lowest and highest ("over the last 41 min: GPU utilisation
    /// latest 87%, lowest 40%, highest 95%; CPU …").
    var spokenSummary: String {
        guard let first = series.first?.date, let last = series.last?.date else {
            return "no samples yet"
        }
        let parts: [String] = lines.compactMap { line -> String? in
            let values: [Double] = line.runs.flatMap { run in run.map { point in point.value } }
            guard let lowest = values.min(), let highest = values.max(), let latest = values.last else {
                return nil
            }
            let text: (Double) -> String = { "\(Int($0.rounded()))%" }
            return lowest == highest
                ? "\(line.id) \(text(latest)) throughout"
                : "\(line.id) latest \(text(latest)), lowest \(text(lowest)), highest \(text(highest))"
        }
        let span = "over the last \(SessionAge.text(last.timeIntervalSince(first)))"
        return parts.isEmpty ? "\(span): no figures" : "\(span): " + parts.joined(separator: "; ")
    }

    /// "Average GPU utilisation 87% over the last 41 min (40 samples)."
    static func sustainedText(_ series: [JobUsagePoint]) -> String? {
        let values = series.compactMap(\.gpuUtilization)
        guard values.count > 2, let first = series.first?.date, let last = series.last?.date else {
            return nil
        }
        let mean = values.reduce(0, +) / Double(values.count)
        return "Average GPU utilisation \(Int(mean.rounded()))% over the last \(SessionAge.text(last.timeIntervalSince(first))) (\(values.count) samples)."
    }

    static func verdictIcon(_ summary: JobUsageSummary) -> String {
        switch summary.gpuVerdict {
        case .wellUsed: return "checkmark.circle.fill"
        case .someIdle, .mostlyIdle: return "exclamationmark.triangle.fill"
        case .partlyUsed: return "circle.lefthalf.filled"
        case .unknown: return summary.allocatedGPUCount > 0 ? "questionmark.circle" : "cpu"
        }
    }

    /// Green when the GPUs are well used, the warning colour when some or
    /// most sit idle; plain otherwise.
    static func verdictColor(_ summary: JobUsageSummary) -> Color {
        switch summary.gpuVerdict {
        case .wellUsed: return StatusTone.normal.color
        case .someIdle, .mostlyIdle: return StatusTone.warning.color
        case .partlyUsed, .unknown: return AppColor.textPrimary
        }
    }
}

/// The four usage lines on a time axis, 0 to 100 %, with a legend.
struct JobUsageTrendChart: View {
    let trend: JobUsageTrend

    var body: some View {
        let lines = trend.lines
        let series = trend.series
        VStack(alignment: .leading, spacing: Spacing.iconToLabel) {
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
                        timeTicks: AxisTicks.dates(from: start, to: end, desiredCount: 3),
                        valueTicks: valueTicks,
                        valueText: { "\(Int($0))%" },
                        timeGridOpacity: Opacity.selectionStrong,
                        valueGridOpacity: Opacity.selection,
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
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Usage over the last samples")
        .accessibilityValue(trend.spokenSummary)
    }
}

// MARK: - Per node

/// One node of a running job: each GPU, the CPUs and the memory.
struct JobNodeUsageBlock: View {
    let node: JobNodeUsage

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.item) {
            Text(node.node)
                .font(AppFont.identifier.weight(.semibold))
            ForEach(node.gpus) { gpu in
                UsageMeterRow(
                    title: "GPU \(gpu.index.map(String.init) ?? "?")",
                    fraction: gpu.utilizationPercent.map { $0 / 100 },
                    value: gpu.utilizationPercent.map { "\(Int($0.rounded()))%" },
                    detail: gpuDetail(gpu),
                    color: AppColor.inUse,
                    stacked: true
                )
            }
            UsageMeterRow(
                title: "CPU",
                fraction: node.cpusBusy.flatMap { busy in node.cpusAllocated.map { min(busy / Double(max($0, 1)), 1) } },
                value: node.cpusBusy.map { String(format: "%.1f", $0) },
                detail: node.cpusAllocated.map { "of \($0) cores" },
                color: AppColor.inUse,
                stacked: true
            )
            UsageMeterRow(
                title: "Memory",
                fraction: node.memoryUsedMB.flatMap { used in node.memoryLimitMB.map { min(used / max($0, 1), 1) } },
                value: node.memoryUsedMB.map(JobUsageFormat.gigabytes),
                detail: memoryDetail,
                color: AppColor.inUse,
                stacked: true
            )
            if let note = node.note {
                Text(note)
                    .font(AppFont.caption)
                    .foregroundStyle(AppColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func gpuDetail(_ gpu: GPUUsage) -> String {
        var parts: [String] = []
        if let used = gpu.memoryUsedMB, let total = gpu.memoryTotalMB {
            parts.append("\(JobUsageFormat.gigabytes(used)) / \(JobUsageFormat.gigabytes(total))")
        }
        if let watts = gpu.powerWatts {
            parts.append("\(Int(watts.rounded())) W")
        }
        if let temperature = gpu.temperatureC {
            parts.append("\(Int(temperature.rounded()))°C")
        }
        return parts.joined(separator: " · ")
    }

    private var memoryDetail: String? {
        var parts: [String] = []
        if let limit = node.memoryLimitMB {
            parts.append("of \(JobUsageFormat.gigabytes(limit))")
        }
        if let peak = node.memoryPeakMB {
            parts.append("peak \(JobUsageFormat.gigabytes(peak))")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

enum JobUsageFormat {
    /// Memory the collector reports in MiB, in the storage figures' binary
    /// units: "1.4 GiB", "512 MiB" (it said "GB" and "MB" for the same
    /// powers of 1024).
    static func gigabytes(_ megabytes: Double) -> String {
        byteSizeText(Int64((megabytes * 1024 * 1024).rounded()))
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
    /// Label and figures on one line, a full-width bar under them: for
    /// narrow places such as the inspector, where a bar beside the text
    /// would be a stub.
    var stacked = false

    var body: some View {
        Group {
            if stacked {
                VStack(alignment: .leading, spacing: Spacing.tight) {
                    HStack(spacing: Spacing.iconToLabel) {
                        Text(title)
                            .font(AppFont.caption)
                            .foregroundStyle(AppColor.textSecondary)
                        Spacer(minLength: Spacing.tight)
                        Text(value ?? missingValuePlaceholder)
                            .font(AppFont.caption.monospacedDigit().weight(.medium))
                        if let detail, !detail.isEmpty {
                            Text(detail)
                                .font(AppFont.caption.monospacedDigit())
                                .foregroundStyle(AppColor.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    CapsuleMeter(fraction: fraction, color: color, height: MeterSize.row)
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
        HStack(spacing: Spacing.item) {
            Text(title)
                .font(AppFont.caption)
                .foregroundStyle(AppColor.textSecondary)
                .frame(width: 58, alignment: .leading)
            CapsuleMeter(fraction: fraction, color: color, height: MeterSize.row)
            Text(value ?? missingValuePlaceholder)
                .font(AppFont.caption.monospacedDigit().weight(.medium))
                .frame(minWidth: 50, alignment: .trailing)
            if let detail {
                Text(detail)
                    .font(AppFont.caption.monospacedDigit())
                    .foregroundStyle(AppColor.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(width: detailWidth, alignment: .leading)
            }
        }
    }
}
