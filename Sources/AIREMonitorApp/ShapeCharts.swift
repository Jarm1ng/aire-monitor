import AppKit
import SwiftUI

// MARK: - Charts drawn with shapes
//
// The app's charts are lines and areas over a time axis. Swift Charts drew
// them, but the first chart on screen made the process take about 130 MB of
// graphics memory, a fixed cost whatever it drew (one chart or all of them,
// areas or lines, gradients or flat colours), held while Trends, Storage or
// a job's Resource use stayed visible: 277 MB of footprint with Trends open
// against 107 MB on the Overview (the Phase 3 soak). The same charts drawn
// with SwiftUI shapes need none of it. These pieces keep the look the
// charts had: a monotone curve, the same marks and colours, gridlines with
// the time below and the values on the trailing side.

/// A time × value domain mapped onto a plot rectangle (y grows upwards).
struct PlotMapping: Equatable {
    let plot: CGRect
    let start: Date
    let end: Date
    let values: ClosedRange<Double>

    func x(_ date: Date) -> CGFloat {
        let span = end.timeIntervalSince(start)
        guard span > 0 else {
            return plot.minX
        }
        return plot.minX + plot.width * CGFloat(date.timeIntervalSince(start) / span)
    }

    func y(_ value: Double) -> CGFloat {
        let span = values.upperBound - values.lowerBound
        guard span > 0 else {
            return plot.maxY
        }
        return plot.maxY - plot.height * CGFloat((value - values.lowerBound) / span)
    }

    func point(_ date: Date, _ value: Double) -> CGPoint {
        CGPoint(x: x(date), y: y(value))
    }

    /// The time at horizontal position `x`.
    func date(atX x: CGFloat) -> Date {
        guard plot.width > 0 else {
            return start
        }
        return start.addingTimeInterval(end.timeIntervalSince(start) * Double((x - plot.minX) / plot.width))
    }
}

/// A curve through points in x order whose every stretch between two
/// points is monotone, so it never overshoots a peak or dips below a
/// trough: cubic Béziers with Steffen's tangents (d3's monotoneX, the curve
/// `.interpolationMethod(.monotone)` drew).
enum MonotoneCurve {
    /// Adds the curve to `path`, starting with a move, or with a line from
    /// the current point when `continuing`.
    static func add(_ points: [CGPoint], to path: inout Path, continuing: Bool = false) {
        guard let first = points.first else {
            return
        }
        if continuing {
            path.addLine(to: first)
        } else {
            path.move(to: first)
        }
        guard points.count > 2 else {
            if points.count == 2 {
                path.addLine(to: points[1])
            }
            return
        }
        let slopes = tangents(points)
        for index in 0..<(points.count - 1) {
            let from = points[index]
            let to = points[index + 1]
            let third = (to.x - from.x) / 3
            path.addCurve(
                to: to,
                control1: CGPoint(x: from.x + third, y: from.y + third * slopes[index]),
                control2: CGPoint(x: to.x - third, y: to.y - third * slopes[index + 1])
            )
        }
    }

    /// The tangent (dy/dx) at each point: inside, zero at a turning point
    /// and otherwise the smallest of the two neighbouring slopes and half
    /// their weighted mean, doubled; at the ends, from the end stretch.
    static func tangents(_ points: [CGPoint]) -> [CGFloat] {
        let count = points.count
        guard count > 1 else {
            return Array(repeating: 0, count: count)
        }
        func slope(_ from: CGPoint, _ to: CGPoint) -> CGFloat {
            let width = to.x - from.x
            return width == 0 ? 0 : (to.y - from.y) / width
        }
        var result = Array(repeating: CGFloat(0), count: count)
        guard count > 2 else {
            let single = slope(points[0], points[1])
            return [single, single]
        }
        for index in 1..<(count - 1) {
            let before = points[index].x - points[index - 1].x
            let after = points[index + 1].x - points[index].x
            let incoming = slope(points[index - 1], points[index])
            let outgoing = slope(points[index], points[index + 1])
            let weighted = before + after == 0 ? 0 : (incoming * after + outgoing * before) / (before + after)
            let signs = sign(incoming) + sign(outgoing)
            result[index] = signs * min(abs(incoming), abs(outgoing), 0.5 * abs(weighted))
        }
        result[0] = (3 * slope(points[0], points[1]) - result[1]) / 2
        result[count - 1] = (3 * slope(points[count - 2], points[count - 1]) - result[count - 2]) / 2
        return result
    }

    private static func sign(_ value: CGFloat) -> CGFloat {
        value > 0 ? 1 : value < 0 ? -1 : 0
    }
}

