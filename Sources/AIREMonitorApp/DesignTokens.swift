import AppKit
import HPCCore
import SwiftUI

// The design tokens: every spacing, corner radius, type style, colour role,
// opacity level and meter size a view uses comes from here, so the screens
// share one visual language. A view names a token, never a number; the
// source scan in DesignTokenTests fails when a view file brings back a raw
// font size, corner radius, off-scale spacing or opacity level.

// MARK: - Spacing

/// The spacing scale: 2, 4, 6, 8, 12, 16, 24 and 32 pt, plus the 20 pt page
/// margin. Stack spacings and paddings use these and nothing else (0 aside).
enum Spacing {
    /// 2 pt: between the segments of a meter, between a figure and its
    /// unit, and between lines that read as one label.
    static let hairline: CGFloat = 2
    /// 4 pt: a title and the line under it; the inset of a chip or a pill.
    static let tight: CGFloat = 4
    /// 6 pt: an icon and its label.
    static let iconToLabel: CGFloat = 6
    /// 8 pt: between items in a row or a list; the inset of a compact row.
    static let item: CGFloat = 8
    /// 12 pt: the padding inside a group; groups side by side.
    static let group: CGFloat = 12
    /// 16 pt: the padding inside a large group (a cluster card, a hero, a
    /// sheet); the gap between the blocks of a page.
    static let groupLarge: CGFloat = 16
    /// 24 pt: between the sections of a page or a hero.
    static let section: CGFloat = 24
    /// 32 pt: around an empty state.
    static let spacious: CGFloat = 32
    /// 20 pt: the page margin, the one value off the scale.
    static let pageMargin: CGFloat = 20

    /// Every value a view may use (the scale, the page margin and zero).
    static let allowed: Set<CGFloat> = [0, hairline, tight, iconToLabel, item, group, groupLarge, section, spacious, pageMargin]
}

// MARK: - Corner radius

/// Three radii; meters are capsules.
enum Radius {
    /// 3 pt: heat-map cells, legend swatches and other marks that encode data.
    static let cell: CGFloat = 3
    /// 6 pt: controls, chips, rows and tiles inside a group.
    static let control: CGFloat = 6
    /// 10 pt: a group (`groupSurface`).
    static let group: CGFloat = 10
}

// MARK: - Type ramp

/// The type ramp: the system font at seven steps, weights regular, medium
/// and semibold only. Nothing is under 11 pt except chart axis ticks. A
/// number that changes on refresh adds `.monospacedDigit()` so it does not
/// jitter; `figure` already has it.
enum AppFont {
    /// 22 pt semibold, monospaced digits: a headline figure. Also the one
    /// title of the connect hero.
    static let figure = Font.system(size: 22, weight: .semibold).monospacedDigit()
    /// 15 pt semibold: the title of a page, a section or a group, and a
    /// figure inside a tile.
    static let sectionTitle = Font.system(size: 15, weight: .semibold)
    /// 13 pt regular: body text.
    static let body = Font.system(size: 13)
    /// 13 pt medium: text that leads a row: a job, node or cluster name, a
    /// row's title, a label that must stand out from the body.
    static let bodyEmphasised = Font.system(size: 13, weight: .medium)
    /// 12 pt regular: supporting text, drawn in the secondary colour.
    static let supporting = Font.system(size: 12)
    /// 11 pt regular: captions, labels and chips, drawn in the secondary
    /// colour (a status value takes its status colour).
    static let caption = Font.system(size: 11)
    /// 12 pt monospaced: identifiers: job ids, node names, hosts, paths and
    /// raw command output.
    static let identifier = Font.system(size: 12, design: .monospaced)
    /// 10 pt: chart axis ticks, the only text under 11 pt.
    static let axisTick = Font.system(size: 10)

    /// The sizes of the ramp, for tests.
    static let rampSizes: [CGFloat] = [22, 15, 13, 12, 11, 10]
}

/// Sizes of SF Symbols drawn as pictures rather than beside text (a symbol
/// beside text takes the text's font).
enum AppSymbol {
    /// 32 pt: the symbol of an empty state.
    static let emptyState = Font.system(size: 32, weight: .regular)
    /// 22 pt: the symbol of a placeholder inside a group, and of an icon
    /// tile.
    static let placeholder = Font.system(size: 22, weight: .regular)
}

