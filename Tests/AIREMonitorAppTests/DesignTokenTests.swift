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