/// Where axis marks go: about `desiredCount` round values or times.
enum AxisTicks {
    /// Values 1, 2 or 5 × 10ⁿ apart across `domain`, as many as come
    /// closest to `desiredCount`, the more of them on a tie: 0, 50, 100 for
    /// a percentage, 0, 10, 20, 30 up to 34.5 (as Swift Charts chose).
    /// A count (`wholeNumbers`) never steps by less than 1: 0 and 1, not
    /// 0, 0.5 and 1.0 jobs.
    static func values(in domain: ClosedRange<Double>, desiredCount: Int, wholeNumbers: Bool = false) -> [Double] {
        let span = domain.upperBound - domain.lowerBound
        guard span > 0, span.isFinite, desiredCount > 0 else {
            return [domain.lowerBound]
        }
        let exponent = (log10(span / Double(desiredCount))).rounded(.down)
        var best: [Double] = []
        for power in [exponent - 1, exponent, exponent + 1] {
            for base in [1.0, 2.0, 5.0] {
                let step = base * pow(10, power)
                let ticks = values(in: domain, step: wholeNumbers ? max(step, 1) : step)
                let miss = abs(ticks.count - desiredCount)
                let bestMiss = abs(best.count - desiredCount)
                if best.isEmpty || miss < bestMiss || (miss == bestMiss && ticks.count > best.count) {
                    best = ticks
                }
            }
        }
        return best
    }

    private static func values(in domain: ClosedRange<Double>, step: Double) -> [Double] {
        var ticks: [Double] = []
        var value = (domain.lowerBound / step).rounded(.up) * step
        while value <= domain.upperBound + step * 1e-9, ticks.count <= 50 {
            ticks.append(abs(value) < step * 1e-9 ? 0 : value)
            value += step
        }
        return ticks
    }

    /// A value label as Swift Charts wrote them: with the decimals the
    /// step needs ("1.0", "0.5"), zero as "0".
    static func label(_ value: Double, among ticks: [Double]) -> String {
        guard value != 0 else {
            return "0"
        }
        let step = ticks.count > 1 ? abs(ticks[1] - ticks[0]) : 1
        let decimals = step >= 1 && step.rounded() == step ? 0 : max(0, Int((-log10(step)).rounded(.up)))
        return value.formatted(.number.precision(.fractionLength(decimals)))
    }

    /// Clock steps a time axis may use.
    static let timeSteps: [TimeInterval] = [
        60, 120, 300, 600, 900, 1800, 3600, 2 * 3600, 3 * 3600, 6 * 3600, 12 * 3600, 24 * 3600, 2 * 86_400, 7 * 86_400
    ]

    /// Round local clock times across `start...end`, at most
    /// `desiredCount` of them (whole quarter hours for an hour, every six
    /// hours for a day).
    static func dates(from start: Date, to end: Date, desiredCount: Int, timeZone: TimeZone = .current) -> [Date] {
        let span = end.timeIntervalSince(start)
        guard span > 0, desiredCount > 0 else {
            return []
        }
        let step = timeSteps.first { span / $0 <= Double(desiredCount) } ?? timeSteps[timeSteps.count - 1]
        let offset = TimeInterval(timeZone.secondsFromGMT(for: start))
        var tick = ((start.timeIntervalSince1970 + offset) / step).rounded(.up) * step - offset
        var ticks: [Date] = []
        while tick <= end.timeIntervalSince1970, ticks.count < 60 {
            ticks.append(Date(timeIntervalSince1970: tick))
            tick += step
        }
        return ticks
    }
}

/// The label font and the room labels take, measured as AppKit lays them
/// out, so the plot leaves exactly that much beside and below it.
@MainActor
enum ChartLabelMetrics {
    static let font = NSFont.systemFont(ofSize: AppFont.axisTickSize)
    static let spacing: CGFloat = Spacing.tight

    static var lineHeight: CGFloat {
        (font.ascender - font.descender + font.leading).rounded(.up)
    }

    static func width(of text: String) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: font]).width.rounded(.up)
    }

    /// The plot inside `size`, leaving `trailing` for value labels and a row
    /// of time labels below (when `timeLabels`). The top value label is
    /// centred on the plot's top edge and stands half above it, as Swift
    /// Charts drew it.
    static func plot(in size: CGSize, trailing: CGFloat, timeLabels: Bool) -> CGRect {
        let top: CGFloat = 1
        let bottom = timeLabels ? lineHeight + spacing : 1
        let width = max(size.width - (trailing > 0 ? trailing + spacing : 0), 1)
        return CGRect(x: 0, y: top, width: width, height: max(size.height - top - bottom, 1))
    }
}