// MARK: - Opacity levels

/// Named opacity levels; a view uses these instead of a literal (`0` and `1`,
/// to hide and show, aside).
enum Opacity {
    /// 0.04: the group fill in light mode.
    static let groupFill: Double = 0.04
    /// 0.05: the hover fill on an interactive row or card.
    static let hover: Double = 0.05
    /// 0.06: the group fill in dark mode (and in light mode with Increase
    /// Contrast).
    static let groupFillStrong: Double = 0.06
    /// 0.08: a meter's track (and the dark group fill with Increase
    /// Contrast).
    static let track: Double = 0.08
    /// 0.12: the neutral selection fill (a selected tab or row); a meter's
    /// track with Increase Contrast.
    static let selection: Double = 0.12
    /// 0.16: the selection fill with Increase Contrast; the outline of a
    /// mark whose value is unknown.
    static let selectionStrong: Double = 0.16
    /// 0.45: a partly used share (a paler in-use); the line of a hatch.
    static let partial: Double = 0.45
    /// 0.6: content shown dimmed: cached, switched off or not yet known.
    static let dimmed: Double = 0.6
    /// 0.85: a solid data colour that still lets the track through a little
    /// (heat-map cells, GPU slots).
    static let solid: Double = 0.85

    /// Every level, for tests.
    static let levels: [Double] = [groupFill, hover, groupFillStrong, track, selection, selectionStrong, partial, dimmed, solid]
}

// MARK: - Colour roles

/// What a colour means. Colour encodes status, capacity and "yours" only;
/// a surface is never tinted by its topic, and a cluster's identity colour
/// appears only in its avatar (`ClusterBadge`).
enum AppColor {
    // Text
    /// Primary text.
    static let textPrimary = Color.primary
    /// Secondary text: supporting lines and captions.
    static let textSecondary = Color.secondary
    /// Tertiary text: separators between crumbs, hints.
    static let textTertiary = Color(nsColor: .tertiaryLabelColor)

    // Capacity
    /// The allocated share of any capacity meter, GPU and CPU alike.
    static let inUse = Color.cyan
    /// A partly used share: a mixed node, a GPU node with a slot still free.
    static let partlyInUse = inUse.opacity(Opacity.partial)
    /// The free share a new job could use.
    static let idle = Color.green
    /// Idle GPUs on nodes whose CPUs are all taken: idle-looking but
    /// unusable, so grey rather than green.
    static let stranded = Color.gray.opacity(Opacity.dimmed)
    /// Capacity that accepts no work: grey, with the hatch where it is a
    /// mark of its own (`HatchMark`, `DiagonalStripes`). Never red.
    static let unavailable = Color.gray
    /// A share whose state is not reported.
    static let unknown = Color.primary.opacity(Opacity.selection)

    // Yours
    /// Your job on a node, your rows: the system accent colour.
    static let yours = Color.accentColor

    // Surfaces
    /// A meter's empty track.
    static let track = Color.primary.opacity(Opacity.track)
    /// The hover fill on an interactive row or card.
    static let hoverFill = Color.primary.opacity(Opacity.hover)
    /// A selected tab or row: neutral, never the cluster's colour.
    static let selectionFill = Color.primary.opacity(Opacity.selection)
    /// A hairline (dividers, and the outline of a group with Increase
    /// Contrast).
    static let hairline = Color(nsColor: .separatorColor)
    /// The plain window background behind every page.
    static let windowBackground = Color(nsColor: .windowBackgroundColor)
    /// An opaque fill standing in for a material (Reduce Transparency).
    static let opaqueBackground = Color(nsColor: .controlBackgroundColor)

    /// The fill of a group (`groupSurface`).
    static func groupFill(in scheme: ColorScheme) -> Color {
        Color.primary.opacity(scheme == .dark ? Opacity.groupFillStrong : Opacity.groupFill)
    }
}

// MARK: - Meters

/// Meter sizes. Meters are capsules on a `AppColor.track` track, with
/// `Spacing.hairline` between segments.
enum MeterSize {
    /// 6 pt: a meter that is the figure's main mark.
    static let primary: CGFloat = 6
    /// 4 pt: a meter inside a row.
    static let row: CGFloat = 4
}
