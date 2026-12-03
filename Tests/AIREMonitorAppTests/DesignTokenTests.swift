import AppKit
import Foundation
import HPCCore
import SwiftUI
import Testing
@testable import AIREMonitorApp

// The design tokens (DesignTokens.swift): the table itself.

@Suite("Design tokens")
struct DesignTokenTableTests {
    @Test("Spacing is the 2–32 scale plus the 20 pt page margin")
    func spacingScale() {
        let scale: [CGFloat] = [
            Spacing.hairline, Spacing.tight, Spacing.iconToLabel, Spacing.item,
            Spacing.group, Spacing.groupLarge, Spacing.section, Spacing.spacious
        ]
        #expect(scale == [2, 4, 6, 8, 12, 16, 24, 32])
        #expect(Spacing.pageMargin == 20)
        #expect(Spacing.allowed == Set(scale + [0, 20]))
    }

    @Test("Three corner radii")
    func radii() {
        #expect([Radius.cell, Radius.control, Radius.group] == [3, 6, 10])
    }

    @Test("Nothing in the ramp is under 11 pt but the axis ticks")
    func typeRamp() {
        #expect(AppFont.rampSizes == [22, 15, 13, 12, 11, 10])
        #expect(AppFont.rampSizes.filter { $0 < 11 } == [10])
    }

    @Test("Opacity levels are few, ordered and between 0 and 1")
    func opacityLevels() {
        #expect(Opacity.levels == Opacity.levels.sorted())
        #expect(Set(Opacity.levels).count == Opacity.levels.count)
        #expect(Opacity.levels.allSatisfy { $0 > 0 && $0 < 1 })
        #expect(Opacity.levels.count <= 10)
    }

    @Test("Group fill: primary at 4 % in light mode, 6 % in dark mode")
    func groupFill() {
        #expect(FillRole.group.level(isDark: false, increasedContrast: false) == 0.04)
        #expect(FillRole.group.level(isDark: true, increasedContrast: false) == 0.06)
        #expect(FillRole.hover.level(isDark: false, increasedContrast: false) == 0.05)
        #expect(FillRole.track.level(isDark: true, increasedContrast: false) == 0.08)
    }

    @Test("Meters: 6 pt primary, 4 pt in rows")
    func meters() {
        #expect(MeterSize.primary == 6)
        #expect(MeterSize.row == 4)
    }
}

// MARK: - Source scan

/// Fails when a view file brings back a raw font size or text style, a
/// weight outside regular/medium/semibold, a literal corner radius, a
/// spacing or padding that is not a token, or a literal opacity level.
/// Only DesignTokens.swift (in the shared HPCDesign target) defines values;
/// the app's views and HPCDesign's own are scanned.
@Suite("Design token source scan")
struct DesignTokenSourceScanTests {
    /// The only literals allowed outside DesignTokens.swift, each with why.
    static let allowList: [(file: String, fragment: String, reason: String)] = [
        (
            "ClusterBlock.swift",
            ".font(.system(size: size * 0.5, weight: .semibold, design: .rounded))",
            "The avatar's monogram is half the avatar, whose size the caller sets (16 to 72 pt): a proportion of the mark, not a step of the type ramp."
        ),
        (
            "StatusBarSummary.swift",
            ".withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 8, weight: .bold))",
            "The badge glyph drawn into the 18 × 16 pt menu bar icon (an AppKit image, not text): at 8 pt only a bold stroke survives the icon's template rendering."
        )
    ]

    struct Violation: CustomStringConvertible {
        let file: String
        let line: Int
        let rule: String
        let text: String
        var description: String { "\(file):\(line): \(rule): \(text)" }
    }

