import Foundation
import HPCCore

// The Files page's rules as pure values: the listing's columns and sort,
// how clicks and keys change the selection, the breadcrumb, which place
// the open folder belongs to, and the one line the activity strip says.
// Nothing here lists, stats or transfers anything: it only reads what the
// page already holds.

// MARK: - Columns

/// The listing's columns, at explicit widths so the header and every row
/// line up whatever the scroller; the name takes the room the others
/// leave. Narrow, the mode goes first, then the owner, then the date.
enum FileListColumn: String, CaseIterable, Identifiable, Sendable {
    case name
    case size
    case modified
    case owner
    case mode

    var id: String { rawValue }

    var title: String {
        switch self {
        case .name: return "Name"
        case .size: return "Size"
        case .modified: return "Modified"
        case .owner: return "Owner"
        case .mode: return "Mode"
        }
    }

    /// The fixed columns' width, and the name's minimum.
    var width: CGFloat {
        switch self {
        case .name: return 200
        case .size: return 80
        case .modified: return 120
        case .owner: return 90
        case .mode: return 96
        }
    }

    /// Sizes read right-aligned, as in Finder.
    var isTrailing: Bool {
        self == .size
    }

    static let dropOrder: [FileListColumn] = [.mode, .owner, .modified]
    static let spacing = JobListColumn.spacing
    static let rowInset = JobListColumn.rowInset

    /// The columns that fit `width`, dropping `dropOrder` one by one.
    static func visible(forWidth width: CGFloat) -> [FileListColumn] {
        var columns = allCases
        for candidate in dropOrder where requiredWidth(columns) > width {
            columns.removeAll { $0 == candidate }
        }
        return columns
    }

    /// The narrowest a row of these columns can be.
    static func requiredWidth(_ columns: [FileListColumn]) -> CGFloat {
        let widths = columns.reduce(0) { $0 + $1.width }
        let gaps = CGFloat(max(columns.count - 1, 0)) * spacing
        return widths + gaps + 2 * rowInset
    }
}

/// The columns that fit a width and the name column's share of it.
struct FileListLayout: Equatable, Sendable {
    let columns: [FileListColumn]
    let nameWidth: CGFloat

    init(width: CGFloat) {
        let columns = FileListColumn.visible(forWidth: width)
        self.columns = columns
        let fixed = columns.filter { $0 != .name }
        let gaps = CGFloat(max(columns.count - 1, 0)) * FileListColumn.spacing
        let room = width - 2 * FileListColumn.rowInset - gaps - fixed.reduce(0) { $0 + $1.width }
        nameWidth = max(room, FileListColumn.name.width)
    }

    func width(of column: FileListColumn) -> CGFloat {
        column == .name ? nameWidth : column.width
    }
}

// MARK: - Sorting

/// The header's sort, kept as the browser model's comparators
/// (`FileBrowserModel.sortOrder`), which order the listing as before. A
/// click on a header sorts by it; a second click reverses.
struct FileListSort: Equatable, Sendable {
    var column: FileListColumn
    var ascending: Bool

    static let `default` = FileListSort(column: .name, ascending: true)

    init(column: FileListColumn, ascending: Bool) {
        self.column = column
        self.ascending = ascending
    }

    /// The sort the model's comparators express; the name, ascending, when
    /// they say nothing this list knows.
    init(_ comparators: [KeyPathComparator<RemoteFileEntry>]) {
        guard let first = comparators.first,
              let column = FileListColumn.allCases.first(where: { Self.comparator(for: $0, ascending: true).keyPath == first.keyPath }) else {
            self = .default
            return
        }
        self.init(column: column, ascending: first.order == .forward)
    }

    var comparators: [KeyPathComparator<RemoteFileEntry>] {
        [Self.comparator(for: column, ascending: ascending)]
    }

    func toggled(_ clicked: FileListColumn) -> FileListSort {
        clicked == column
            ? FileListSort(column: column, ascending: !ascending)
            : FileListSort(column: clicked, ascending: true)
    }

    private static func comparator(for column: FileListColumn, ascending: Bool) -> KeyPathComparator<RemoteFileEntry> {
        let order: SortOrder = ascending ? .forward : .reverse
        switch column {
        case .name: return KeyPathComparator(\RemoteFileEntry.sortName, order: order)
        case .size: return KeyPathComparator(\RemoteFileEntry.sortSize, order: order)
        case .modified: return KeyPathComparator(\RemoteFileEntry.sortModified, order: order)
        case .owner: return KeyPathComparator(\RemoteFileEntry.sortOwner, order: order)
        case .mode: return KeyPathComparator(\RemoteFileEntry.sortMode, order: order)
        }
    }
}

// MARK: - Selection

/// The selection as the list changes it: the selected paths (the browser
/// model's own `selection`), the row a range starts from, and the row the
/// keys move from.
struct FileSelectionState: Equatable, Sendable {
    var selected: Set<String> = []
    var anchor: String?
    var cursor: String?
}

