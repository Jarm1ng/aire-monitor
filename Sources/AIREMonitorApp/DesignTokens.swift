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
    /// 4 pt: a title and the line under it; the vertical inset of a chip.
    static let tight: CGFloat = 4
    /// 6 pt: an icon and its label; the vertical inset of a compact row,
    /// tab or chip.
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
    static let axisTick = Font.system(size: axisTickSize)
    /// The size of `axisTick`, for measuring tick labels with AppKit.
    static let axisTickSize: CGFloat = 10

    /// The sizes of the ramp, for tests.
    static let rampSizes: [CGFloat] = [22, 15, 13, 12, 11, 10]
}

/// Sizes of SF Symbols drawn as pictures rather than beside text (a symbol
/// beside text takes the text's font).
enum AppSymbol {
    /// 32 pt: the symbol of an empty state.
    static let emptyState = Font.system(size: 32, weight: .regular)
    /// 22 pt: the symbol of a placeholder inside a group, of a page header
    /// and of a sheet's header.
    static let placeholder = Font.system(size: 22, weight: .regular)
    /// 11 pt semibold: the glyph of a small borderless control (close,
    /// dismiss, a crumb's chevron), drawn at `.imageScale(.small)`.
    static let control = Font.system(size: 11, weight: .semibold)
}

// MARK: - Opacity levels

/// Named opacity levels; a view uses these instead of a literal (`0` and `1`,
/// to hide and show, aside).
enum Opacity {
    /// 0.04: the group fill in light mode.
    static let groupFill: Double = 0.04
    /// 0.05: the hover fill on an interactive row or card; a chart's faint
    /// time grid.
    static let hover: Double = 0.05
    /// 0.06: the group fill in dark mode (and in light mode with Increase
    /// Contrast); a chart's value grid; the disc behind a placeholder's
    /// symbol.
    static let groupFillStrong: Double = 0.06
    /// 0.08: a meter's track and a data mark's outline (and the dark group
    /// fill with Increase Contrast).
    static let track: Double = 0.08
    /// 0.12: the neutral selection fill (a selected tab or row), the drop
    /// target's fill, a legend swatch's outline; a meter's track with
    /// Increase Contrast.
    static let selection: Double = 0.12
    /// 0.16: the selection fill with Increase Contrast; the top of a
    /// trend's area, the job chart's time grid, an unknown quota's dashed
    /// ring, the avatar's rim.
    static let selectionStrong: Double = 0.16
    /// 0.45: a partly used share (a paler in-use); the line of a hatch, a
    /// threshold or a hover rule; the outline of a mark whose value is
    /// unknown; dividers between table rows.
    static let partial: Double = 0.45
    /// 0.6: content shown dimmed: cached, switched off, pending or not yet
    /// known; "other" jobs in a meter; the drop target's outline.
    static let dimmed: Double = 0.6
    /// 0.85: a solid data colour that still lets the track through a little
    /// (heat-map cells, GPU slots, usage bars); a muted chip.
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
    /// Secondary text: supporting lines and captions. The label colour at a
    /// fixed opacity in each scheme, not the system's secondary label
    /// colour, whose strength differs between macOS versions: in light mode
    /// it measures 3.9:1 on the group fill, and in dark mode on macOS 14 and
    /// 15 (white at 55 %) 4.1:1 on the selection fill, both under the 4.5:1
    /// minimum. Black at 60 % (light) and white at 62 % (dark) read at 4.5:1
    /// or better on every fill, whatever the system draws.
    static let textSecondary = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor.white.withAlphaComponent(TextContrast.darkSecondaryAlpha)
            : NSColor.black.withAlphaComponent(TextContrast.lightSecondaryAlpha)
    })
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

    // Surfaces. Each fill is primary (black or white) at its level, one
    // step stronger with Increase Contrast (`FillRole.level`): the colour
    // resolves against the window's appearance, so every screen follows
    // the setting without asking for it.
    /// A meter's empty track.
    static let track = fill(.track)
    /// The hover fill on an interactive row or card.
    static let hoverFill = fill(.hover)
    /// A selected tab or row: neutral, never the cluster's colour.
    static let selectionFill = fill(.selection)
    /// The fill of a group (`groupSurface`) and of a chip.
    static let groupFill = fill(.group)
    /// A hairline (dividers, and the outline of a group with Increase
    /// Contrast).
    static let hairline = Color(nsColor: .separatorColor)
    /// The plain window background behind every page.
    static let windowBackground = Color(nsColor: .windowBackgroundColor)
    /// An opaque fill standing in for a material (Reduce Transparency).
    static let opaqueBackground = Color(nsColor: .controlBackgroundColor)

    /// `role`'s fill, resolved for the appearance it is drawn in.
    static func fill(_ role: FillRole) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let look = AppearanceLook(appearance)
            return NSColor(white: look.isDark ? 1 : 0, alpha: CGFloat(role.level(isDark: look.isDark, increasedContrast: look.increasedContrast)))
        })
    }
}

