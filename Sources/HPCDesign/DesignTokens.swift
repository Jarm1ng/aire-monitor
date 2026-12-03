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
public enum Spacing {
    /// 2 pt: between the segments of a meter, between a figure and its
    /// unit, and between lines that read as one label.
    public static let hairline: CGFloat = 2
    /// 4 pt: a title and the line under it; the vertical inset of a chip.
    public static let tight: CGFloat = 4
    /// 6 pt: an icon and its label; the vertical inset of a compact row,
    /// tab or chip.
    public static let iconToLabel: CGFloat = 6
    /// 8 pt: between items in a row or a list; the inset of a compact row.
    public static let item: CGFloat = 8
    /// 12 pt: the padding inside a group; groups side by side.
    public static let group: CGFloat = 12
    /// 16 pt: the padding inside a large group (a cluster card, a
    /// sheet); the gap between the blocks of a page.
    public static let groupLarge: CGFloat = 16
    /// 24 pt: between the sections of a page.
    public static let section: CGFloat = 24
    /// 32 pt: around an empty state.
    public static let spacious: CGFloat = 32
    /// 20 pt: the page margin, the one value off the scale.
    public static let pageMargin: CGFloat = 20

    /// Every value a view may use (the scale, the page margin and zero).
    public static let allowed: Set<CGFloat> = [0, hairline, tight, iconToLabel, item, group, groupLarge, section, spacious, pageMargin]
}

// MARK: - Corner radius

/// Three radii; meters are capsules.
public enum Radius {
    /// 3 pt: heat-map cells, legend swatches and other marks that encode data.
    public static let cell: CGFloat = 3
    /// 6 pt: controls, chips, rows and tiles inside a group.
    public static let control: CGFloat = 6
    /// 10 pt: a group (`groupSurface`).
    public static let group: CGFloat = 10
}

// MARK: - Type ramp

/// The type ramp: the system font at seven steps, weights regular, medium
/// and semibold only. Nothing is under 11 pt except chart axis ticks. A
/// number that changes on refresh adds `.monospacedDigit()` so it does not
/// jitter; `figure` already has it.
public enum AppFont {
    /// 22 pt semibold, monospaced digits: a headline figure.
    public static let figure = Font.system(size: 22, weight: .semibold).monospacedDigit()
    /// 15 pt semibold: the title of a page, a section or a group, and a
    /// figure inside a tile.
    public static let sectionTitle = Font.system(size: 15, weight: .semibold)
    /// 13 pt regular: body text.
    public static let body = Font.system(size: 13)
    /// 13 pt medium: text that leads a row: a job, node or cluster name, a
    /// row's title, a label that must stand out from the body.
    public static let bodyEmphasised = Font.system(size: 13, weight: .medium)
    /// 12 pt regular: supporting text, drawn in the secondary colour.
    public static let supporting = Font.system(size: 12)
    /// 11 pt regular: captions, labels and chips, drawn in the secondary
    /// colour (a status value takes its status colour).
    public static let caption = Font.system(size: 11)
    /// 12 pt monospaced: identifiers: job ids, node names, hosts, paths and
    /// raw command output.
    public static let identifier = Font.system(size: 12, design: .monospaced)
    /// 10 pt: chart axis ticks, the only text under 11 pt.
    public static let axisTick = Font.system(size: axisTickSize)
    /// The size of `axisTick`, for measuring tick labels with AppKit.
    public static let axisTickSize: CGFloat = 10

    /// The sizes of the ramp, for tests.
    public static let rampSizes: [CGFloat] = [22, 15, 13, 12, 11, 10]
}