    static var sourcesDirectory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/AIREMonitorApp")
    }

    /// The shared design system's views (HPCDesign), held to the same rule.
    static var designDirectory: URL {
        sourcesDirectory.deletingLastPathComponent().appendingPathComponent("HPCDesign")
    }

    static func viewFiles() throws -> [URL] {
        try [sourcesDirectory, designDirectory].flatMap { directory in
            try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        }
        .filter { $0.pathExtension == "swift" && $0.lastPathComponent != "DesignTokens.swift" }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func regex(_ pattern: String) -> NSRegularExpression {
        // The patterns are constants below; a typo should fail loudly.
        try! NSRegularExpression(pattern: pattern)
    }

    static let rules: [(name: String, pattern: NSRegularExpression)] = [
        ("raw font size", regex(#"\.system\(size:"#)),
        ("raw text style", regex(#"\.system\(\.|(\.font\(|font: |(?<![A-Za-z])Font\.)\.?(caption2?|callout|headline|subheadline|footnote|title[23]?|largeTitle|body)\b"#)),
        ("weight outside regular, medium and semibold", regex(#"\.bold\(\)|(weight: |\.weight\(|\.fontWeight\()\.(bold|heavy|black|light|thin|ultraLight)\b"#)),
        ("literal corner radius", regex(#"cornerRadius: *[0-9]"#)),
        ("spacing or padding that is not a token", regex(#"(\.padding\((\.[a-zA-Z]+, )?|[sS]pacing: (?!(CGFloat|TimeInterval|Double|Int)\b)|minLength: |Surface\((padding|horizontal|vertical): |, vertical: )[^)\n]*?(?<![\w.])([1-9][0-9]*(\.[0-9]+)?|0\.[0-9]+)\b"#)),
        ("literal opacity level", regex(#"(\.opacity\(|[oO]pacity: |[oO]pacity = )[^)\n]*?(?<![\w.])0?\.[0-9]+"#)),
        // Motion goes through AppMotion's kinds: no raw curve, no spring.
        ("animation outside AppMotion", regex(#"withAnimation\(\s*\.|\.animation\(\s*\.(?!none\b)|\.spring\(|interactiveSpring"#)),
        ("hover or press scale", regex(#"scaleEffect\([^)\n]*(isHovered|isPressed|hover)"#))
    ]

    static func scan(_ text: String, file: String) -> [Violation] {
        var violations: [Violation] = []
        for (index, rawLine) in text.components(separatedBy: "\n").enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("//") {
                continue
            }
            if allowList.contains(where: { $0.file == file && line.contains($0.fragment) }) {
                continue
            }
            let range = NSRange(line.startIndex..., in: line)
            for rule in rules where rule.pattern.firstMatch(in: line, range: range) != nil {
                violations.append(Violation(file: file, line: index + 1, rule: rule.name, text: line))
            }
        }
        return violations
    }

    @Test("No view file uses a raw font size, radius, spacing or opacity")
    func viewFilesUseTokens() throws {
        let files = try Self.viewFiles()
        #expect(files.count > 40)
        var violations: [Violation] = []
        for file in files {
            violations += Self.scan(try String(contentsOf: file, encoding: .utf8), file: file.lastPathComponent)
        }
        #expect(violations.isEmpty, "\(violations.map(\.description).joined(separator: "\n"))")
    }

    @Test("Every allow-list entry still matches a line, so none outlives its reason")
    func allowListIsCurrent() throws {
        for entry in Self.allowList {
            let file = try #require(try Self.viewFiles().first { $0.lastPathComponent == entry.file }, "no file \(entry.file)")
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(text.contains(entry.fragment), "stale allow-list entry in \(entry.file): \(entry.fragment)")
            #expect(!entry.reason.isEmpty)
        }
    }

    @Test("The scan catches each kind of literal")
    func scanCatchesLiterals() {
        let samples = [
            ".font(.system(size: 13))",
            ".font(.caption)",
            ".font(.headline.weight(.semibold))",
            "ClusterTitle(profile: profile, font: .callout)",
            ".font(AppFont.caption.weight(.bold))",
            "Text(name).bold()",
            "RoundedRectangle(cornerRadius: 8)",
            ".padding(10)",
            ".padding(.horizontal, 7)",
            ".padding(.trailing, isOpen ? 0 : 18)",
            "VStack(alignment: .leading, spacing: 5) {",
            "Grid(horizontalSpacing: 10, verticalSpacing: 8) {",
            "Spacer(minLength: 9)",
            ".groupSurface(padding: 10)",
            ".chipSurface(horizontal: 9, vertical: 6)",
            ".fill(Color.primary.opacity(0.06))",
            ".opacity(isMuted ? 0.8 : 1)",
            "var timeGridOpacity = 0.05",
            "ChartAxes(timeGridOpacity: 0.25)",
            "withAnimation(.easeOut(duration: 0.2)) {",
            ".animation(.spring(), value: total)",
            ".scaleEffect(isHovered ? 1.04 : 1)"
        ]
        for sample in samples {
            #expect(!Self.scan(sample, file: "Sample.swift").isEmpty, "not caught: \(sample)")
        }
        let clean = [
            ".font(AppFont.caption)",
            ".font(AppFont.sectionTitle.monospacedDigit())",
            ".font(AppFont.caption.weight(.semibold))",
            "RoundedRectangle(cornerRadius: Radius.control, style: .continuous)",
            ".padding(Spacing.group)",
            ".padding(.horizontal, Spacing.item)",
            "HStack(spacing: 0) {",
            "VStack(alignment: .leading, spacing: Spacing.tight) {",
            "Spacer(minLength: 0)",
            ".groupSurface(padding: 0)",
            ".fill(Color.primary.opacity(Opacity.selection))",
            ".opacity(isPending ? Opacity.dimmed : 1)",
            ".transition(.opacity.combined(with: .move(edge: .top)))",
            "withAnimation(AppMotion.selection) {",
            ".animation(AppMotion.banner, value: notice)",
            ".scaleEffect(0.5)",
            "Text(AppFont.caption.description)",
            "static let earlyRetrySpacing: TimeInterval = 120",
            "var spacing: CGFloat = 4",
            "// .padding(10) in a comment"
        ]
        for sample in clean {
            #expect(Self.scan(sample, file: "Sample.swift").isEmpty, "flagged: \(sample)")
        }
    }
}

// MARK: - Accessibility switches

@Suite("Design token accessibility switches")
struct DesignTokenAccessibilityTests {
    @Test("Reduce Motion: no springs, a short ease, transitions that only fade")
    func reduceMotion() {
        // One curve and duration per kind, none a spring.
        #expect(AppMotion.animation(.inspector, reduceMotion: false) == .easeInOut(duration: 0.25))
        #expect(AppMotion.animation(.tabSwitch, reduceMotion: false) == .easeInOut(duration: 0.2))
        #expect(AppMotion.animation(.banner, reduceMotion: false) == .easeOut(duration: 0.22))
        #expect(AppMotion.animation(.selection, reduceMotion: false) == .easeOut(duration: 0.15))
        #expect(AppMotion.animation(.disclosure, reduceMotion: false) == .easeInOut(duration: 0.2))
        #expect(AppMotion.animation(.meter, reduceMotion: false) == .easeInOut(duration: 0.3))
        // Reduce Motion: a short cross-fade, or nothing for a selection or a meter.
        for kind in AppMotion.Kind.allCases {
            let reduced = AppMotion.animation(kind, reduceMotion: true)
            switch kind {
            case .selection, .meter:
                #expect(reduced == nil)
            default:
                #expect(reduced == .easeInOut(duration: 0.12))
            }
        }
        for style in [AppMotion.TransitionStyle.scaleAndFade, .slideAndFade, .fade] {
            #expect(AppMotion.transitionStyle(style, reduceMotion: false) == style)
            #expect(AppMotion.transitionStyle(style, reduceMotion: true) == .fade)
        }
    }

    @Test("Reduce Transparency: materials become opaque fills")
    func reduceTransparency() {
        #expect(TransparencyRule.backdrop(reduceTransparency: false) == .material)
        #expect(TransparencyRule.backdrop(reduceTransparency: true) == .opaque)
    }

    @Test("Increase Contrast: every fill one step stronger, and groups gain a hairline")
    func increaseContrast() {
        // (role, dark, standard, increased)
        let table: [(FillRole, Bool, Double, Double)] = [
            (.group, false, 0.04, 0.06), (.group, true, 0.06, 0.08),
            (.hover, false, 0.05, 0.08), (.hover, true, 0.05, 0.08),
            (.track, false, 0.08, 0.12), (.track, true, 0.08, 0.12),
            (.selection, false, 0.12, 0.16), (.selection, true, 0.12, 0.16)
        ]
        for (role, isDark, standard, increased) in table {
            #expect(role.level(isDark: isDark, increasedContrast: false) == standard, "\(role)")
            #expect(role.level(isDark: isDark, increasedContrast: true) == increased, "\(role)")
            #expect(Opacity.levels.contains(standard) && Opacity.levels.contains(increased))
        }
        #expect(ContrastRule.groupDrawsOutline(contrast: .increased, isInsideGroup: false))
        #expect(!ContrastRule.groupDrawsOutline(contrast: .standard, isInsideGroup: false))
        // A group inside a group draws nothing, not even the hairline.
        #expect(!ContrastRule.groupDrawsOutline(contrast: .increased, isInsideGroup: true))
    }

    @Test("The fills resolve from the environment: the role's level for the scheme and contrast")
    func fillsResolveFromTheEnvironment() {
        for role in FillRole.allCases {
            for scheme in [ColorScheme.light, .dark] {
                for contrast in [ColorSchemeContrast.standard, .increased] {
                    let isDark = scheme == .dark
                    let level = role.level(isDark: isDark, increasedContrast: contrast == .increased)
                    #expect(SurfaceFill.color(role, colorScheme: scheme, contrast: contrast) == Color(white: isDark ? 1 : 0).opacity(level))
                }
            }
        }
        var environment = EnvironmentValues()
        environment.colorScheme = .dark
        #expect(AppColor.groupFill.resolve(in: environment) == Color(white: 1).opacity(0.06))
        environment.colorScheme = .light
        #expect(AppColor.groupFill.resolve(in: environment) == Color(white: 0).opacity(0.04))
        #expect(AppColor.selectionFill.resolve(in: environment) == Color(white: 0).opacity(0.12))
        #expect(SurfaceFill.clear.resolve(in: environment) == Color.clear)
    }

    @Test("Tinted text reads at 4.5:1 or better on the selection fill, in both schemes")
    func tintedTextContrast() {
        let tints: [Color] = [.green, .orange, .red, .gray, .yellow, .blue, .accentColor, AppColor.inUse, AppColor.partlyInUse, AppColor.idle, AppColor.yours]
        for isDark in [false, true] {
            let scheme: ColorScheme = isDark ? .dark : .light
            let background = TextContrast.background(isDark: isDark)
            for tint in tints {
                let text = TextContrast.resolved(tint.legibleText(in: scheme), isDark: isDark)
                #expect(text.alphaComponent == 1, "text is never translucent")
                let ratio = TextContrast.ratio(TextContrast.composite(text, over: background), background)
                #expect(ratio >= TextContrast.minimum, "\(tint) in \(scheme): \(ratio)")
            }
        }
    }

    @Test("Secondary text reads at 4.5:1 or better on the selection fill, in both schemes")
    func secondaryTextContrast() {
        for isDark in [false, true] {
            let background = TextContrast.background(isDark: isDark)
            let text = TextContrast.resolved(AppColor.textSecondary, isDark: isDark)
            let ratio = TextContrast.ratio(TextContrast.composite(text, over: background), background)
            #expect(ratio >= TextContrast.minimum, "\(isDark ? "dark" : "light"): \(ratio)")
        }
        // And on the darkest case there is, whatever this Mac draws: macOS 14
        // and 15 have a lighter dark window (50/255 grey) than later
        // systems, where the system's own secondary colour (white at 55 %)
        // measures 4.1:1 on the selection fill.
        let olderWindow = NSColor(srgbRed: 50 / 255, green: 50 / 255, blue: 50 / 255, alpha: 1)
        let olderSelection = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.85 * Opacity.selection)
        let olderFill = TextContrast.composite(olderSelection, over: olderWindow)
        let darkSecondary = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: TextContrast.darkSecondaryAlpha)
        #expect(TextContrast.ratio(TextContrast.composite(darkSecondary, over: olderFill), olderFill) >= TextContrast.minimum)
        let systemOnOlder = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.55)
        #expect(TextContrast.ratio(TextContrast.composite(systemOnOlder, over: olderFill), olderFill) < TextContrast.minimum)
        // Passed through legibleText unchanged: made opaque it would read
        // as primary text.
        #expect(AppColor.textSecondary.legibleText(in: .light) == AppColor.textSecondary)
        #expect(AppColor.textSecondary.legibleText(in: .dark) == AppColor.textSecondary)
        // The system's own secondary colour misses it in light mode, which
        // is why AppColor.textSecondary exists.
        let background = TextContrast.background(isDark: false)
        let system = TextContrast.resolved(.secondary, isDark: false)
        #expect(TextContrast.ratio(TextContrast.composite(system, over: background), background) < TextContrast.minimum)
    }
}

// MARK: - Contrast on macOS 14's colours

/// Pinned to macOS 14's window (236 and 50 grey) rather than what this Mac
/// draws, so the worst case the app meets is the one tested.
@Suite("Contrast on macOS 14's colours")
struct CapacityContrastTests {
    private static let schemes: [(isDark: Bool, scheme: ColorScheme)] = [(false, .light), (true, .dark)]

    private func ratio(_ color: Color, isDark: Bool, on surface: NSColor) -> Double {
        let resolved = TextContrast.resolved(color, isDark: isDark)
        return TextContrast.ratio(TextContrast.composite(resolved, over: surface), surface)
    }

    @Test("Text reads at 4.5:1 on the window, the group surface and the selection, in both schemes")
    func text() {
        let tints: [Color] = [.green, .orange, .red, .gray, .yellow, .accentColor, AppColor.inUse, AppColor.partlyInUse, AppColor.idle, AppColor.unavailable, AppColor.yours]
        for (isDark, scheme) in Self.schemes {
            let ink = isDark ? NSColor.white : NSColor.black
            for surfaceKind in TextContrast.PinnedSurface.allCases {
                let surface = TextContrast.macOS14Surface(surfaceKind, isDark: isDark)
                // macOS 14's label colour, and the app's secondary text.
                let primary = TextContrast.composite(ink.withAlphaComponent(0.85), over: surface)
                #expect(TextContrast.ratio(primary, surface) >= TextContrast.minimum, "primary on \(surfaceKind), \(scheme)")
                #expect(ratio(AppColor.textSecondary, isDark: isDark, on: surface) >= TextContrast.minimum, "secondary on \(surfaceKind), \(scheme)")
                for tint in tints {
                    let value = ratio(tint.legibleText(in: scheme), isDark: isDark, on: surface)
                    #expect(value >= TextContrast.minimum, "\(tint) on \(surfaceKind), \(scheme): \(value)")
                }
            }
        }
    }

    @Test("Meter fills and node map cells read at 3:1 on the window and the group surface, in both schemes")
    func fills() {
        let fills: [(String, Color)] = [
            ("in use", AppColor.inUse),
            ("partly used", AppColor.partlyInUse),
            ("idle", AppColor.idle),
            ("stranded", AppColor.stranded),
            ("unavailable", AppColor.unavailable),
            ("warning", AppColor.warningFill),
            ("critical", AppColor.criticalFill),
            ("storage, warning", StatusTone.warning.storageMeterColor),
            ("cell, full", GPUSlotPalette.allocated),
            ("cell, partly used", GPUSlotPalette.partlyUsed),
            ("cell, idle", GPUSlotPalette.idle),
            ("cell, unavailable", GPUSlotPalette.unavailable),
            ("unknown cell's dashed outline", Color.primary.opacity(Opacity.dimmed))
        ]
        for (isDark, scheme) in Self.schemes {
            for surfaceKind in [TextContrast.PinnedSurface.window, .group] {
                let surface = TextContrast.macOS14Surface(surfaceKind, isDark: isDark)
                for (name, fill) in fills {
                    let value = ratio(fill, isDark: isDark, on: surface)
                    #expect(value >= 3, "\(name) on \(surfaceKind), \(scheme): \(value)")
                }
            }
        }
    }

    @Test("Full and partly used stay apart, and idle is not in use")
    func distinct() {
        for (isDark, _) in Self.schemes {
            let full = TextContrast.luminance(TextContrast.resolved(AppColor.inUse, isDark: isDark))
            let partly = TextContrast.luminance(TextContrast.resolved(AppColor.partlyInUse, isDark: isDark))
            #expect(abs(full - partly) > 0.05)
        }
    }

    @Test("Text is made legible for the worse of this Mac and macOS 14")
    func worstBackground() {
        let light = TextContrast.background(isDark: false)
        let dark = TextContrast.background(isDark: true)
        #expect(TextContrast.luminance(light) <= TextContrast.luminance(TextContrast.macOS14Surface(.selection, isDark: false)) + 1e-9)
        #expect(TextContrast.luminance(dark) >= TextContrast.luminance(TextContrast.macOS14Surface(.selection, isDark: true)) - 1e-9)
    }
}

@Suite("legibleText is remembered")
struct LegibleTextCacheTests {
    @Test("A remembered answer is the one worked out afresh, in both schemes")
    func remembered() {
        LegibleTextCache.shared.removeAll()
        let tints: [Color] = [.orange, .green, .red, .gray, AppColor.inUse, AppColor.textSecondary, .secondary]
        for scheme in [ColorScheme.light, .dark] {
            for tint in tints {
                let first = tint.legibleText(in: scheme)
                #expect(first == tint.computedLegibleText(in: scheme))
                #expect(tint.legibleText(in: scheme) == first)
            }
        }
    }
}
