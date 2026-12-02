import AppKit
import Foundation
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
        #expect(AppColor.groupFill(in: .light) == Color.primary.opacity(0.04))
        #expect(AppColor.groupFill(in: .dark) == Color.primary.opacity(0.06))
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
/// Only DesignTokens.swift defines values. The desktop widget is not
/// scanned: it is a separate target that shares none of these tokens.
@Suite("Design token source scan")
struct DesignTokenSourceScanTests {
    /// The only literals allowed outside DesignTokens.swift, each with why.
    static let allowList: [(file: String, fragment: String, reason: String)] = [
        (
            "ClusterViews.swift",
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

    static func viewFiles() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: sourcesDirectory, includingPropertiesForKeys: nil)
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
        ("literal opacity level", regex(#"(\.opacity\(|[oO]pacity: |[oO]pacity = )[^)\n]*?(?<![\w.])0?\.[0-9]+"#))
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
            let text = try String(contentsOf: Self.sourcesDirectory.appendingPathComponent(entry.file), encoding: .utf8)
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
            "ChartAxes(timeGridOpacity: 0.25)"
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