/// The fills of the surfaces, by role.
enum FillRole: CaseIterable {
    case group
    case hover
    case track
    case selection

    /// Primary at this opacity: the standard level, or one step stronger
    /// with Increase Contrast.
    func level(isDark: Bool, increasedContrast: Bool) -> Double {
        switch (self, increasedContrast) {
        case (.group, false): return isDark ? Opacity.groupFillStrong : Opacity.groupFill
        case (.group, true): return isDark ? Opacity.track : Opacity.groupFillStrong
        case (.hover, false): return Opacity.hover
        case (.hover, true): return Opacity.track
        case (.track, false): return Opacity.track
        case (.track, true): return Opacity.selection
        case (.selection, false): return Opacity.selection
        case (.selection, true): return Opacity.selectionStrong
        }
    }
}

/// The two settings an appearance carries for the tokens: dark or light,
/// and whether Increase Contrast is on (the system then draws windows in
/// a high-contrast appearance, which `bestMatch` reports).
struct AppearanceLook: Equatable {
    let isDark: Bool
    let increasedContrast: Bool

    static let names: [NSAppearance.Name] = [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]

    init(isDark: Bool, increasedContrast: Bool) {
        self.isDark = isDark
        self.increasedContrast = increasedContrast
    }

    init(_ appearance: NSAppearance) {
        self.init(matching: appearance.bestMatch(from: Self.names) ?? .aqua)
    }

    /// The look of the appearance `bestMatch(from: names)` chose.
    init(matching name: NSAppearance.Name) {
        isDark = name == .darkAqua || name == .accessibilityHighContrastDarkAqua
        increasedContrast = name == .accessibilityHighContrastAqua || name == .accessibilityHighContrastDarkAqua
    }
}

// MARK: - Accessibility: contrast, transparency, motion

/// Increase Contrast: groups gain a hairline in the separator colour; the
/// fills step up through `FillRole`.
enum ContrastRule {
    /// Whether a group draws the hairline: with Increase Contrast, and only
    /// for a group that draws a fill (not one inside another group).
    static func groupDrawsOutline(contrast: ColorSchemeContrast, isInsideGroup: Bool) -> Bool {
        contrast == .increased && !isInsideGroup
    }
}

/// Reduce Transparency: a material (the sidebar, a floating readout or
/// overlay) becomes an opaque fill.
enum TransparencyRule {
    enum Fill: Equatable {
        case material
        case opaque
    }

    static func backdrop(reduceTransparency: Bool) -> Fill {
        reduceTransparency ? .opaque : .material
    }
}

/// A material backdrop that turns opaque with Reduce Transparency.
struct MaterialBackground<S: Shape>: ViewModifier {
    let material: Material
    let shape: S

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        switch TransparencyRule.backdrop(reduceTransparency: reduceTransparency) {
        case .material:
            content.background(material, in: shape)
        case .opaque:
            content.background(AppColor.opaqueBackground, in: shape)
        }
    }
}

