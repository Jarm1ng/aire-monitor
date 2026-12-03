import HPCCore
import SwiftUI

// The Files page's listing in the Jobs list's family: a pinned header that
// sorts, rows at the same explicit column widths, and the navigation row's
// location bar (places, breadcrumb, typed path).

// MARK: - Header

struct FileListHeaderRow: View {
    let layout: FileListLayout
    @Binding var sort: FileListSort

    var body: some View {
        HStack(spacing: FileListColumn.spacing) {
            ForEach(layout.columns) { column in
                Button {
                    sort = sort.toggled(column)
                } label: {
                    title(column)
                }
                .buttonStyle(.plain)
                .frame(width: layout.width(of: column), alignment: column.isTrailing ? .trailing : .leading)
                .help(Self.help(for: column, sort: sort))
                .accessibilityLabel("Sort by \(column.title.lowercased())")
                .accessibilityAddTraits(sort.column == column ? .isSelected : [])
            }
        }
        .jobListRowWidth()
        .padding(.horizontal, FileListColumn.rowInset)
        .padding(.vertical, Spacing.iconToLabel)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(AppColor.hairline)
                .frame(height: 1)
        }
    }

    private func title(_ column: FileListColumn) -> some View {
        let isSorted = sort.column == column
        return HStack(spacing: Spacing.tight) {
            Text(column.title)
            if isSorted {
                Image(systemName: sort.ascending ? "chevron.up" : "chevron.down")
                    .font(AppSymbol.control)
                    .accessibilityHidden(true)
            }
        }
        .font(AppFont.caption.weight(isSorted ? .semibold : .regular))
        .foregroundStyle(isSorted ? AppColor.textPrimary : AppColor.textSecondary)
        .lineLimit(1)
        .contentShape(Rectangle())
    }

    static func help(for column: FileListColumn, sort: FileListSort) -> String {
        let next = sort.toggled(column)
        switch column {
        case .name: return next.ascending ? "Sort by name, A to Z" : "Sort by name, Z to A"
        case .size: return next.ascending ? "Sort by size, smallest first" : "Sort by size, largest first"
        case .modified: return next.ascending ? "Sort by date modified, oldest first" : "Sort by date modified, newest first"
        case .owner: return next.ascending ? "Sort by owner, A to Z" : "Sort by owner, Z to A"
        case .mode: return next.ascending ? "Sort by permissions" : "Sort by permissions, reversed"
        }
    }
}

// MARK: - Row

/// One entry: icon and name (a link's target beside it), size, modified,
/// owner and permissions, at the layout's widths.
struct FileListRowView: View, Equatable {
    let entry: RemoteFileEntry
    let layout: FileListLayout
    let isSelected: Bool
    /// The list has keyboard focus: the selection takes the accent.
    let isFocused: Bool
    /// A trash, delete, rename or new-folder operation is in flight here.
    let isPending: Bool

    nonisolated static func == (lhs: FileListRowView, rhs: FileListRowView) -> Bool {
        lhs.entry == rhs.entry && lhs.layout == rhs.layout && lhs.isSelected == rhs.isSelected
            && lhs.isFocused == rhs.isFocused && lhs.isPending == rhs.isPending
    }

