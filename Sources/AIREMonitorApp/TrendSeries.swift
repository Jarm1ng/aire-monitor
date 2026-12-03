import HPCCore
import SwiftUI

// Time-based trend charts for the Jobs, Capacity and Storage pages. History
// points are plotted against their collection time — never their index — so
// a sleep or VPN outage shows as a gap instead of one straight segment, and
// every page charts the same window of the same series.

// MARK: - Window

/// How much history the charts show. One app-wide preference
/// (`@AppStorage(TrendWindow.storageKey)`), so every page covers the same
/// period.
enum TrendWindow: String, CaseIterable, Identifiable {
    case hour = "1h"
    case sixHours = "6h"
    case day = "24h"

    static let storageKey = "trendWindow"

    var id: String { rawValue }

    var duration: TimeInterval {
        switch self {
        case .hour: return 3600
        case .sixHours: return 6 * 3600
        case .day: return 24 * 3600
        }
    }

    var title: String {
        switch self {
        case .hour: return "1 h"
        case .sixHours: return "6 h"
        case .day: return "24 h"
        }
    }

    /// "the last hour", "the last 6 hours".
    var phrase: String {
        switch self {
        case .hour: return "the last hour"
        case .sixHours: return "the last 6 hours"
        case .day: return "the last 24 hours"
        }
    }
}

/// The window picker of the pages with charts: segmented, or a menu where
/// the tab row is short of room.
struct TrendWindowPicker: View {
    @Binding var window: TrendWindow
    var isMenu = false

    var body: some View {
        Group {
            if isMenu {
                picker.pickerStyle(.menu)
            } else {
                picker.pickerStyle(.segmented)
            }
        }
        .labelsHidden()
        .fixedSize()
        .help("How much history the charts show")
        .accessibilityLabel("Trend window")
    }

    private var picker: some View {
        Picker("Trend window", selection: $window) {
            ForEach(TrendWindow.allCases) { option in
                Text(option.title).tag(option)
            }
        }
    }
}

// MARK: - Timeline

/// A cluster's history with every timestamp parsed once, in time order.
/// Parsing 1,740 timestamps costs milliseconds even read by hand
/// (`TrendPoint.collectionDate`), and the dashboards re-render several
/// times per refresh, so timelines are memoised per history version
/// (`TrendTimeline.cached(for:)`).
struct TrendTimeline {
    let points: [TrendPoint]
    let dates: [Date]
    /// Median spacing between consecutive points of the newest hour (the
    /// refresh cadence when healthy).
    let typicalSpacing: TimeInterval
    /// Points before this were thinned to one a minute (HistoryRetention);
    /// a minute between them is no gap.
    let thinnedBefore: Date

    /// `date` reads a point's collection time (parsed from its text by
    /// default; `cached(for:)` passes one that remembers them).
    init(history: [TrendPoint], date: (TrendPoint) -> Date? = { $0.collectionDate }) {
        var pairs: [(TrendPoint, Date)] = []
        pairs.reserveCapacity(history.count)
        for point in history {
            if let date = date(point) {
                pairs.append((point, date))
            }
        }
        // History is appended in collection order; sort anyway (stable) so a
        // clock step can never draw lines backwards.
        if zip(pairs, pairs.dropFirst()).contains(where: { $0.1 > $1.1 }) {
            pairs = pairs.enumerated()
                .sorted { lhs, rhs in lhs.element.1 != rhs.element.1 ? lhs.element.1 < rhs.element.1 : lhs.offset < rhs.offset }
                .map(\.element)
        }
        points = pairs.map(\.0)
        dates = pairs.map(\.1)
        let thinnedBefore = (dates.last ?? .distantPast).addingTimeInterval(-HistoryRetention.fullResolutionSpan)
        self.thinnedBefore = thinnedBefore
        // From the newest hour only: a day of minute points would make
        // every minute the norm, and hide a two-minute outage there.
        let gaps = zip(dates, dates.dropFirst())
            .filter { $0.0 >= thinnedBefore }
            .map { $1.timeIntervalSince($0) }
            .sorted()
        typicalSpacing = gaps.isEmpty ? HPCDefaults.refreshInterval : gaps[gaps.count / 2]
    }