/// Finder's rules: a click selects one row, ⌘-click adds or removes a
/// row, ⇧-click selects the range from the anchor; ↑ and ↓ move one row,
/// with ⇧ growing the range. `order` is the rows as shown.
enum FileSelection {
    static func click(_ id: String, command: Bool, shift: Bool, in state: FileSelectionState, order: [String]) -> FileSelectionState {
        if shift, let anchor = anchor(of: state, in: order), let range = range(from: anchor, to: id, in: order) {
            let selected = command ? state.selected.union(range) : Set(range)
            return FileSelectionState(selected: selected, anchor: anchor, cursor: id)
        }
        if command {
            var selected = state.selected
            if selected.remove(id) == nil {
                selected.insert(id)
            }
            return FileSelectionState(selected: selected, anchor: id, cursor: id)
        }
        return FileSelectionState(selected: [id], anchor: id, cursor: id)
    }

    /// One row up (`step` -1) or down (+1). With nothing to start from, ↓
    /// selects the first row and ↑ the last.
    static func move(by step: Int, extending: Bool, in state: FileSelectionState, order: [String]) -> FileSelectionState {
        guard !order.isEmpty else {
            return state
        }
        let start = state.cursor.flatMap { order.firstIndex(of: $0) }
            ?? order.lastIndex { state.selected.contains($0) }
        let index: Int
        if let start {
            index = min(max(start + step, 0), order.count - 1)
        } else {
            index = step > 0 ? 0 : order.count - 1
        }
        let target = order[index]
        if extending, let anchor = anchor(of: state, in: order), let range = range(from: anchor, to: target, in: order) {
            return FileSelectionState(selected: Set(range), anchor: anchor, cursor: target)
        }
        return FileSelectionState(selected: [target], anchor: target, cursor: target)
    }

    /// The selection with rows that left the list dropped, and the anchor
    /// and cursor with them.
    static func pruned(_ state: FileSelectionState, to order: [String]) -> FileSelectionState {
        let shown = Set(order)
        return FileSelectionState(
            selected: state.selected.intersection(shown),
            anchor: state.anchor.flatMap { shown.contains($0) ? $0 : nil },
            cursor: state.cursor.flatMap { shown.contains($0) ? $0 : nil }
        )
    }

    /// Type-to-select: the first row, from the top, whose name starts with
    /// what was typed, ignoring case and accents.
    static func typeSelect(_ typed: String, rows: [(id: String, name: String)]) -> String? {
        guard !typed.isEmpty else {
            return nil
        }
        return rows.first { row in
            row.name.range(of: typed, options: [.anchored, .caseInsensitive, .diacriticInsensitive]) != nil
        }?.id
    }

    /// What a right-click acts on: the selection when the row is in it,
    /// otherwise the row alone (the selection is left as it is).
    static func contextTargets(clicked id: String, selected: Set<String>) -> Set<String> {
        selected.contains(id) ? selected : [id]
    }

    private static func anchor(of state: FileSelectionState, in order: [String]) -> String? {
        if let anchor = state.anchor, order.contains(anchor) {
            return anchor
        }
        return order.first { state.selected.contains($0) }
    }

    private static func range(from a: String, to b: String, in order: [String]) -> [String]? {
        guard let i = order.firstIndex(of: a), let j = order.firstIndex(of: b) else {
            return nil
        }
        return Array(order[min(i, j)...max(i, j)])
    }
}

// MARK: - Breadcrumb and places

/// The open folder's path as segments to click: the root, then each
/// folder; a deep path keeps the root, the first folder and the last
/// three, with an ellipsis (no target) for the middle.
struct FileBreadcrumb: Equatable, Sendable {
    struct Crumb: Identifiable, Equatable, Sendable {
        let label: String
        /// Empty for the ellipsis.
        let path: String
        var id: String { path.isEmpty ? "ellipsis" : path }
    }

    let crumbs: [Crumb]

    init(path: String) {
        guard path.hasPrefix("/") else {
            crumbs = []
            return
        }
        var all = [Crumb(label: "/", path: "/")]
        var running = ""
        for component in path.split(separator: "/") {
            running += "/\(component)"
            all.append(Crumb(label: String(component), path: running))
        }
        crumbs = all.count > 6
            ? Array(all.prefix(2)) + [Crumb(label: "…", path: "")] + Array(all.suffix(3))
            : all
    }

    /// The folder ⌘↑ opens: the open folder's parent, none at the root.
    static func parent(of path: String) -> String? {
        guard path.hasPrefix("/"), path != "/" else {
            return nil
        }
        let parent = (path as NSString).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }

    /// The folder a typed path names: absolute as typed, "~" for home,
    /// anything else inside the open folder; "." and ".." resolved by name
    /// only (the remote side resolves links, as for any other folder). nil
    /// when nothing is typed, or "~" is used before home is known.
    static func resolve(_ typed: String, from current: String, home: String?) -> String? {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return nil
        }
        let absolute: String
        if text == "~" || text.hasPrefix("~/") {
            guard let home, home.hasPrefix("/") else {
                return nil
            }
            absolute = home + "/" + text.dropFirst()
        } else if text.hasPrefix("/") {
            absolute = text
        } else {
            guard current.hasPrefix("/") else {
                return nil
            }
            absolute = current + "/" + text
        }
        var parts: [Substring] = []
        for part in absolute.split(separator: "/") {
            switch part {
            case ".":
                continue
            case "..":
                _ = parts.popLast()
            default:
                parts.append(part)
            }
        }
        return "/" + parts.joined(separator: "/")
    }
}