extension View {
    /// `material` behind the view, or an opaque fill with Reduce
    /// Transparency.
    func materialBackground<S: Shape>(_ material: Material, in shape: S) -> some View {
        modifier(MaterialBackground(material: material, shape: shape))
    }

    /// `material` behind the whole view, or an opaque fill with Reduce
    /// Transparency.
    func materialBackground(_ material: Material) -> some View {
        modifier(MaterialBackground(material: material, shape: Rectangle()))
    }
}

/// The app's motion. With Reduce Motion, springs become no animation (a
/// value just takes its new place), eases a short fade, and transitions
/// fade without scaling or sliding. Views and actions read `spring`,
/// `ease` and the transitions, which follow the system setting.
enum AppMotion {
    /// The spring a value settles with (a meter, a figure, a selection).
    static func spring(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.86)
    }

    /// The ease of a state change (a section appearing, a hover).
    static func ease(reduceMotion: Bool) -> Animation? {
        reduceMotion ? .easeInOut(duration: 0.12) : .easeInOut(duration: 0.22)
    }

    /// How a view enters and leaves.
    enum TransitionStyle: Equatable {
        case fade
        case scaleAndFade
        case slideAndFade
    }

    /// The style used for `requested`: a plain fade with Reduce Motion.
    static func transitionStyle(_ requested: TransitionStyle, reduceMotion: Bool) -> TransitionStyle {
        reduceMotion ? .fade : requested
    }

    /// A view appearing or leaving with a slight scale.
    static func scaleFade(scale: CGFloat, anchor: UnitPoint = .center, reduceMotion: Bool) -> AnyTransition {
        transitionStyle(.scaleAndFade, reduceMotion: reduceMotion) == .fade
            ? .opacity
            : .opacity.combined(with: .scale(scale: scale, anchor: anchor))
    }

    /// A view sliding in from an edge.
    static func slideFade(_ edge: Edge, reduceMotion: Bool) -> AnyTransition {
        transitionStyle(.slideAndFade, reduceMotion: reduceMotion) == .fade
            ? .opacity
            : .opacity.combined(with: .move(edge: edge))
    }

    /// The system's Reduce Motion setting.
    @MainActor
    static var reducesMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    @MainActor static var spring: Animation? { spring(reduceMotion: reducesMotion) }
    @MainActor static var ease: Animation? { ease(reduceMotion: reducesMotion) }
    /// Scale for a view that grows in: a meter segment, an empty state.
    @MainActor static var appear: AnyTransition { scaleFade(scale: 0.97, reduceMotion: reducesMotion) }
    /// A grid of cards growing in from its top edge.
    @MainActor static var appearFromTop: AnyTransition { scaleFade(scale: 0.98, anchor: .top, reduceMotion: reducesMotion) }
    @MainActor static func slide(_ edge: Edge) -> AnyTransition { slideFade(edge, reduceMotion: reducesMotion) }
}

// MARK: - Text contrast

/// Text reads at 4.5:1 or better (WCAG AA) against the strongest fill it
/// sits on, the selection fill over the window background, in both colour
/// schemes.
enum TextContrast {
    /// The minimum contrast ratio for text.
    static let minimum = 4.5
    /// Opacity of black used for secondary text in light mode.
    static let lightSecondaryAlpha: CGFloat = 0.6
    /// Opacity of white used for secondary text in dark mode: 4.7:1 on the
    /// selection fill over macOS 14's window background (0.594 is where it
    /// crosses 4.5:1).
    static let darkSecondaryAlpha: CGFloat = 0.62

