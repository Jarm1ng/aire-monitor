import AppKit
import HPCCore
import SwiftUI

// The status shapes and colours both the app and the desktop widget draw.

/// The 6 pt state dot. Hollow for a state that is only ordinary waiting
/// (a queued job): the ring tells it from a filled dot without its colour.
public struct StatusDot: View {
    public let color: Color
    public var isHollow = false

    public init(color: Color, isHollow: Bool = false) {
        self.color = color
        self.isHollow = isHollow
    }

    public var body: some View {
        Group {
            if isHollow {
                Circle()
                    .strokeBorder(color, lineWidth: 1.5)
            } else {
                Circle()
                    .fill(color)
            }
        }
        .frame(width: 6, height: 6)
        .accessibilityHidden(true)
    }
}

/// A state as a 6 pt dot and its name in the status colour: the one shape
/// of every state pill (job and node states, a partition's health, a
/// cluster's connection). No capsule, fill or outline.
public struct StatusDotLabel: View {
    public let text: String
    public let color: Color
    /// A ring instead of a dot (`StatusDot.isHollow`).
    public var isHollow = false
    /// A glyph after the dot (a node flag), in the same colour.
    public var glyph: String?
    /// A spinner in place of the dot while the state is in progress.
    public var showsProgress = false
    /// The word's colour when it should not take the tone (a word that
    /// only repeats its section's header); nil draws it in the tone.
    public var textColor: Color?

    public init(text: String, color: Color, isHollow: Bool = false, glyph: String? = nil, showsProgress: Bool = false, textColor: Color? = nil) {
        self.text = text
        self.color = color
        self.isHollow = isHollow
        self.glyph = glyph
        self.showsProgress = showsProgress
        self.textColor = textColor
    }

    @Environment(\.colorScheme) private var colorScheme

    public var body: some View {
        HStack(spacing: Spacing.tight) {
            if showsProgress {
                ProgressView()
                    .controlSize(.mini)
            } else {
                StatusDot(color: color, isHollow: isHollow)
            }
            if let glyph {
                Image(systemName: glyph)
                    .foregroundStyle(color)
                    .accessibilityHidden(true)
            }
            Text(text)
                .foregroundStyle(textColor ?? color.legibleText(in: colorScheme))
        }
        .font(AppFont.caption)
        .lineLimit(1)
        .fixedSize()
    }
}

// MARK: - Legible tones

/// Text in a tone, made legible for the scheme (`Color.legibleText(in:)`):
/// the plain system orange or grey reads at about 2:1 on a light surface.
public struct LegibleForeground: ViewModifier {
    let color: Color
    @Environment(\.colorScheme) private var colorScheme

    public func body(content: Content) -> some View {
        content.foregroundStyle(color.legibleText(in: colorScheme))
    }
}

extension View {
    /// `color` as the text colour, darkened or lightened to 4.5:1.
    public func legibleForeground(_ color: Color) -> some View {
        modifier(LegibleForeground(color: color))
    }
}

// MARK: - Status tones

extension StatusTone {
    /// Status colours, distinct from identity colours (cluster accents,
    /// storage kinds, GPU/CPU), which never encode health.
    public var color: Color {
        switch self {
        case .normal: return .green
        case .warning: return .orange
        case .critical: return .red
        case .unavailable: return .gray
        }
    }

    /// A meter's fill in this tone: the in-use colour while fine, then the
    /// warning and critical fills (deeper than the text tones in light
    /// mode, so the bar reads at 3:1 on its surface).
    public var meterColor: Color {
        switch self {
        case .normal: return AppColor.inUse
        case .warning: return AppColor.warningFill
        case .critical: return AppColor.criticalFill
        case .unavailable: return AppColor.unavailable
        }
    }

    /// A storage meter's fill (space and files, and the space's history
    /// line): the in-use colour while the space is fine, the warning and
    /// critical tones from their thresholds. Never green: green means idle
    /// on Capacity, so a green "74 % used" bar read backwards.
    public var storageMeterColor: Color {
        meterColor
    }
}

// MARK: - GPU pools

/// How a pool's idle-GPU count is coloured on the overview tile, the
/// cluster header chip and the menu bar row.
extension GPUPool {
    /// Colour of the idle count: HPCCore's `idleTone`, the one rule every
    /// surface shares — green with idle GPUs, orange (never red) when the
    /// pool is known to be full, grey when nothing can start there (every
    /// node out of service) or while `idleIsUnknown`.
    public var idleTint: Color {
        idleTone.color
    }
}
