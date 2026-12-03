import AppKit
import HPCCore
import SwiftUI

// The meters every surface draws: segmented (GPU pools), capsule (a share),
// and the hatch that marks what accepts no work. Shared by the app and the
// desktop widget.

// MARK: - Meters

public struct MeterSegment: Identifiable {
    public let id: String
    public let value: Int
    public let color: Color
    /// Drawn with the hatch (`DiagonalStripes`): a share that accepts no
    /// work. Grey alone could pass for "stranded" or "unknown".
    public var isHatched = false

    public init(id: String, value: Int, color: Color, isHatched: Bool = false) {
        self.id = id
        self.value = value
        self.color = color
        self.isHatched = isHatched
    }

    /// A share that accepts no work: grey with the hatch, on every meter.
    public static func unavailable(id: String = "Unavailable", value: Int, color: Color = AppColor.unavailable) -> MeterSegment {
        MeterSegment(id: id, value: value, color: color, isHatched: true)
    }
}

/// A share of a whole, split into segments: capsules on the track, with
/// `Spacing.hairline` between segments.
public struct SegmentedMeter: View {
    public let segments: [MeterSegment]
    public var height: CGFloat = MeterSize.primary
    /// What VoiceOver calls the meter, and its value ("75 of 84 allocated,
    /// 9 unavailable, 0 idle"); by default each segment's count by name.
    public var spokenLabel: String
    public var spokenValue: String?

    public init(segments: [MeterSegment], height: CGFloat = MeterSize.primary, spokenLabel: String = "Distribution", spokenValue: String? = nil) {
        self.segments = segments
        self.height = height
        self.spokenLabel = spokenLabel
        self.spokenValue = spokenValue
    }

    private var total: Int {
        segments.reduce(0) { $0 + max($1.value, 0) }
    }

    private var visibleSegments: [MeterSegment] {
        segments.filter { $0.value > 0 }
    }

    public var body: some View {
        GeometryReader { proxy in
            let visible = visibleSegments
            if total == 0 || visible.isEmpty {
                Capsule()
                    .fill(AppColor.track)
            } else {
                let widths = segmentWidths(for: visible, in: proxy.size.width)
                HStack(spacing: SegmentedMeter.segmentSpacing) {
                    ForEach(Array(zip(visible, widths)), id: \.0.id) { segment, width in
                        Capsule()
                            .fill(segment.color)
                            .overlay {
                                if segment.isHatched {
                                    DiagonalStripes()
                                        .stroke(Color.primary.opacity(Opacity.partial), lineWidth: 1)
                                        .clipShape(Capsule())
                                }
                            }
                            .frame(width: width)
                            .transition(AppMotion.appear)
                    }
                }
                .clipShape(Capsule())
            }
        }
        .frame(height: height)
        // Eases inside a state change, still on a refresh (`MeterMotion`).
        .modifier(MeterMotion())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenLabel)
        .accessibilityValue(
            spokenValue ?? visibleSegments
                .map { "\($0.value) \($0.id.lowercased())" }
                .joined(separator: ", ")
        )
    }

    private static let segmentSpacing: CGFloat = Spacing.hairline

    /// Distributes the width proportionally, honoring inter-segment spacing so the
    /// bar never overflows its container; tiny segments keep a visible minimum and
    /// everything is rescaled when minimums push the sum past the available width.
    private func segmentWidths(for visible: [MeterSegment], in totalWidth: CGFloat) -> [CGFloat] {
        let count = CGFloat(visible.count)
        let available = max(totalWidth - SegmentedMeter.segmentSpacing * (count - 1), 0)
        let sum = CGFloat(visible.reduce(0) { $0 + $1.value })
        guard sum > 0, available > 0 else {
            return visible.map { _ in 0 }
        }
        let minimum = min(4, available / count)
        var widths = visible.map { max(available * CGFloat($0.value) / sum, minimum) }
        let widthSum = widths.reduce(0, +)
        if widthSum > available {
            widths = widths.map { $0 * available / widthSum }
        }
        return widths
    }
}