enum FilePlaces {
    /// The place the open folder is in: the one whose path is the longest
    /// prefix of it (Scratch inside home's link target still reads
    /// Scratch). nil outside every place.
    static func current(path: String, places: [(label: String, path: String)]) -> String? {
        places
            .filter { path == $0.path || path.hasPrefix($0.path.hasSuffix("/") ? $0.path : $0.path + "/") }
            .max { $0.path.count < $1.path.count }?
            .label
    }
}

// MARK: - Row menu

enum FileListFormat {
    /// The row menu's first line: the item it acts on, or how many.
    static func menuTitle(for names: [String]) -> String {
        guard names.count == 1, let name = names.first else {
            return "\(names.count) items"
        }
        return JobListFormat.middleShortened(name, to: 40)
    }
}

// MARK: - Activity line

/// The one line the strip at the page's bottom says about transfers and
/// background operations, in the session bar's language: "Uploading 3
/// items · 42 %", "Downloaded 2 items", "1 transfer failed", with the one
/// action that fits. Each item's own progress and buttons are in the
/// popover.
struct FileActivityLine: Equatable, Sendable {
    enum Action: Equatable, Sendable {
        /// Stop the running and waiting transfers (operations are stopped
        /// one by one in the popover).
        case cancelTransfers
        /// Stop the one background operation.
        case cancelOperation
        case showInFinder
        /// Open the popover: a failure to read, or several kinds of work.
        case details
    }

    let text: String
    let action: Action?
    let isFailure: Bool

    struct Transfer: Equatable, Sendable {
        enum Phase: Equatable, Sendable {
            case waiting
            case running
            case done
            case failed
            case cancelled
        }

        let isUpload: Bool
        let phase: Phase
        let transferredBytes: Int64
        let totalBytes: Int64?
        let hasLocalFile: Bool
    }

    struct Operation: Equatable, Sendable {
        let title: String
        let done: Int
        let total: Int
    }

    /// nil when there is nothing to say.
    static func make(transfers: [Transfer], operations: [Operation]) -> FileActivityLine? {
        let active = transfers.filter { $0.phase == .waiting || $0.phase == .running }
        let failed = transfers.filter { $0.phase == .failed }.count
        var parts: [String] = []
        var action: Action?

        if let operation = operations.first {
            parts.append(operations.count == 1
                ? "\(operation.title) · \(operation.done) of \(operation.total)"
                : "\(operations.count) operations running")
            action = operations.count == 1 && active.isEmpty ? .cancelOperation : .details
        }
        if !active.isEmpty {
            let uploads = active.filter(\.isUpload).count
            let downloads = active.count - uploads
            var verb: String
            if uploads > 0, downloads > 0 {
                verb = "Uploading \(uploads) · downloading \(downloads)"
            } else if uploads > 0 {
                verb = "Uploading \(pluralized(uploads, "item"))"
            } else {
                verb = "Downloading \(pluralized(downloads, "item"))"
            }
            if !parts.isEmpty {
                verb = verb.prefix(1).lowercased() + verb.dropFirst()
            }
            let measured = active.filter { ($0.totalBytes ?? 0) > 0 }
            if !measured.isEmpty, measured.count == active.count {
                let done = measured.reduce(Int64(0)) { $0 + min($1.transferredBytes, $1.totalBytes ?? 0) }
                let total = measured.reduce(Int64(0)) { $0 + ($1.totalBytes ?? 0) }
                verb += " · \(Int((Double(done) / Double(total) * 100).rounded(.down))) %"
            }
            parts.append(verb)
            if action == nil {
                action = .cancelTransfers
            }
        }
        if failed > 0 {
            parts.append(failed == 1 ? "1 transfer failed" : "\(failed) transfers failed")
            action = .details
        }
        if parts.isEmpty {
            let done = transfers.filter { $0.phase == .done }
            if !done.isEmpty {
                let uploads = done.filter(\.isUpload).count
                let downloads = done.count - uploads
                if downloads > 0, uploads == 0 {
                    parts.append("Downloaded \(pluralized(downloads, "item"))")
                    action = done.contains(where: \.hasLocalFile) ? .showInFinder : nil
                } else if uploads > 0, downloads == 0 {
                    parts.append("Uploaded \(pluralized(uploads, "item"))")
                } else {
                    parts.append("Transferred \(pluralized(done.count, "item"))")
                    action = .details
                }
            } else if transfers.contains(where: { $0.phase == .cancelled }) {
                parts.append("Transfer cancelled")
            }
        }
        guard !parts.isEmpty else {
            return nil
        }
        return FileActivityLine(text: parts.joined(separator: " · "), action: action, isFailure: failed > 0)
    }
}