    /// A pause longer than this after the newest point breaks the line:
    /// three refresh intervals, so one slow or failed refresh does not, but
    /// sleep or an outage does.
    var gapThreshold: TimeInterval {
        3 * max(typicalSpacing, HPCDefaults.refreshInterval)
    }

    /// The same rule for a pause after the point at `date`: three times the
    /// spacing expected there, a minute where history was thinned.
    func gapThreshold(after date: Date) -> TimeInterval {
        date < thinnedBefore ? 3 * max(typicalSpacing, HistoryRetention.thinnedSpacing, HPCDefaults.refreshInterval) : gapThreshold
    }

    var lastDate: Date? { dates.last }

    /// The indices inside `window`, ending now — or at the last point while
    /// it is fresh, so the domain does not creep between refreshes.
    func slice(_ window: TrendWindow, now: Date = Date()) -> TrendSlice {
        // While points keep arriving the window ends at the newest one; once
        // they stop (paused, offline, asleep) it ends now, so the silence
        // shows as an empty stretch on the right instead of being hidden.
        var end = now
        if let last = lastDate, now.timeIntervalSince(last) < gapThreshold {
            end = last
        }
        let start = end.addingTimeInterval(-window.duration)
        let lower = dates.firstIndex { $0 >= start } ?? dates.count
        let upper = dates.lastIndex { $0 <= end }.map { $0 + 1 } ?? lower
        let range = lower..<max(upper, lower)
        return TrendSlice(timeline: self, indices: range, start: start, end: end)
    }

    // MARK: Memo

    @MainActor private static var cache: [String: (source: [TrendPoint], timeline: TrendTimeline)] = [:]

    /// Collection times already parsed, by their text. Each refresh adds a
    /// point, so a new history version is a new timeline; without this
    /// every one of its ~1,740 times (a day per cluster) was parsed again
    /// every 10 s, the largest part of a refresh's cost on a page with a
    /// chart.
    @MainActor private static var parsedDates: [String: Date] = [:]

    /// The timeline for `history`, parsed once per history version. Looked
    /// up by count and the first/last timestamps (which change whenever a
    /// point is appended or the oldest is dropped), but served only when
    /// the stored history is the same content: two histories with the same
    /// stamps and different figures must never share a timeline. The
    /// comparison is cheap on a hit, because the stored array usually
    /// shares its buffer with `history` and `==` returns at once.
    @MainActor
    static func cached(for history: [TrendPoint]) -> TrendTimeline {
        let key = "\(history.count)|\(history.first?.collectedAt ?? "")|\(history.last?.collectedAt ?? "")"
        if let entry = cache[key], entry.source == history {
            return entry.timeline
        }
        // Two clusters' days and then some; beyond that start over.
        if parsedDates.count > 8_000 {
            parsedDates.removeAll(keepingCapacity: true)
        }
        let timeline = TrendTimeline(history: history) { point in
            if let date = parsedDates[point.collectedAt] {
                return date
            }
            let date = point.collectionDate
            parsedDates[point.collectedAt] = date
            return date
        }
        // Two clusters, a couple of versions each in flight; keep it tiny.
        if cache.count >= 8 {
            cache.removeAll(keepingCapacity: true)
        }
        cache[key] = (history, timeline)
        return timeline
    }
}

/// The part of a timeline inside one window.
struct TrendSlice {
    let timeline: TrendTimeline
    let indices: Range<Int>
    let start: Date
    let end: Date

    var isEmpty: Bool { indices.isEmpty }
    var count: Int { indices.count }
    var latest: TrendPoint? { indices.isEmpty ? nil : timeline.points[indices.upperBound - 1] }

    /// Time actually covered by points in the window.
    var coveredSpan: TimeInterval {
        guard let first = indices.first, let last = indices.last else {
            return 0
        }
        return timeline.dates[last].timeIntervalSince(timeline.dates[first])
    }