    var body: some View {
        HStack(spacing: FileListColumn.spacing) {
            ForEach(layout.columns) { column in
                cell(column)
                    .frame(width: layout.width(of: column), alignment: column.isTrailing ? .trailing : .leading)
            }
        }
        .jobListRowWidth()
        .padding(.horizontal, FileListColumn.rowInset)
        .padding(.vertical, Spacing.tight)
        .opacity(isPending ? Opacity.dimmed : 1)
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                    .fill(isFocused ? AnyShapeStyle(Color.accentColor.opacity(Opacity.selectionStrong)) : AnyShapeStyle(AppColor.selectionFill))
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(entry.name)
        .accessibilityValue(accessibilityValue)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    @ViewBuilder
    private func cell(_ column: FileListColumn) -> some View {
        switch column {
        case .name:
            HStack(spacing: Spacing.iconToLabel) {
                Image(systemName: entry.systemIconName)
                    .font(AppFont.body)
                    .foregroundStyle(AppColor.textSecondary)
                    .frame(width: 18)
                Text(entry.name)
                    .font(AppFont.body)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(entry.name)
                if entry.nameIsLossy {
                    Image(systemName: "exclamationmark.triangle")
                        .font(AppFont.caption)
                        .foregroundStyle(StatusTone.warning.color)
                        .help("This name is not valid UTF-8, so the app cannot act on it. Rename it in the Terminal.")
                }
                if entry.kind == .symlink, let target = entry.linkTarget, !target.isEmpty {
                    Text("→ \(target)")
                        .font(AppFont.identifier)
                        .foregroundStyle(AppColor.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if isPending {
                    ProgressView()
                        .controlSize(.mini)
                }
            }
        case .size:
            Text(FileDisplay.sizeText(entry))
                .font(AppFont.supporting.monospacedDigit())
                .foregroundStyle(AppColor.textSecondary)
                .lineLimit(1)
        case .modified:
            Text(FileDisplay.modifiedText(entry.modifiedAt))
                .font(AppFont.supporting)
                .foregroundStyle(AppColor.textSecondary)
                .lineLimit(1)
                .help(FileDisplay.modifiedTooltip(entry.modifiedAt))
        case .owner:
            Text(entry.owner ?? missingValuePlaceholder)
                .font(AppFont.supporting)
                .foregroundStyle(AppColor.textSecondary)
                .lineLimit(1)
        case .mode:
            Text(entry.permissions ?? missingValuePlaceholder)
                .font(AppFont.identifier)
                .foregroundStyle(AppColor.textSecondary)
                .lineLimit(1)
        }
    }

    private var accessibilityValue: String {
        var parts: [String] = [entry.isDirectoryLike ? "folder" : (entry.kind == .symlink ? "link" : "file")]
        let size = FileDisplay.sizeText(entry)
        if size != missingValuePlaceholder {
            parts.append(size)
        }
        if entry.modifiedAt != nil {
            parts.append("modified \(FileDisplay.modifiedText(entry.modifiedAt))")
        }
        if isPending {
            parts.append("change in progress")
        }
        return parts.joined(separator: ", ")
    }
}

struct FileListWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    /// The widest report wins: views that set nothing report 0.
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

// MARK: - Location bar

/// The places menu, then the open folder as a breadcrumb: a segment opens
/// that folder; a click on the empty part, or ⌘L, turns the breadcrumb into
/// a field to type a path into (Return opens it, Esc puts the breadcrumb
/// back). Every target goes through the browser's own navigation.
struct FilesLocationBar: View {
    let path: String
    let places: [FileBrowserModel.Shortcut]
    let onNavigate: (String) -> Void

    @State private var isEditing = false
    @State private var typed = ""
    @FocusState private var fieldFocused: Bool

    var body: some View {
        HStack(spacing: Spacing.iconToLabel) {
            placesMenu
            Divider()
                .frame(height: 14)
            if isEditing {
                TextField("Path", text: $typed, prompt: Text("Type a folder's path, ~ for home"))
                    .textFieldStyle(.plain)
                    .font(AppFont.identifier)
                    .focused($fieldFocused)
                    .onSubmit(commit)
                    .onExitCommand {
                        isEditing = false
                    }
                    .onChange(of: fieldFocused) {
                        if !fieldFocused {
                            isEditing = false
                        }
                    }
                    .accessibilityLabel("Folder path")
            } else {
                ViewThatFits(in: .horizontal) {
                    crumbs
                    ScrollView(.horizontal, showsIndicators: false) {
                        crumbs
                    }
                }
                .layoutPriority(1)
                Button(action: beginEditing) {
                    Color.clear
                        .frame(minWidth: 24, maxWidth: .infinity, minHeight: 18, maxHeight: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut("l", modifiers: .command)
                .help("Type a path (⌘L)")
                .accessibilityLabel("Type a folder's path")
            }
        }
        .padding(.horizontal, Spacing.item)
        .padding(.vertical, Spacing.tight)
        .chipSurface(horizontal: 0, vertical: 0)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Location")
        .accessibilityValue(path.isEmpty ? "No folder open" : path)
    }

    private var currentPlace: FileBrowserModel.Shortcut? {
        let label = FilePlaces.current(path: path, places: places.map { (label: $0.label, path: $0.path) })
        return places.first { $0.label == label }
    }

    private var placesMenu: some View {
        Menu {
            ForEach(places) { place in
                Button {
                    onNavigate(place.path)
                } label: {
                    Label(place.label, systemImage: place.icon)
                    Text(place.path)
                }
                .help(place.detail)
            }
        } label: {
            Label(currentPlace?.label ?? "Places", systemImage: currentPlace?.icon ?? "folder")
                .font(AppFont.supporting)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.visible)
        .fixedSize()
        .disabled(places.isEmpty)
        .help("Go to home or one of this cluster's storage spaces")
        .accessibilityLabel("Places")
    }

    private var crumbs: some View {
        let breadcrumb = FileBreadcrumb(path: path)
        return HStack(spacing: Spacing.tight) {
            if breadcrumb.crumbs.isEmpty {
                Text("No folder open")
                    .font(AppFont.supporting)
                    .foregroundStyle(AppColor.textSecondary)
            } else {
                ForEach(breadcrumb.crumbs) { crumb in
                    crumbView(crumb)
                    if crumb != breadcrumb.crumbs.last {
                        Image(systemName: "chevron.right")
                            .font(AppSymbol.control)
                            .imageScale(.small)
                            .foregroundStyle(AppColor.textSecondary)
                            .accessibilityHidden(true)
                    }
                }
            }
        }
        .fixedSize()
    }

    @ViewBuilder
    private func crumbView(_ crumb: FileBreadcrumb.Crumb) -> some View {
        if crumb.path.isEmpty {
            Text(crumb.label)
                .font(AppFont.supporting)
                .foregroundStyle(AppColor.textSecondary)
        } else {
            Button {
                onNavigate(crumb.path)
            } label: {
                Text(crumb.label)
                    .font(AppFont.identifier)
                    .foregroundStyle(crumb.path == path ? AppColor.textPrimary : AppColor.textSecondary)
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            .help(crumb.path)
            .accessibilityLabel("Go to \(crumb.path)")
        }
    }

    private func beginEditing() {
        typed = path
        isEditing = true
        fieldFocused = true
    }

    private func commit() {
        let home = places.first { $0.kind == .home }?.path
        if let target = FileBreadcrumb.resolve(typed, from: path, home: home) {
            onNavigate(target)
        }
        isEditing = false
    }
}