    /// The WCAG contrast ratio of two opaque sRGB colours.
    static func ratio(_ a: NSColor, _ b: NSColor) -> Double {
        let (la, lb) = (luminance(a), luminance(b))
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    static func luminance(_ color: NSColor) -> Double {
        guard let c = color.usingColorSpace(.sRGB) else {
            return 0
        }
        func channel(_ value: CGFloat) -> Double {
            let v = Double(value)
            return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(c.redComponent) + 0.7152 * channel(c.greenComponent) + 0.0722 * channel(c.blueComponent)
    }

    /// `color` drawn over `background`, both resolved in sRGB.
    static func composite(_ color: NSColor, over background: NSColor) -> NSColor {
        guard let fg = color.usingColorSpace(.sRGB), let bg = background.usingColorSpace(.sRGB) else {
            return background
        }
        let a = fg.alphaComponent
        return NSColor(
            srgbRed: fg.redComponent * a + bg.redComponent * (1 - a),
            green: fg.greenComponent * a + bg.greenComponent * (1 - a),
            blue: fg.blueComponent * a + bg.blueComponent * (1 - a),
            alpha: 1
        )
    }

    /// The fill text is checked against: the selection fill over the
    /// window background, in the given scheme.
    static func background(isDark: Bool) -> NSColor {
        var result = NSColor.white
        NSAppearance(named: isDark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
            let window = NSColor.windowBackgroundColor.usingColorSpace(.sRGB) ?? .white
            let label = NSColor.labelColor.usingColorSpace(.sRGB) ?? .black
            let selection = label.withAlphaComponent(label.alphaComponent * Opacity.selection)
            result = composite(selection, over: window)
        }
        return result
    }

    /// `color` as drawn in the given scheme, in sRGB.
    static func resolved(_ color: Color, isDark: Bool) -> NSColor {
        var result = NSColor(color)
        NSAppearance(named: isDark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
            result = NSColor(color).usingColorSpace(.sRGB) ?? NSColor(color)
        }
        return result
    }
}

extension Color {
    /// The colour to use for TEXT drawn in this tint: the tint itself where
    /// it reads at 4.5:1 or better on the selection fill (the strongest fill
    /// text sits on), otherwise the tint darkened (light mode) or lightened
    /// (dark mode) in small steps until it does, keeping its hue. Text is
    /// never translucent, so a paler tint (`AppColor.partlyInUse`) reads at
    /// full strength. Secondary text becomes `AppColor.textSecondary` in
    /// light mode. Fills, strokes, meters and icons keep the plain tint;
    /// only text needs this.
    func legibleText(in scheme: ColorScheme) -> Color {
        // The text colours are legible as they are; making the secondary
        // one opaque would turn it into the primary.
        if self == .primary || self == AppColor.textPrimary || self == AppColor.textSecondary {
            return self
        }
        let isDark = scheme == .dark
        if self == .secondary {
            // The system's secondary colour is under 4.5:1 in light mode
            // and, on older systems, in dark mode too.
            return AppColor.textSecondary
        }
        let resolved = TextContrast.resolved(self, isDark: isDark)
        let background = TextContrast.background(isDark: isDark)
        let opaque = resolved.withAlphaComponent(1)
        var candidate = TextContrast.composite(opaque, over: background)
        var fraction: CGFloat = 0
        while TextContrast.ratio(candidate, background) < TextContrast.minimum, fraction < 1 {
            fraction += 0.05
            candidate = opaque.blended(withFraction: fraction, of: isDark ? .white : .black) ?? candidate
        }
        if fraction == 0, resolved.alphaComponent >= 1 {
            return self
        }
        return Color(nsColor: candidate)
    }
}

/// The lines of the job usage chart, which plots four metrics at once and
/// so needs four hues; the only place these hues appear. GPU is the in-use
/// colour; the others are told apart by hue and named in the legend.
enum ChartSeries {
    static let gpu = AppColor.inUse
    static let gpuMemory = Color.indigo
    /// Not teal: next to the cyan GPU line it would be indistinguishable.
    static let cpu = Color.green
    static let memory = Color.purple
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