    /// Silences longer than the gap threshold inside the window: breaks
    /// between its points, a break that straddles the window's start (an
    /// outage before the first point, not a fresh history: only counted
    /// when older points exist), and the stretch after the last point once
    /// points stopped (paused, offline, asleep). So "no gaps" means the
    /// covered span really is unbroken, never that a 58-minute outage
    /// before the newest points went unnoticed.
    var gapCount: Int {
        guard let first = indices.first, let last = indices.last else {
            return 0
        }
        let dates = timeline.dates
        var gaps = 0
        if first > 0, dates[first].timeIntervalSince(max(start, dates[first - 1])) > timeline.gapThreshold(after: dates[first - 1]) {
            gaps += 1
        }
        for index in indices.dropFirst() where dates[index].timeIntervalSince(dates[index - 1]) > timeline.gapThreshold(after: dates[index - 1]) {
            gaps += 1
        }
        if end.timeIntervalSince(dates[last]) > timeline.gapThreshold(after: dates[last]) {
            gaps += 1
        }
        return gaps
    }

    /// One metric over the window, split into segments at gaps and missing
    /// values, and thinned to at most `maxPoints` marks with min/max
    /// buckets so spikes survive. Drawing costs grow with the points, and a
    /// chart a few hundred points wide shows no more than this (Swift
    /// Charts, before the charts were drawn with shapes, took ~35 ms per
    /// render for 1,440 points in a 300 pt chart).
    /// Whether `series(value)` would have a sample, without building it:
    /// whether a chart drawing it gets a plot (`CaptionedTrendChart.drawsPlot`).
    func hasPoints(_ value: (TrendPoint) -> Double?) -> Bool {
        indices.contains { index in
            value(timeline.points[index]).map(\.isFinite) ?? false
        }
    }

    func series(maxPoints: Int = 320, _ value: (TrendPoint) -> Double?) -> TrendSeries {
        var segments: [[TrendSample]] = []
        var current: [TrendSample] = []
        var segment = 0
        var previousDate: Date?
        for index in indices {
            let date = timeline.dates[index]
            let brokeByGap = previousDate.map { date.timeIntervalSince($0) > timeline.gapThreshold(after: $0) } ?? false
            previousDate = date
            guard let raw = value(timeline.points[index]), raw.isFinite else {
                // A missing value is a gap too — never bridged, never zero.
                if !current.isEmpty {
                    segments.append(current)
                    current = []
                    segment += 1
                }
                continue
            }
            if brokeByGap, !current.isEmpty {
                segments.append(current)
                current = []
                segment += 1
            }
            current.append(TrendSample(date: date, value: raw, segment: segment))
        }
        if !current.isEmpty {
            segments.append(current)
        }
        let total = segments.reduce(0) { $0 + $1.count }
        let samples: [TrendSample]
        if total > maxPoints {
            // Each bucket contributes up to two marks (its min and max).
            let bucketSize = Int((Double(total) / Double(max(maxPoints / 2, 1))).rounded(.up))
            samples = segments.flatMap { Self.thin($0, bucketSize: bucketSize) }
        } else {
            samples = segments.flatMap { $0 }
        }
        let latest = latest.flatMap(value)
        return TrendSeries(samples: samples, latest: latest, start: start, end: end)
    }

    private static func thin(_ samples: [TrendSample], bucketSize: Int) -> [TrendSample] {
        guard bucketSize > 1, samples.count > 2 else {
            return samples
        }
        var result: [TrendSample] = []
        result.reserveCapacity(samples.count / bucketSize * 2 + 2)
        var start = 0
        while start < samples.count {
            let bucket = samples[start..<min(start + bucketSize, samples.count)]
            if let low = bucket.min(by: { $0.value < $1.value }), let high = bucket.max(by: { $0.value < $1.value }) {
                if low.date == high.date {
                    result.append(low)
                } else {
                    result.append(contentsOf: low.date < high.date ? [low, high] : [high, low])
                }
            }
            start += bucketSize
        }
        // Keep the true last point so the line ends at the latest value.
        if let last = samples.last, result.last?.date != last.date {
            result.append(last)
        }
        return result
    }
}

extension TrendSlice {
    /// "59 min of the last hour · 1 gap", "3 h 58 min of the last 6 hours
    /// · no gaps"; "no points in the last hour" for an empty window, where
    /// "no gaps" would read as complete coverage. `gapCount` also counts an
    /// outage before the window's first point and the silence after the
    /// last once points stopped, so a minute of data after a 58-minute
    /// outage says "1 gap".
    func coverageCaption(_ window: TrendWindow) -> String {
        guard !isEmpty else {
            return "no points in \(window.phrase)"
        }
        let gaps = gapCount
        let gapText = gaps == 0 ? "no gaps" : pluralized(gaps, "gap")
        return "\(spanText(coveredSpan)) of \(window.phrase) · \(gapText)"
    }