/// Sizes of SF Symbols drawn as pictures rather than beside text (a symbol
/// beside text takes the text's font).
public enum AppSymbol {
    /// 32 pt: the symbol of an empty state.
    public static let emptyState = Font.system(size: 32, weight: .regular)
    /// 22 pt: the symbol of a placeholder inside a group, of a page header
    /// and of a sheet's header.
    public static let placeholder = Font.system(size: 22, weight: .regular)
    /// 11 pt semibold: the glyph of a small borderless control (close,
    /// dismiss, a crumb's chevron), drawn at `.imageScale(.small)`.
    public static let control = Font.system(size: 11, weight: .semibold)
}

// MARK: - Opacity levels

/// Named opacity levels; a view uses these instead of a literal (`0` and `1`,
/// to hide and show, aside).
public enum Opacity {
    /// 0.04: the group fill in light mode.
    public static let groupFill: Double = 0.04
    /// 0.05: the hover fill on an interactive row or card; a chart's faint
    /// time grid.
    public static let hover: Double = 0.05
    /// 0.06: the group fill in dark mode (and in light mode with Increase
    /// Contrast); a chart's value grid; the disc behind a placeholder's
    /// symbol.
    public static let groupFillStrong: Double = 0.06
    /// 0.08: a meter's track and a data mark's outline (and the dark group
    /// fill with Increase Contrast).
    public static let track: Double = 0.08
    /// 0.12: the neutral selection fill (a selected tab or row), the drop
    /// target's fill, a legend swatch's outline; a meter's track with
    /// Increase Contrast.
    public static let selection: Double = 0.12
    /// 0.16: the selection fill with Increase Contrast; the top of a
    /// trend's area, the job chart's time grid, an unknown quota's dashed
    /// ring, the avatar's rim.
    public static let selectionStrong: Double = 0.16
    /// 0.45: a partly used share (a paler in-use); the line of a hatch, a
    /// threshold or a hover rule; the outline of a mark whose value is
    /// unknown; dividers between table rows.
    public static let partial: Double = 0.45
    /// 0.6: content shown dimmed: cached, switched off, pending or not yet
    /// known; "other" jobs in a meter; the drop target's outline.
    public static let dimmed: Double = 0.6
    /// 0.85: a solid data colour that still lets the track through a little
    /// (heat-map cells, GPU slots, usage bars); a muted chip.
    public static let solid: Double = 0.85

    /// Every level, for tests.
    public static let levels: [Double] = [groupFill, hover, groupFillStrong, track, selection, selectionStrong, partial, dimmed, solid]
}

// MARK: - Colour roles

