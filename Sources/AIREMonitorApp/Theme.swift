import HPCCore
import AppKit
import SwiftUI

// The app's shared surfaces and marks, built from the tokens in
// DesignTokens.swift.

/// The plain window background behind every page and sheet.
struct DashboardBackdrop: View {
    var body: some View {
        AppColor.windowBackground
    }
}

// MARK: - Group surface

private struct InsideGroupKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// True inside a group: a group within it draws no chrome of its own.
    var isInsideGroup: Bool {
        get { self[InsideGroupKey.self] }
        set { self[InsideGroupKey.self] = newValue }
    }
}

/// The one container style, a "group": a plain fill (`AppColor.groupFill`)
/// at radius 10, and no stroke (a hairline with Increase Contrast),
/// gradient, shadow, tint or hover scale. A
/// group inside a group draws nothing but its padding, so a card never
/// shows inside a card: the inner one reads as part of the outer one,
/// separated by spacing and dividers. Hover on an interactive group adds
/// primary at 5 %, nothing else, nested or not.
struct GroupSurface: ViewModifier {
    let padding: CGFloat
    let isInteractive: Bool

    @Environment(\.isInsideGroup) private var isInsideGroup
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var isHovered = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Radius.group, style: .continuous)
        content
            .padding(padding)
            .environment(\.isInsideGroup, true)
            .background {
                if !isInsideGroup {
                    shape.fill(AppColor.groupFill)
                }
                if isInteractive, isHovered {
                    shape.fill(AppColor.hoverFill)
                }
            }
            .overlay {
                // Increase Contrast: a hairline in the separator colour.
                if ContrastRule.groupDrawsOutline(contrast: contrast, isInsideGroup: isInsideGroup) {
                    shape.strokeBorder(AppColor.hairline, lineWidth: 1)
                }
            }
            .contentShape(shape)
            .onHover { hovering in
                guard isInteractive else { return }
                isHovered = hovering
            }
    }
}

extension View {
    /// Puts the view in a group (`GroupSurface`) with `padding` inside.
    func groupSurface(padding: CGFloat = Spacing.group, isInteractive: Bool = false) -> some View {
        modifier(GroupSurface(padding: padding, isInteractive: isInteractive))
    }

    /// The root of a sheet or popover: a plain page again, whatever group
    /// presented it, so the sheet's own groups draw their fill.
    func pageRoot() -> some View {
        environment(\.isInsideGroup, false)
    }
}

// MARK: - Chips and states

/// A chip: secondary text on the group fill, radius 6, no outline. A
/// selected chip takes the neutral selection fill; hover adds primary at
/// 5 %. Only a value that is a status is coloured, by the chip's content.
struct ChipSurface: ViewModifier {
    var horizontalPadding: CGFloat
    var verticalPadding: CGFloat
    var isSelected = false
    var isHovered = false

    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
        content
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .background {
                shape.fill(isSelected ? AppColor.selectionFill : AppColor.groupFill)
                if isHovered {
                    shape.fill(AppColor.hoverFill)
                }
            }
            .contentShape(shape)
    }
}

extension View {
    /// A neutral chip (`ChipSurface`).
    func chipSurface(
        horizontal: CGFloat = Spacing.item,
        vertical: CGFloat = Spacing.tight,
        isSelected: Bool = false,
        isHovered: Bool = false
    ) -> some View {
        modifier(ChipSurface(horizontalPadding: horizontal, verticalPadding: vertical, isSelected: isSelected, isHovered: isHovered))
    }
}

/// A state as a 6 pt dot and its name in the status colour: the one shape
/// of every state pill (job and node states, a partition's health, a
/// cluster's connection). No capsule, fill or outline.
struct StatusDotLabel: View {
    let text: String
    let color: Color
    /// A glyph after the dot (a node flag), in the same colour.
    var glyph: String?
    /// A spinner in place of the dot while the state is in progress.
    var showsProgress = false

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: Spacing.tight) {
            if showsProgress {
                ProgressView()
                    .controlSize(.mini)
            } else {
                Circle()
                    .fill(color)
                    .frame(width: 6, height: 6)
            }
            if let glyph {
                Image(systemName: glyph)
                    .foregroundStyle(color)
                    .accessibilityHidden(true)
            }
            Text(text)
                .foregroundStyle(color.legibleText(in: colorScheme))
        }
        .font(AppFont.caption)
        .lineLimit(1)
        .fixedSize()
    }
}

struct AppLogoMark: View {
    var cornerRadius: CGFloat = Radius.group

    @Environment(\.colorScheme) private var colorScheme

    /// Loaded once; body no longer performs disk I/O on every render. The
    /// build scripts bundle only the cluster-neutral emblem (and rebuild the
    /// bundle from scratch each time), so there is no older artwork to fall
    /// back to.
    @MainActor private static let cachedLogo: NSImage? = {
        if let url = Bundle.main.url(forResource: "LeedsHPCMark", withExtension: "png"),
           let image = NSImage(contentsOf: url) {
            return image
        }
        // Fallback that does not depend on the current working directory.
        let environment = ProcessInfo.processInfo.environment
        for key in ["HPC_PROJECT_ROOT", "AIRE_PROJECT_ROOT"] {
            if let root = environment[key],
               let image = NSImage(contentsOfFile: "\(root)/assets/LeedsHPCMark.png") {
                return image
            }
        }
        return nil
    }()

    var body: some View {
        Group {
            if let image = Self.cachedLogo {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "server.rack")
                    .font(AppSymbol.placeholder)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(AppColor.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(AppColor.groupFill)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius)
                .stroke(AppColor.hairline, lineWidth: 1)
        )
        .accessibilityLabel("Leeds HPC Monitor logo")
    }
}

// MARK: - Status tones

extension StatusTone {
    /// Status colours, distinct from identity colours (cluster accents,
    /// storage kinds, GPU/CPU), which never encode health.
    var color: Color {
        switch self {
        case .normal: return .green
        case .warning: return .orange
        case .critical: return .red
        case .unavailable: return .gray
        }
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
    var idleTint: Color {
        idleTone.color
    }
}