/// Gridlines and labels for both axes, below the marks.
struct ChartAxes: View {
    let mapping: PlotMapping
    var timeTicks: [Date]
    /// Which time ticks get a label (all by default).
    var labelsTime: (Date) -> Bool = { _ in true }
    var valueTicks: [Double]
    /// The label of a value tick (by default `AxisTicks.label`).
    var valueText: ((Double) -> String)?
    var timeGridOpacity = Opacity.hover
    var valueGridOpacity = Opacity.groupFillStrong
    var showsTimeLabels = true
    var showsValueLabels = true
    /// Swift Charts' default time axis: dashed lines running down through
    /// the label row, each label just after its line (otherwise solid lines
    /// in the plot and labels centred under them).
    var labelsAfterDashedLines = false

    var body: some View {
        let plot = mapping.plot
        ZStack(alignment: .topLeading) {
            Path { path in
                let bottom = labelsAfterDashedLines ? plot.maxY + ChartLabelMetrics.spacing + ChartLabelMetrics.lineHeight : plot.maxY
                for tick in timeTicks {
                    let x = mapping.x(tick)
                    path.move(to: CGPoint(x: x, y: plot.minY))
                    path.addLine(to: CGPoint(x: x, y: bottom))
                }
            }
            .stroke(Color.primary.opacity(timeGridOpacity), style: StrokeStyle(lineWidth: 0.5, dash: labelsAfterDashedLines ? [2, 2] : []))
            Path { path in
                for tick in valueTicks {
                    let y = mapping.y(tick)
                    path.move(to: CGPoint(x: plot.minX, y: y))
                    path.addLine(to: CGPoint(x: plot.maxX, y: y))
                }
            }
            .stroke(Color.primary.opacity(valueGridOpacity), lineWidth: 0.5)
            if showsTimeLabels {
                ForEach(timeTicks.filter(labelsTime).filter(fitsAfterLine), id: \.self) { tick in
                    let text = tick.formatted(.dateTime.hour().minute())
                    let x = labelsAfterDashedLines ? mapping.x(tick) + 3 + ChartLabelMetrics.width(of: text) / 2 : mapping.x(tick)
                    Text(text)
                        .font(AppFont.axisTick)
                        .foregroundStyle(AppColor.textSecondary)
                        .fixedSize()
                        .position(x: x, y: plot.maxY + ChartLabelMetrics.spacing + ChartLabelMetrics.lineHeight / 2)
                }
            }
            if showsValueLabels {
                ForEach(valueTicks, id: \.self) { tick in
                    let text = valueText?(tick) ?? AxisTicks.label(tick, among: valueTicks)
                    Text(text)
                        .font(AppFont.axisTick)
                        .foregroundStyle(AppColor.textSecondary)
                        .fixedSize()
                        .position(
                            x: plot.maxX + ChartLabelMetrics.spacing + ChartLabelMetrics.width(of: text) / 2,
                            y: mapping.y(tick)
                        )
                }
            }
        }
        .allowsHitTesting(false)
    }

    /// A label set after its line must end inside the plot: the last line
    /// stays unlabelled rather than run into the value labels.
    private func fitsAfterLine(_ tick: Date) -> Bool {
        guard labelsAfterDashedLines else {
            return true
        }
        let width = ChartLabelMetrics.width(of: tick.formatted(.dateTime.hour().minute()))
        return mapping.x(tick) + 3 + width <= mapping.plot.maxX
    }
}

/// One line of a multi-line chart: its points in time order, split into
/// runs that are never joined.
struct ChartLine: Identifiable, Equatable {
    let id: String
    let color: Color
    var lineWidth: CGFloat = 2
    var monotone = true
    let runs: [[(date: Date, value: Double)]]

    static func == (lhs: ChartLine, rhs: ChartLine) -> Bool {
        lhs.id == rhs.id && lhs.color == rhs.color && lhs.lineWidth == rhs.lineWidth && lhs.monotone == rhs.monotone
            && lhs.runs.count == rhs.runs.count
            && zip(lhs.runs, rhs.runs).allSatisfy { left, right in
                left.count == right.count && zip(left, right).allSatisfy { $0.date == $1.date && $0.value == $1.value }
            }
    }

    func path(in mapping: PlotMapping) -> Path {
        var path = Path()
        for run in runs {
            let points = run.map { mapping.point($0.date, $0.value) }
            if monotone {
                MonotoneCurve.add(points, to: &path)
            } else if let first = points.first {
                path.move(to: first)
                for point in points.dropFirst() {
                    path.addLine(to: point)
                }
            }
        }
        return path
    }
}

/// The legend under a multi-line chart: a dot and a name per line.
struct ChartLegend: View {
    let entries: [(name: String, color: Color)]

    var body: some View {
        HStack(spacing: Spacing.group) {
            ForEach(entries, id: \.name) { entry in
                HStack(spacing: Spacing.tight) {
                    Circle()
                        .fill(entry.color)
                        .frame(width: 7, height: 7)
                    Text(entry.name)
                        .font(AppFont.caption)
                        .foregroundStyle(AppColor.textSecondary)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