/// What a colour means. Colour encodes status, capacity and "yours" only;
/// a surface is never tinted by its topic, and a cluster's identity colour
/// appears only in its avatar (`ClusterBadge`).
public enum AppColor {
    // Text
    /// Primary text.
    public static let textPrimary = Color.primary
    /// Secondary text: supporting lines and captions. The label colour at a
    /// fixed opacity in each scheme, not the system's secondary label
    /// colour, whose strength differs between macOS versions: in light mode
    /// it measures 3.9:1 on the group fill, and in dark mode on macOS 14 and
    /// 15 (white at 55 %) 4.1:1 on the selection fill, both under the 4.5:1
    /// minimum. Black at 60 % (light) and white at 62 % (dark) read at 4.5:1
    /// or better on every fill, whatever the system draws.
    public static let textSecondary = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor.white.withAlphaComponent(TextContrast.darkSecondaryAlpha)
            : NSColor.black.withAlphaComponent(TextContrast.lightSecondaryAlpha)
    })

    // Capacity. Every meter fill and node map cell is solid and reads at
    // 3:1 or better on the window and the group surface in both schemes,
    // pinned to macOS 14's colours (`CapacityContrastTests`): in light mode
    // the system's cyan and green measure 1.6:1 there, so the light values
    // are deeper shades of the same hues; dark mode keeps the system's.

    /// The allocated share of any capacity meter, GPU and CPU alike.
    public static let inUse = solid(light: (0, 110, 158), dark: (90, 200, 245))
    /// A partly used share: a mixed node, a GPU node with a slot still free.
    /// Paler than `inUse` in light mode, dimmer in dark, and still 3:1.
    public static let partlyInUse = solid(light: (46, 136, 180), dark: (55, 150, 185))
    /// The free share a new job could use.
    public static let idle = solid(light: (36, 138, 61), dark: (50, 215, 75))
    /// Idle GPUs on nodes whose CPUs are all taken: idle-looking but
    /// unusable, so grey rather than green.
    public static let stranded = solid(light: (128, 128, 132), dark: (140, 140, 145))
    /// Capacity that accepts no work: grey, with the hatch where it is a
    /// mark of its own (`HatchMark`, `DiagonalStripes`). Never red.
    public static let unavailable = solid(light: (118, 118, 122), dark: (152, 152, 157))
    /// A meter in the warning tone (a space past its threshold, a job near
    /// its walltime): the system orange in dark mode, a deeper one in light.
    public static let warningFill = solid(light: (196, 98, 0), dark: (255, 159, 10))
    /// A meter in the critical tone (a full space, over quota).
    public static let criticalFill = solid(light: (206, 40, 36), dark: (255, 69, 58))

    /// An opaque colour with one sRGB value per scheme.
    public static func solid(light: (Int, Int, Int), dark: (Int, Int, Int)) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let (red, green, blue) = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: 1)
        })
    }
    /// A share whose state is not reported.
    public static let unknown = Color.primary.opacity(Opacity.selection)

    // Yours
    /// Your job on a node, your rows: the system accent colour.
    public static let yours = Color.accentColor

    // Surfaces. Each fill is primary (black or white) at its level, one
    // step stronger with Increase Contrast (`FillRole.level`), resolved
    // from the environment where it is drawn (`SurfaceFill`), so every
    // screen follows both settings without asking for them.
    /// A meter's empty track.
    public static let track = SurfaceFill(.track)
    /// The hover fill on an interactive row or card.
    public static let hoverFill = SurfaceFill(.hover)
    /// A selected tab or row: neutral, never the cluster's colour.
    public static let selectionFill = SurfaceFill(.selection)
    /// The fill of a group (`groupSurface`) and of a chip.
    public static let groupFill = SurfaceFill(.group)
    /// A hairline (dividers, and the outline of a group with Increase
    /// Contrast).
    public static let hairline = Color(nsColor: .separatorColor)
    /// The plain window background behind every page.
    public static let windowBackground = Color(nsColor: .windowBackgroundColor)
    /// An opaque fill standing in for a material (Reduce Transparency).
    public static let opaqueBackground = Color(nsColor: .controlBackgroundColor)
}

/// The fills of the surfaces, by role.
public enum FillRole: CaseIterable, Sendable {
    case group
    case hover
    case track
    case selection

