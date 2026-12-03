import SwiftUI

/// A group's empty state: a symbol, a title and one line of explanation.
struct EmptyVisual: View {
    let title: String
    let subtitle: String
    let systemImage: String

    var body: some View {
        VStack(spacing: Spacing.item) {
            Image(systemName: systemImage)
                .font(AppSymbol.emptyState)
                .foregroundStyle(AppColor.textSecondary)
            Text(title)
                .font(AppFont.bodyEmphasised)
            Text(subtitle)
                .font(AppFont.caption)
                .foregroundStyle(AppColor.textSecondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: 150)
        .groupSurface(padding: Spacing.groupLarge)
        .transition(AppMotion.appear)
        .accessibilityElement(children: .combine)
    }
}