    /// The caption for one chart's `series`: as `coverageCaption`, and
    /// "no points in the last hour" also when the window has points but
    /// none of them carries this figure.
    func coverageCaption(_ window: TrendWindow, of series: TrendSeries) -> String {
        series.isEmpty ? "no points in \(window.phrase)" : coverageCaption(window)
    }
}

struct TrendSample: Identifiable, Equatable {
    let date: Date
    let value: Double
    /// Continuous run the sample belongs to; lines never join two runs.
    let segment: Int

    var id: Date { date }
}

/// One chart's data: samples in time order and the window's domain.
struct TrendSeries: Equatable {
    let samples: [TrendSample]
    /// The latest point's value (nil when missing).
    let latest: Double?
    let start: Date
    let end: Date

    var isEmpty: Bool { samples.isEmpty }

    /// What VoiceOver hears for the chart: its window, then the latest,
    /// lowest and highest values in it — "the last hour: latest 87%,
    /// lowest 40%, highest 92%" — or "no points in the last hour".
    func spokenSummary(isPercentage: Bool) -> String {
        let phrase = TrendWindow.allCases.min {
            abs($0.duration - end.timeIntervalSince(start)) < abs($1.duration - end.timeIntervalSince(start))
        }?.phrase ?? "the window"
        let values = samples.map(\.value)
        guard let lowest = values.min(), let highest = values.max(), let last = values.last else {
            return "no points in \(phrase)"
        }
        let text = { trendValueText($0, isPercentage: isPercentage) }
        let latestText = text(latest ?? last)
        if lowest == highest {
            return "\(phrase): \(latestText) throughout"
        }
        return "\(phrase): latest \(latestText), lowest \(text(lowest)), highest \(text(highest))"
    }

    /// Share of the domain at either end where an x-axis tick gets no time
    /// label: a centred "22:29" is about 28 pt wide, so at the narrowest
    /// chart (~180 pt plot) half of it needs ~8 % of the width.
    static let axisLabelMargin = 0.08

    /// Whether the x-axis tick at `date` gets a time label: only when the
    /// whole label fits inside the plot, i.e. the tick is not within
    /// `axisLabelMargin` of either end of the domain.
    func labelsAxisTick(at date: Date) -> Bool {
        let span = end.timeIntervalSince(start)
        guard span > 0 else {
            return true
        }
        let margin = span * Self.axisLabelMargin
        return date.timeIntervalSince(start) >= margin && end.timeIntervalSince(date) >= margin
    }

    /// Nearest sample to `date` (samples are sorted by date).
    func nearest(to date: Date) -> TrendSample? {
        guard !samples.isEmpty else {
            return nil
        }
        var low = 0
        var high = samples.count - 1
        while low < high {
            let mid = (low + high) / 2
            if samples[mid].date < date {
                low = mid + 1
            } else {
                high = mid
            }
        }
        if low > 0, abs(samples[low - 1].date.timeIntervalSince(date)) < abs(samples[low].date.timeIntervalSince(date)) {
            return samples[low - 1]
        }
        return samples[low]
    }
}

// MARK: - Chart

/// A time-axis trend chart: area + line per continuous segment, a visible
/// time axis, optional threshold rules, and a hover readout (time and
/// value) drawn in a separate layer, so moving the mouse never rebuilds the
/// marks. Equatable on its data so unchanged charts are skipped. Pages draw
/// it through `CaptionedTrendChart`, which leaves it out when the window
/// has no points.
struct TimeTrendChart: View, Equatable {
    let series: TrendSeries
    let color: Color
    var isPercentage = false
    /// A count (jobs, GPUs, nodes): the value axis shows whole numbers only.
    var isCount = false
    /// Dashed rules, e.g. the 75 % and 90 % storage thresholds.
    var thresholds: [Threshold] = []
    var compact = false

    struct Threshold: Equatable {
        let value: Double
        let color: Color
    }

    nonisolated static func == (lhs: TimeTrendChart, rhs: TimeTrendChart) -> Bool {
        lhs.series == rhs.series && lhs.color == rhs.color && lhs.isPercentage == rhs.isPercentage
            && lhs.isCount == rhs.isCount && lhs.thresholds == rhs.thresholds && lhs.compact == rhs.compact
    }