    /// Primary at this opacity: the standard level, or one step stronger
    /// with Increase Contrast.
    public func level(isDark: Bool, increasedContrast: Bool) -> Double {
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

/// A surface's fill, resolved where it is drawn: primary (black or white)
/// at its role's level for the colour scheme, one step stronger with
/// Increase Contrast. nil draws nothing, for "selected, hovered or
/// neither" choices.
public struct SurfaceFill: ShapeStyle, Equatable {
    public let role: FillRole?

    public init(_ role: FillRole?) {
        self.role = role
    }

    public static let clear = SurfaceFill(nil)

    public func resolve(in environment: EnvironmentValues) -> Color {
        guard let role else {
            return .clear
        }
        return Self.color(role, colorScheme: environment.colorScheme, contrast: environment.colorSchemeContrast)
    }

    /// `role`'s colour in a colour scheme and contrast.
    public static func color(_ role: FillRole, colorScheme: ColorScheme, contrast: ColorSchemeContrast) -> Color {
        let isDark = colorScheme == .dark
        let level = role.level(isDark: isDark, increasedContrast: contrast == .increased)
        return Color(white: isDark ? 1 : 0).opacity(level)
    }
}

// MARK: - Accessibility: contrast, transparency, motion

/// Increase Contrast: groups gain a hairline in the separator colour; the
/// fills step up through `FillRole`.
public enum ContrastRule {
    /// Whether a group draws the hairline: with Increase Contrast, and only
    /// for a group that draws a fill (not one inside another group).
    public static func groupDrawsOutline(contrast: ColorSchemeContrast, isInsideGroup: Bool) -> Bool {
        contrast == .increased && !isInsideGroup
    }
}

/// Reduce Transparency: a material (the sidebar, a floating readout or
/// overlay) becomes an opaque fill.
public enum TransparencyRule {
    public enum Fill: Equatable {
        case material
        case opaque
    }

    public static func backdrop(reduceTransparency: Bool) -> Fill {
        reduceTransparency ? .opaque : .material
    }
}

/// A material backdrop that turns opaque with Reduce Transparency.
public struct MaterialBackground<S: Shape>: ViewModifier {
    public let material: Material
    public let shape: S

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    public func body(content: Content) -> some View {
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
    public func materialBackground<S: Shape>(_ material: Material, in shape: S) -> some View {
        modifier(MaterialBackground(material: material, shape: shape))
    }

    /// `material` behind the whole view, or an opaque fill with Reduce
    /// Transparency.
    public func materialBackground(_ material: Material) -> some View {
        modifier(MaterialBackground(material: material, shape: Rectangle()))
    }
}

/// The app's motion. With Reduce Motion, springs become no animation (a
/// value just takes its new place), eases a short fade, and transitions
/// fade without scaling or sliding. Views and actions read `spring`,
/// `ease` and the transitions, which follow the system setting.
public enum AppMotion {
    /// What may move. Only a change of state animates: a selection, a
    /// section opening, a banner arriving, the inspector, another tab. A
    /// refresh that only brings new figures animates nothing (no implicit
    /// animation is keyed on data). Each kind has one curve and duration;
    /// none is a spring.
    public enum Kind: CaseIterable, Sendable {
        /// The inspector opening, closing or changing subject.
        case inspector
        /// Another tab or page, or a page's content swapped for another
        /// state (connected, signing in, offline).
        case tabSwitch
        /// A banner, notice, status line or attention row arriving or leaving.
        case banner
        /// A selection, a sort, a hover highlight.
        case selection
        /// A section expanding or collapsing.
        case disclosure
        /// A meter's fill moving inside one of the above (`MeterMotion`).
        case meter
    }

    /// The curve for `kind`. With Reduce Motion a short cross-fade, or
    /// nothing where a fade would only delay what was asked for (a
    /// selection, a meter).
    public static func animation(_ kind: Kind, reduceMotion: Bool) -> Animation? {
        if reduceMotion {
            switch kind {
            case .selection, .meter:
                return nil
            case .inspector, .tabSwitch, .banner, .disclosure:
                return .easeInOut(duration: 0.12)
            }
        }
        switch kind {
        case .inspector: return .easeInOut(duration: 0.25)
        case .tabSwitch: return .easeInOut(duration: 0.2)
        case .banner: return .easeOut(duration: 0.22)
        case .selection: return .easeOut(duration: 0.15)
        case .disclosure: return .easeInOut(duration: 0.2)
        case .meter: return .easeInOut(duration: 0.3)
        }
    }

    /// How a view enters and leaves.
    public enum TransitionStyle: Equatable {
        case fade
        case scaleAndFade
        case slideAndFade
    }

    /// The style used for `requested`: a plain fade with Reduce Motion.
    public static func transitionStyle(_ requested: TransitionStyle, reduceMotion: Bool) -> TransitionStyle {
        reduceMotion ? .fade : requested
    }

    /// A view appearing or leaving with a slight scale.
    public static func scaleFade(scale: CGFloat, anchor: UnitPoint = .center, reduceMotion: Bool) -> AnyTransition {
        transitionStyle(.scaleAndFade, reduceMotion: reduceMotion) == .fade
            ? .opacity
            : .opacity.combined(with: .scale(scale: scale, anchor: anchor))
    }

    /// A view sliding in from an edge.
    public static func slideFade(_ edge: Edge, reduceMotion: Bool) -> AnyTransition {
        transitionStyle(.slideAndFade, reduceMotion: reduceMotion) == .fade
            ? .opacity
            : .opacity.combined(with: .move(edge: edge))
    }

    /// The system's Reduce Motion setting.
    @MainActor
    public static var reducesMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    @MainActor public static var inspector: Animation? { animation(.inspector, reduceMotion: reducesMotion) }
    @MainActor public static var tabSwitch: Animation? { animation(.tabSwitch, reduceMotion: reducesMotion) }
    @MainActor public static var banner: Animation? { animation(.banner, reduceMotion: reducesMotion) }
    @MainActor public static var selection: Animation? { animation(.selection, reduceMotion: reducesMotion) }
    @MainActor public static var disclosure: Animation? { animation(.disclosure, reduceMotion: reducesMotion) }
    @MainActor public static var meter: Animation? { animation(.meter, reduceMotion: reducesMotion) }
    /// Scale for a view that grows in: a meter segment, an empty state.
    @MainActor public static var appear: AnyTransition { scaleFade(scale: 0.97, reduceMotion: reducesMotion) }
    @MainActor public static func slide(_ edge: Edge) -> AnyTransition { slideFade(edge, reduceMotion: reducesMotion) }
}

/// A meter's fill eases with `AppMotion.meter` when something around it
/// animates (a selection, a section opening) and stays still on a refresh,
/// where no animation is running: whatever curve the change came with, a
/// meter never springs.
public struct MeterMotion: ViewModifier {
    public init() {}

    public func body(content: Content) -> some View {
        let meter = AppMotion.meter
        return content.transaction { transaction in
            if transaction.animation != nil {
                transaction.animation = meter
            }
        }
    }
}

// MARK: - Text contrast

/// Text reads at 4.5:1 or better (WCAG AA) against the strongest fill it
/// sits on, the selection fill over the window background, in both colour
/// schemes.
public enum TextContrast {
    /// The minimum contrast ratio for text.
    public static let minimum = 4.5
    /// Opacity of black used for secondary text in light mode.
    public static let lightSecondaryAlpha: CGFloat = 0.6
    /// Opacity of white used for secondary text in dark mode: 4.7:1 on the
    /// selection fill over macOS 14's window background (0.594 is where it
    /// crosses 4.5:1).
    public static let darkSecondaryAlpha: CGFloat = 0.62

    /// The WCAG contrast ratio of two opaque sRGB colours.
    public static func ratio(_ a: NSColor, _ b: NSColor) -> Double {
        let (la, lb) = (luminance(a), luminance(b))
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    public static func luminance(_ color: NSColor) -> Double {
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
    public static func composite(_ color: NSColor, over background: NSColor) -> NSColor {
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
    /// window background, in the given scheme, on this Mac or on macOS 14,
    /// whichever is worse for text (the darker in light mode, the lighter
    /// in dark), so text made legible here is legible there too.
    public static func background(isDark: Bool) -> NSColor {
        var host = NSColor.white
        NSAppearance(named: isDark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
            let window = NSColor.windowBackgroundColor.usingColorSpace(.sRGB) ?? .white
            let label = NSColor.labelColor.usingColorSpace(.sRGB) ?? .black
            let selection = label.withAlphaComponent(label.alphaComponent * Opacity.selection)
            host = composite(selection, over: window)
        }
        let pinned = macOS14Surface(.selection, isDark: isDark)
        let hostIsWorse = isDark ? luminance(host) > luminance(pinned) : luminance(host) < luminance(pinned)
        return hostIsWorse ? host : pinned
    }

    // MARK: macOS 14

    /// macOS 14's window background: the darkest light window and the
    /// lightest dark one of the systems the app runs on, so the worst case
    /// for text and fills whatever this Mac draws (later systems have a
    /// white light window and a darker dark one).
    public static func macOS14Window(isDark: Bool) -> NSColor {
        let level: CGFloat = isDark ? 50 : 236
        return NSColor(srgbRed: level / 255, green: level / 255, blue: level / 255, alpha: 1)
    }

    /// A surface over macOS 14's window: the window itself, the group fill
    /// or the selection fill (macOS 14's label colour, black or white at 85
    /// %, at the role's level).
    public enum PinnedSurface: CaseIterable, Sendable {
        case window, group, selection
    }

    public static func macOS14Surface(_ surface: PinnedSurface, isDark: Bool) -> NSColor {
        let window = macOS14Window(isDark: isDark)
        let level: Double
        switch surface {
        case .window:
            return window
        case .group:
            level = FillRole.group.level(isDark: isDark, increasedContrast: false)
        case .selection:
            level = Opacity.selection * 0.85
        }
        let ink = isDark ? NSColor.white : NSColor.black
        return composite(ink.withAlphaComponent(CGFloat(level)), over: window)
    }

    /// `color` as drawn in the given scheme, in sRGB.
    public static func resolved(_ color: Color, isDark: Bool) -> NSColor {
        var result = NSColor(color)
        NSAppearance(named: isDark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
            result = NSColor(color).usingColorSpace(.sRGB) ?? NSColor(color)
        }
        return result
    }
}

/// `legibleText(in:)`'s answers by colour and scheme. They depend on the
/// system's colours (the accent, Increase Contrast), so they are forgotten
/// whenever those change.
public final class LegibleTextCache: @unchecked Sendable {
    public static let shared = LegibleTextCache()

    private struct Key: Hashable {
        let color: Color
        let isDark: Bool
    }

    private let lock = NSLock()
    private var answers: [Key: Color] = [:]
    private var observers: [NSObjectProtocol] = []

    private init() {
        observers.append(NotificationCenter.default.addObserver(
            forName: NSColor.systemColorsDidChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in self?.removeAll() })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in self?.removeAll() })
    }

    func value(for color: Color, isDark: Bool, make: () -> Color) -> Color {
        let key = Key(color: color, isDark: isDark)
        if let answer = lock.withLock({ answers[key] }) {
            return answer
        }
        let answer = make()
        lock.withLock {
            // A few dozen colours in use; a bound in case of a runaway.
            if answers.count > 512 {
                answers.removeAll(keepingCapacity: true)
            }
            answers[key] = answer
        }
        return answer
    }

    public func removeAll() {
        lock.withLock { answers.removeAll() }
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
    /// only text needs this. Remembered per colour and scheme
    /// (`LegibleTextCache`): every status word and toned figure asks on
    /// every render.
    public func legibleText(in scheme: ColorScheme) -> Color {
        LegibleTextCache.shared.value(for: self, isDark: scheme == .dark) {
            computedLegibleText(in: scheme)
        }
    }

    /// `legibleText(in:)` worked out afresh.
    public func computedLegibleText(in scheme: ColorScheme) -> Color {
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
public enum ChartSeries {
    public static let gpu = AppColor.inUse
    public static let gpuMemory = Color.indigo
    /// Not teal: next to the cyan GPU line it would be indistinguishable.
    public static let cpu = Color.green
    public static let memory = Color.purple
}

// MARK: - Meters

/// Meter sizes. Meters are capsules on a `AppColor.track` track, with
/// `Spacing.hairline` between segments.
public enum MeterSize {
    /// 6 pt: a meter that is the figure's main mark.
    public static let primary: CGFloat = 6
    /// 4 pt: a meter inside a row.
    public static let row: CGFloat = 4
}
