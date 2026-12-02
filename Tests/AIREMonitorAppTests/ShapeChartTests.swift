import Foundation
import HPCCore
import SwiftUI
import Testing
@testable import AIREMonitorApp

@MainActor
@Suite("Charts drawn with shapes")
struct ShapeChartTests {
    private static let london = TimeZone(identifier: "Europe/London")!

    private static func time(_ text: String) -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = london
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.date(from: text)!
    }

    /// The cubic from `from` to `to` with the curve's tangents, at `t`.
    private static func bezier(_ from: CGPoint, _ to: CGPoint, _ t0: CGFloat, _ t1: CGFloat, at t: CGFloat) -> CGPoint {
        let third = (to.x - from.x) / 3
        let c1 = CGPoint(x: from.x + third, y: from.y + third * t0)
        let c2 = CGPoint(x: to.x - third, y: to.y - third * t1)
        let u = 1 - t
        return CGPoint(
            x: u * u * u * from.x + 3 * u * u * t * c1.x + 3 * u * t * t * c2.x + t * t * t * to.x,
            y: u * u * u * from.y + 3 * u * u * t * c1.y + 3 * u * t * t * c2.y + t * t * t * to.y
        )
    }

    @Test("The monotone curve never overshoots: flat at a turn, within each stretch's range")
    func monotoneCurve() {
        let points = [CGPoint(x: 0, y: 10), CGPoint(x: 10, y: 40), CGPoint(x: 20, y: 42), CGPoint(x: 30, y: 5), CGPoint(x: 40, y: 5), CGPoint(x: 55, y: 30)]
        let tangents = MonotoneCurve.tangents(points)
        #expect(tangents.count == points.count)
        #expect(tangents[2] == 0, "a peak gets a flat tangent")
        #expect(tangents[3] == 0 && tangents[4] == 0, "so does a flat stretch's end")
        for index in 0..<(points.count - 1) {
            let low = min(points[index].y, points[index + 1].y)
            let high = max(points[index].y, points[index + 1].y)
            for step in 0...20 {
                let y = Self.bezier(points[index], points[index + 1], tangents[index], tangents[index + 1], at: CGFloat(step) / 20).y
                #expect(y >= low - 1e-9 && y <= high + 1e-9, "stretch \(index) leaves its range at \(step)")
            }
        }
        // Two points: a straight line, the same slope at both ends.
        #expect(MonotoneCurve.tangents([CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 5)]) == [0.5, 0.5])
        var path = Path()
        MonotoneCurve.add([CGPoint(x: 3, y: 4)], to: &path)
        #expect(path.boundingRect.width == 0, "one point draws no line")
    }

    @Test("Value ticks fall on 1, 2 or 5 times a power of ten")
    func valueTicks() {
        #expect(AxisTicks.values(in: 0...100, desiredCount: 3) == [0, 50, 100])
        #expect(AxisTicks.values(in: 0...42.55, desiredCount: 3) == [0, 20, 40])
        #expect(AxisTicks.values(in: 0...1, desiredCount: 3) == [0, 0.5, 1])
        #expect(AxisTicks.values(in: 0...1150, desiredCount: 3) == [0, 500, 1000])
        #expect(AxisTicks.values(in: 0...0, desiredCount: 3) == [0])
        // As Swift Charts chose: the count nearest three, the more on a tie.
        #expect(AxisTicks.values(in: 0...34.5, desiredCount: 3) == [0, 10, 20, 30])
        #expect(AxisTicks.values(in: 0...3.45, desiredCount: 3) == [0, 1, 2, 3])
        let halves = AxisTicks.values(in: 0...1, desiredCount: 3)
        #expect(halves.map { AxisTicks.label($0, among: halves) } == ["0", "0.5", "1.0"])
        let thousands = AxisTicks.values(in: 0...1150, desiredCount: 3)
        #expect(thousands.map { AxisTicks.label($0, among: thousands) } == ["0", "500", 1000.0.formatted(.number.precision(.fractionLength(0)))])
    }

    @Test("A count's axis shows whole numbers only")
    func wholeNumberTicks() {
        // An empty or one-job chart: 0 and 1, never 0, 0.5 and 1.0.
        #expect(AxisTicks.values(in: 0...1, desiredCount: 3, wholeNumbers: true) == [0, 1])
        #expect(AxisTicks.values(in: 0...1.15, desiredCount: 3, wholeNumbers: true) == [0, 1])
        #expect(AxisTicks.values(in: 0...2.3, desiredCount: 3, wholeNumbers: true) == [0, 1, 2])
        #expect(AxisTicks.values(in: 0...4.6, desiredCount: 3, wholeNumbers: true) == [0, 2, 4])
        // Larger counts tick as before.
        #expect(AxisTicks.values(in: 0...34.5, desiredCount: 3, wholeNumbers: true) == [0, 10, 20, 30])
        #expect(AxisTicks.values(in: 0...0, desiredCount: 3, wholeNumbers: true) == [0])
        let ones = AxisTicks.values(in: 0...1.15, desiredCount: 3, wholeNumbers: true)
        #expect(ones.map { AxisTicks.label($0, among: ones) } == ["0", "1"])
        // The readout of a count is a whole number too.
        #expect(trendValueText(3, isPercentage: false) == "3")
    }

    @Test("Time ticks are round local clock times, about as many as asked for")
    func timeTicks() {
        let hour = AxisTicks.dates(from: Self.time("2026-10-13 10:07"), to: Self.time("2026-10-13 11:07"), desiredCount: 4, timeZone: Self.london)
        #expect(hour == ["10:15", "10:30", "10:45", "11:00"].map { Self.time("2026-10-13 \($0)") })
        let day = AxisTicks.dates(from: Self.time("2026-10-13 10:07"), to: Self.time("2026-10-14 10:07"), desiredCount: 4, timeZone: Self.london)
        #expect(day == [Self.time("2026-10-13 12:00"), Self.time("2026-10-13 18:00"), Self.time("2026-10-14 00:00"), Self.time("2026-10-14 06:00")])
        let compact = AxisTicks.dates(from: Self.time("2026-10-13 10:07"), to: Self.time("2026-10-13 16:07"), desiredCount: 3, timeZone: Self.london)
        #expect(compact == [Self.time("2026-10-13 12:00"), Self.time("2026-10-13 14:00"), Self.time("2026-10-13 16:00")])
        #expect(AxisTicks.dates(from: Self.time("2026-10-13 10:07"), to: Self.time("2026-10-13 10:07"), desiredCount: 4).isEmpty)
    }

    @Test("Times and values map onto the plot and back")
    func mapping() {
        let start = Self.time("2026-10-13 10:00")
        let end = Self.time("2026-10-13 11:00")
        let mapping = PlotMapping(plot: CGRect(x: 0, y: 6, width: 300, height: 100), start: start, end: end, values: 0...50)
        #expect(mapping.x(start) == 0 && mapping.x(end) == 300)
        #expect(mapping.y(0) == 106 && mapping.y(50) == 6 && mapping.y(25) == 56)
        #expect(mapping.date(atX: 150) == Self.time("2026-10-13 10:30"))
        let plot = ChartLabelMetrics.plot(in: CGSize(width: 300, height: 128), trailing: 20, timeLabels: true)
        #expect(plot.maxX == 300 - 20 - ChartLabelMetrics.spacing)
        #expect(plot.minY >= 0 && plot.maxY < 128 - ChartLabelMetrics.lineHeight)
    }

    @Test("Usage lines join the samples that have each figure")
    func usageLines() {
        let start = Self.time("2026-10-13 10:00")
        func point(_ minute: Int, gpu: Double?, cpu: Double?) -> JobUsagePoint {
            JobUsagePoint(date: start.addingTimeInterval(TimeInterval(minute * 60)), gpuUtilization: gpu, gpuMemoryFraction: gpu.map { $0 / 200 }, cpuFraction: cpu, memoryFraction: 0.25)
        }
        let series = [point(0, gpu: 80, cpu: 0.5), point(1, gpu: nil, cpu: 0.4), point(2, gpu: 60, cpu: nil)]
        let detail = JobUsageTrend(series: series).lines
        #expect(detail.map(\.id) == ["GPU utilisation", "GPU memory", "CPU", "Memory"])
        #expect(detail[0].runs.first?.map(\.value) == [80, 60])
        #expect(detail[0].runs.first?.map(\.date) == [series[0].date, series[2].date])
        #expect(detail[2].runs.first?.map(\.value) == [50, 40])
        #expect(detail[3].runs.first?.map(\.value) == [25, 25, 25])
        #expect(detail.allSatisfy { !$0.monotone })
    }
}