    private var yDomain: ClosedRange<Double> {
        if isPercentage {
            return 0...100
        }
        let maxValue = series.samples.map(\.value).max() ?? 1
        return 0...max(maxValue * 1.15, 1)
    }

    var body: some View {
        GeometryReader { geometry in
            let domain = yDomain
            let valueTicks = AxisTicks.values(in: domain, desiredCount: 3, wholeNumbers: isCount)
            let labelWidth = valueTicks.map { ChartLabelMetrics.width(of: AxisTicks.label($0, among: valueTicks)) }.max() ?? 0
            let mapping = PlotMapping(
                plot: ChartLabelMetrics.plot(in: geometry.size, trailing: labelWidth, timeLabels: true),
                start: series.start,
                end: series.end,
                values: domain
            )
            ZStack(alignment: .topLeading) {
                ChartAxes(
                    mapping: mapping,
                    timeTicks: AxisTicks.dates(from: series.start, to: series.end, desiredCount: compact ? 3 : 4),
                    // A label centred on a tick at either end of the domain
                    // would hang half outside the plot: such a tick keeps
                    // its gridline but shows no time.
                    labelsTime: series.labelsAxisTick(at:),
                    valueTicks: valueTicks
                )
                marks(mapping, height: geometry.size.height)
                ForEach(Array(thresholds.enumerated()), id: \.offset) { _, threshold in
                    Path { path in
                        let y = mapping.y(threshold.value)
                        path.move(to: CGPoint(x: mapping.plot.minX, y: y))
                        path.addLine(to: CGPoint(x: mapping.plot.maxX, y: y))
                    }
                    .stroke(threshold.color.opacity(Opacity.partial), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                }
                TrendHoverLayer(mapping: mapping, series: series, color: color, isPercentage: isPercentage)
            }
        }
        .accessibilityHidden(true)
    }

    /// Area and line for each continuous run, the area shaded from the
    /// line down to zero, fading towards the bottom of the plot.
    private func marks(_ mapping: PlotMapping, height: CGFloat) -> some View {
        var runs: [[CGPoint]] = []
        var current: [CGPoint] = []
        var segment: Int?
        for sample in series.samples {
            if sample.segment != segment, !current.isEmpty {
                runs.append(current)
                current = []
            }
            segment = sample.segment
            current.append(mapping.point(sample.date, sample.value))
        }
        if !current.isEmpty {
            runs.append(current)
        }
        let baseline = mapping.y(yDomain.lowerBound)
        var area = Path()
        var line = Path()
        for run in runs where run.count > 1 {
            MonotoneCurve.add(run, to: &area)
            area.addLine(to: CGPoint(x: run[run.count - 1].x, y: baseline))
            area.addLine(to: CGPoint(x: run[0].x, y: baseline))
            area.closeSubpath()
            MonotoneCurve.add(run, to: &line)
        }
        let top = height > 0 ? mapping.plot.minY / height : 0
        let bottom = height > 0 ? mapping.plot.maxY / height : 1
        return ZStack {
            area.fill(LinearGradient(
                colors: [color.opacity(Opacity.selectionStrong), color.opacity(0)],
                startPoint: UnitPoint(x: 0.5, y: top),
                endPoint: UnitPoint(x: 0.5, y: bottom)
            ))
            line.stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
        }
    }
}

/// A page's history chart with its caption line under it. With no points
/// in the window it draws no plot, only the caption, which then says so
/// ("… · no points in the last hour"): an empty box took a third of the
/// smallest window and said less than the line does.
struct CaptionedTrendChart: View {
    let series: TrendSeries
    let color: Color
    var isPercentage = false
    var isCount = false
    var thresholds: [TimeTrendChart.Threshold] = []
    var height: CGFloat = 84
    let caption: String
    var captionLineLimit = 1
    let help: String
    let accessibilityLabel: String