/// A single share: a capsule on the track, the share in `color`. An
/// unknown fraction shows only the track, never an empty "0 %".
public struct CapsuleMeter: View {
    public let fraction: Double?
    public let color: Color
    public var height: CGFloat = MeterSize.primary
    /// When set, the meter is an accessibility element with this label and
    /// its share in percent; otherwise it is hidden, and the figure beside
    /// it speaks for it.
    public var accessibilityLabel: String?

    public init(fraction: Double?, color: Color, height: CGFloat = MeterSize.primary, accessibilityLabel: String? = nil) {
        self.fraction = fraction
        self.color = color
        self.height = height
        self.accessibilityLabel = accessibilityLabel
    }

    public var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(AppColor.track)
                if let fraction {
                    Capsule()
                        .fill(color)
                        .frame(width: max(proxy.size.width * min(max(fraction, 0), 1), fraction > 0 ? height : 0))
                }
            }
        }
        .frame(height: height)
        .modifier(MeterMotion())
        .accessibilityElement(children: .ignore)
        .accessibilityHidden(accessibilityLabel == nil)
        .accessibilityLabel(accessibilityLabel ?? "")
        .accessibilityValue(fraction.map { "\(Int(($0 * 100).rounded())) percent" } ?? "unknown")
    }
}

// MARK: - Unavailable marks

/// One diagonal line across the middle of a mark: the "unavailable" cue on
/// a heat-map cell, a legend swatch or a GPU slot. Drawn, not set in a
/// font, so it scales with the mark.
public struct HatchMark: Shape {
    public init() {}

    public func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height) * 0.5
        var path = Path()
        path.move(to: CGPoint(x: rect.midX - side / 2, y: rect.midY + side / 2))
        path.addLine(to: CGPoint(x: rect.midX + side / 2, y: rect.midY - side / 2))
        return path
    }
}

/// Half a disc: the "partly used" mark beside a cell's colour.
public struct HalfDisc: Shape {
    public init() {}

    public func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        var path = Path()
        path.move(to: center)
        path.addArc(center: center, radius: min(rect.width, rect.height) / 2, startAngle: .degrees(90), endAngle: .degrees(270), clockwise: false)
        path.closeSubpath()
        return path
    }
}

/// Diagonal hatching for "unavailable" GPUs: a cue that does not depend on
/// telling two greys apart.
public struct DiagonalStripes: Shape {
    public var spacing: CGFloat = 4

    public init(spacing: CGFloat = 4) {
        self.spacing = spacing
    }

    public func path(in rect: CGRect) -> Path {
        var path = Path()
        var x = rect.minX - rect.height
        while x < rect.maxX {
            path.move(to: CGPoint(x: x, y: rect.maxY))
            path.addLine(to: CGPoint(x: x + rect.height, y: rect.minY))
            x += spacing
        }
        return path
    }
}

// MARK: - Meters

/// One pool's GPUs split into idle (startable), in use, stranded,
/// unavailable and unknown, in the shared capacity colours. Shared by the
/// overview tiles and the menu bar's GPU rows, so a pool looks the same on
/// both.
public struct GPUPoolMeter: View {
    public let pool: GPUPool
    public var height: CGFloat = MeterSize.primary

    public init(pool: GPUPool, height: CGFloat = MeterSize.primary) {
        self.pool = pool
        self.height = height
    }

    nonisolated public static func segments(_ pool: GPUPool) -> [MeterSegment] {
        [
            MeterSegment(id: "Idle", value: pool.idle, color: AppColor.idle),
            MeterSegment(id: "In use", value: pool.allocated, color: AppColor.inUse),
            MeterSegment(id: "Stranded", value: pool.stranded, color: AppColor.stranded),
            .unavailable(value: pool.unavailable),
            MeterSegment(id: "Unknown", value: pool.unknown, color: AppColor.unknown)
        ]
    }

    public var body: some View {
        SegmentedMeter(segments: Self.segments(pool), height: height, spokenLabel: "\(pool.label) GPUs", spokenValue: pool.meterSpokenValue)
    }
}