    /// Whether the plot is drawn: only with a point in the window.
    nonisolated static func drawsPlot(_ series: TrendSeries) -> Bool {
        !series.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.tight) {
            if Self.drawsPlot(series) {
                TimeTrendChart(series: series, color: color, isPercentage: isPercentage, isCount: isCount, thresholds: thresholds, compact: true)
                    .equatable()
                    .frame(height: height)
            }
            Text(caption)
                .font(AppFont.caption)
                .foregroundStyle(AppColor.textSecondary)
                .lineLimit(captionLineLimit)
                .help(help)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        // What, its window, latest, lowest and highest, then the coverage.
        .accessibilityValue("\(series.spokenSummary(isPercentage: isPercentage)); \(caption)")
    }
}

/// A history chart that follows its session on its own: it re-renders
/// with each new point, while the page around it, whose figures did not
/// change, is left alone.
struct SessionHistoryChart: View {
    @ObservedObject var session: ClusterSession
    let window: TrendWindow
    /// The chart for this window's slice of the session's history.
    let chart: (TrendSlice) -> CaptionedTrendChart

    var body: some View {
        let _ = RenderCounter.tick("SessionHistoryChart")
        chart(TrendTimeline.cached(for: session.history).slice(window))
    }
}

/// The hover rule, dot and "14:05 · 87%" readout. Its own view with its own
/// state: a hover change re-renders only this layer, not the chart marks.
private struct TrendHoverLayer: View {
    let mapping: PlotMapping
    let series: TrendSeries
    let color: Color
    let isPercentage: Bool

    @State private var hovered: TrendSample?

    var body: some View {
        let plot = mapping.plot
        ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(Color.clear)
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let location):
                        let nearest = series.nearest(to: mapping.date(atX: location.x))
                        if nearest != hovered {
                            hovered = nearest
                        }
                    case .ended:
                        if hovered != nil {
                            hovered = nil
                        }
                    }
                }

            if let hovered {
                let pointX = mapping.x(hovered.date)
                let pointY = mapping.y(hovered.value)
                Path { path in
                    path.move(to: CGPoint(x: pointX, y: plot.minY))
                    path.addLine(to: CGPoint(x: pointX, y: plot.maxY))
                }
                .stroke(Color.secondary.opacity(Opacity.partial), lineWidth: 1)
                .allowsHitTesting(false)

                Circle()
                    .fill(color)
                    .frame(width: 8, height: 8)
                    .position(x: pointX, y: pointY)
                    .allowsHitTesting(false)

                Text(readout(hovered))
                    .font(AppFont.caption.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, Spacing.iconToLabel)
                    .padding(.vertical, Spacing.tight)
                    .materialBackground(.regularMaterial, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                    .fixedSize()
                    .position(
                        x: min(max(pointX, plot.minX + 44), plot.maxX - 44),
                        y: max(pointY - 16, plot.minY + 8)
                    )
                    .allowsHitTesting(false)
            }
        }
    }

    private func readout(_ sample: TrendSample) -> String {
        let time = sample.date.formatted(date: .omitted, time: .shortened)
        return "\(time) · \(trendValueText(sample.value, isPercentage: isPercentage))"
    }
}

func trendValueText(_ value: Double, isPercentage: Bool) -> String {
    if isPercentage {
        return "\(Int(value.rounded()))%"
    }
    if value.rounded() == value {
        return "\(Int(value))"
    }
    return String(format: "%.1f", value)
}

/// "39 min", "3 h 58 min" for a covered span (minute precision; seconds
/// only below a minute).
func spanText(_ seconds: TimeInterval) -> String {
    let total = Int(seconds.rounded())
    if total < 60 {
        return total <= 0 ? "a moment" : "\(total) s"
    }
    return slurmDurationText(seconds: total / 60 * 60)
}

/// Storage threshold rules matching `StatusTone`'s 75 % / 90 % table.
let storageThresholds: [TimeTrendChart.Threshold] = [
    .init(value: 75, color: StatusTone.warning.color),
    .init(value: 90, color: StatusTone.critical.color)
]

// MARK: - GPU history values

/// Startable idle GPUs at one point, for the idle chart; nil (a gap) when
/// any GPU's allocation was unknown: `gpuIdle` then counts only the GPUs
/// known to be idle, and a line through it would read as GPUs filling up.
func gpuIdleCount(_ point: TrendPoint) -> Double? {
    guard (point.gpuUnknown ?? 0) == 0 else {
        return nil
    }
    return Double(point.gpuIdle)
}
