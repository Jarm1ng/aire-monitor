import Foundation
import HPCCore
import Testing
@testable import AIREMonitorApp

// The Files page's rules: columns, the header sort, the selection, the
// breadcrumb, the current place and the activity line.

@Suite("Files list: columns")
struct FileListColumnTests {
    @Test("Narrow, the mode goes first, then the owner, then the date; the name takes the rest")
    func columns() {
        let all = FileListColumn.allCases
        let full = FileListColumn.requiredWidth(all)
        #expect(FileListColumn.visible(forWidth: full) == all)
        #expect(FileListColumn.visible(forWidth: full - 1) == [.name, .size, .modified, .owner])
        let noOwner = FileListColumn.requiredWidth([.name, .size, .modified])
        #expect(FileListColumn.visible(forWidth: noOwner) == [.name, .size, .modified])
        #expect(FileListColumn.visible(forWidth: noOwner - 1) == [.name, .size])
        #expect(FileListColumn.visible(forWidth: 10) == [.name, .size])
        // The page at the minimum window keeps the date.
        #expect(FileListColumn.visible(forWidth: 600).contains(.modified))
        let wide = FileListLayout(width: full + 120)
        #expect(wide.nameWidth == FileListColumn.name.width + 120)
        #expect(FileListLayout(width: 10).nameWidth == FileListColumn.name.width)
        #expect(wide.width(of: .size) == FileListColumn.size.width)
    }
}

@Suite("Files list: sort")
struct FileListSortTests {
    private let entries = [
        RemoteFileEntry(name: "b.txt", path: "/w/b.txt", kind: .file, size: 10, modifiedAt: Date(timeIntervalSince1970: 300)),
        RemoteFileEntry(name: "a.txt", path: "/w/a.txt", kind: .file, size: 30, modifiedAt: Date(timeIntervalSince1970: 100)),
        RemoteFileEntry(name: "c", path: "/w/c", kind: .directory, modifiedAt: Date(timeIntervalSince1970: 200))
    ]

    @Test("A header sorts by its column through the model's comparators; a second click reverses")
    func toggles() {
        let byName = FileListSort.default
        #expect(entries.sorted(using: byName.comparators).map(\.name) == ["a.txt", "b.txt", "c"])
        let bySize = byName.toggled(.size)
        #expect(bySize == FileListSort(column: .size, ascending: true))
        #expect(entries.sorted(using: bySize.comparators).map(\.name) == ["c", "b.txt", "a.txt"])
        #expect(bySize.toggled(.size) == FileListSort(column: .size, ascending: false))
        let newestFirst = FileListSort(column: .modified, ascending: false)
        #expect(entries.sorted(using: newestFirst.comparators).map(\.name) == ["b.txt", "c", "a.txt"])
    }

    @Test("The header reads the sort back from the model's comparators")
    func readsBack() {
        for column in FileListColumn.allCases {
            for ascending in [true, false] {
                let sort = FileListSort(column: column, ascending: ascending)
                #expect(FileListSort(sort.comparators) == sort)
            }
        }
        #expect(FileListSort([]) == .default)
    }
}

@Suite("Files list: selection")
struct FileSelectionTests {
    private let order = ["a", "b", "c", "d", "e"]

    @Test("Click selects one row, ⌘-click adds or removes, ⇧-click selects the range from the anchor")
    func clicks() {
        var state = FileSelection.click("b", command: false, shift: false, in: FileSelectionState(), order: order)
        #expect(state.selected == ["b"] && state.anchor == "b")
        state = FileSelection.click("d", command: true, shift: false, in: state, order: order)
        #expect(state.selected == ["b", "d"])
        state = FileSelection.click("b", command: true, shift: false, in: state, order: order)
        #expect(state.selected == ["d"])
        state = FileSelection.click("e", command: false, shift: true, in: FileSelectionState(selected: ["b"], anchor: "b", cursor: "b"), order: order)
        #expect(state.selected == ["b", "c", "d", "e"] && state.anchor == "b" && state.cursor == "e")
        // ⇧ again from the same anchor, upwards: the range is replaced.
        state = FileSelection.click("a", command: false, shift: true, in: state, order: order)
        #expect(state.selected == ["a", "b"])
        // ⌘⇧ adds the range to what was selected.
        state = FileSelection.click("e", command: true, shift: true, in: FileSelectionState(selected: ["a"], anchor: "d", cursor: "d"), order: order)
        #expect(state.selected == ["a", "d", "e"])
    }

    @Test("↑ and ↓ move one row, stopping at the ends; ⇧ grows the range; nothing selected starts at an end")
    func keys() {
        var state = FileSelection.move(by: 1, extending: false, in: FileSelectionState(), order: order)
        #expect(state.selected == ["a"])
        #expect(FileSelection.move(by: -1, extending: false, in: FileSelectionState(), order: order).selected == ["e"])
        state = FileSelection.move(by: -1, extending: false, in: state, order: order)
        #expect(state.selected == ["a"], "stops at the top")
        state = FileSelection.move(by: 1, extending: true, in: state, order: order)
        state = FileSelection.move(by: 1, extending: true, in: state, order: order)
        #expect(state.selected == ["a", "b", "c"] && state.anchor == "a" && state.cursor == "c")
        state = FileSelection.move(by: 1, extending: false, in: state, order: order)
        #expect(state.selected == ["d"] && state.anchor == "d")
        #expect(FileSelection.move(by: 1, extending: false, in: FileSelectionState(), order: []) == FileSelectionState())
    }

    @Test("Typing selects the first row whose name starts with it, ignoring case and accents")
    func typeSelect() {
        let rows = [(id: "/w/Alpha", name: "Alpha"), (id: "/w/beta", name: "beta"), (id: "/w/béta2", name: "béta2")]
        #expect(FileSelection.typeSelect("b", rows: rows) == "/w/beta")
        #expect(FileSelection.typeSelect("BETA2", rows: rows) == "/w/béta2")
        #expect(FileSelection.typeSelect("al", rows: rows) == "/w/Alpha")
        #expect(FileSelection.typeSelect("z", rows: rows) == nil)
        #expect(FileSelection.typeSelect("", rows: rows) == nil)
    }

    @Test("Rows that leave the list leave the selection; a right-click outside the selection acts on its row alone")
    func pruneAndContext() {
        let state = FileSelectionState(selected: ["a", "x"], anchor: "x", cursor: "a")
        #expect(FileSelection.pruned(state, to: order) == FileSelectionState(selected: ["a"], anchor: nil, cursor: "a"))
        #expect(FileSelection.contextTargets(clicked: "b", selected: ["a", "b"]) == ["a", "b"])
        #expect(FileSelection.contextTargets(clicked: "c", selected: ["a", "b"]) == ["c"])
    }
}

@Suite("Files: breadcrumb, places, menu title")
struct FileBreadcrumbTests {
    @Test("Segments from the root; a deep path keeps the root, the first folder and the last three")
    func crumbs() {
        #expect(FileBreadcrumb(path: "/users/u1").crumbs.map(\.label) == ["/", "users", "u1"])
        #expect(FileBreadcrumb(path: "/users/u1").crumbs.map(\.path) == ["/", "/users", "/users/u1"])
        let deep = FileBreadcrumb(path: "/a/b/c/d/e/f/g").crumbs
        #expect(deep.map(\.label) == ["/", "a", "…", "e", "f", "g"])
        #expect(deep[2].path.isEmpty)
        #expect(FileBreadcrumb(path: "").crumbs.isEmpty)
    }

    @Test("A typed path: absolute, ~ for home, otherwise inside the open folder; . and .. by name")
    func typedPath() {
        #expect(FileBreadcrumb.resolve("/scratch/u1/run/", from: "/users/u1", home: "/users/u1") == "/scratch/u1/run")
        #expect(FileBreadcrumb.resolve("~", from: "/tmp", home: "/users/u1") == "/users/u1")
        #expect(FileBreadcrumb.resolve("~/runs/../jobs", from: "/tmp", home: "/users/u1") == "/users/u1/jobs")
        #expect(FileBreadcrumb.resolve("data/./set1", from: "/users/u1", home: nil) == "/users/u1/data/set1")
        #expect(FileBreadcrumb.resolve("../../../..", from: "/users/u1", home: nil) == "/")
        #expect(FileBreadcrumb.resolve("  ", from: "/users/u1", home: nil) == nil)
        #expect(FileBreadcrumb.resolve("~", from: "/users/u1", home: nil) == nil, "home not known yet")
        #expect(FileBreadcrumb.resolve("data", from: "", home: nil) == nil, "no folder open")
    }

    @Test("⌘↑ opens the parent; the root has none")
    func parent() {
        #expect(FileBreadcrumb.parent(of: "/users/u1/run") == "/users/u1")
        #expect(FileBreadcrumb.parent(of: "/users") == "/")
        #expect(FileBreadcrumb.parent(of: "/") == nil)
        #expect(FileBreadcrumb.parent(of: "") == nil)
    }

    @Test("The open folder's place is the longest matching prefix")
    func places() {
        let places = [(label: "Home", path: "/users/u1"), (label: "Scratch", path: "/scratch/u1"), (label: "Flash", path: "/scratch/u1/flash")]
        #expect(FilePlaces.current(path: "/users/u1/run", places: places) == "Home")
        #expect(FilePlaces.current(path: "/scratch/u1", places: places) == "Scratch")
        #expect(FilePlaces.current(path: "/scratch/u1/flash/x", places: places) == "Flash")
        #expect(FilePlaces.current(path: "/scratch/u10", places: places) == nil, "a longer sibling is not inside")
        #expect(FilePlaces.current(path: "/tmp", places: places) == nil)
    }

    @Test("The row menu names its item, or how many")
    func menuTitle() {
        #expect(FileListFormat.menuTitle(for: ["results.csv"]) == "results.csv")
        #expect(FileListFormat.menuTitle(for: ["a", "b", "c"]) == "3 items")
    }
}

@Suite("Files: activity line")
struct FileActivityLineTests {
    private func transfer(_ phase: FileActivityLine.Transfer.Phase, upload: Bool = true, done: Int64 = 0, total: Int64? = 100, local: Bool = false) -> FileActivityLine.Transfer {
        FileActivityLine.Transfer(isUpload: upload, phase: phase, transferredBytes: done, totalBytes: total, hasLocalFile: local)
    }

    @Test("Active transfers: what, how many, how far, and Cancel")
    func active() {
        let line = FileActivityLine.make(transfers: [transfer(.running, done: 30), transfer(.running, done: 60), transfer(.waiting, done: 0)], operations: [])
        #expect(line == FileActivityLine(text: "Uploading 3 items · 30 %", action: .cancelTransfers, isFailure: false))
        let mixed = FileActivityLine.make(transfers: [transfer(.running, done: 50), transfer(.running, upload: false, done: 50)], operations: [])
        #expect(mixed?.text == "Uploading 1 · downloading 1 · 50 %")
        // A size not yet known: no percentage rather than a wrong one.
        #expect(FileActivityLine.make(transfers: [transfer(.running, total: nil)], operations: [])?.text == "Uploading 1 item")
    }

    @Test("Operations, failures and finished downloads")
    func others() {
        let deleting = FileActivityLine.Operation(title: "Deleting 12 items permanently", done: 5, total: 12)
        #expect(FileActivityLine.make(transfers: [], operations: [deleting]) == FileActivityLine(text: "Deleting 12 items permanently · 5 of 12", action: .cancelOperation, isFailure: false))
        let both = FileActivityLine.make(transfers: [transfer(.running, done: 10)], operations: [deleting])
        #expect(both?.text == "Deleting 12 items permanently · 5 of 12 · uploading 1 item · 10 %")
        #expect(both?.action == .details)
        let failed = FileActivityLine.make(transfers: [transfer(.failed), transfer(.running, done: 50)], operations: [])
        #expect(failed == FileActivityLine(text: "Uploading 1 item · 50 % · 1 transfer failed", action: .details, isFailure: true))
        let downloaded = FileActivityLine.make(transfers: [transfer(.done, upload: false, local: true), transfer(.done, upload: false, local: true)], operations: [])
        #expect(downloaded == FileActivityLine(text: "Downloaded 2 items", action: .showInFinder, isFailure: false))
        #expect(FileActivityLine.make(transfers: [transfer(.done)], operations: [])?.text == "Uploaded 1 item")
        #expect(FileActivityLine.make(transfers: [transfer(.cancelled)], operations: [])?.text == "Transfer cancelled")
        #expect(FileActivityLine.make(transfers: [], operations: []) == nil)
    }
}

@Suite("One wording for units")
struct UnitWordingTests {
    @Test("Sizes in the storage figures' binary units", arguments: [
        (Int64(0), "0 B"),
        (512, "512 B"),
        (1023, "1,023 B"),
        (1024, "1.0 KiB"),
        (1536, "1.5 KiB"),
        (19_608_371, "18.7 MiB"),
        (104_857_600, "100 MiB"),
        (1_073_689_395, "1.0 GiB"),
        (3_220_000_000, "3.0 GiB")
    ])
    func byteSizes(bytes: Int64, expected: String) {
        #expect(byteSizeText(bytes) == expected)
    }

    @Test("A file's age reads as the rest of the app's ages, then a date")
    func fileAges() {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        #expect(FileDisplay.modifiedText(now.addingTimeInterval(-2 * 3600), now: now) == "2 h ago")
        #expect(FileDisplay.modifiedText(now.addingTimeInterval(-10 * 60), now: now) == "10 min ago")
        #expect(FileDisplay.modifiedText(now.addingTimeInterval(-3 * 86_400), now: now) == "3 d ago")
        #expect(FileDisplay.modifiedText(now.addingTimeInterval(-30), now: now) == "just now")
        // A login node's clock a little ahead: still just now; far ahead stays visible.
        #expect(FileDisplay.modifiedText(now.addingTimeInterval(60), now: now) == "just now")
        #expect(FileDisplay.modifiedText(now.addingTimeInterval(2 * 3600 + 30), now: now) == "in 2 h")
        // Older than a month: the date, no "ago".
        let old = FileDisplay.modifiedText(now.addingTimeInterval(-40 * 86_400), now: now)
        #expect(!old.contains("ago"))
        #expect(old.contains("2026"))
        #expect(FileDisplay.modifiedText(nil, now: now) == missingValuePlaceholder)
        // The listing's age, redrawn every 30 s: no seconds figure.
        #expect(FileDisplay.relativeText(now.addingTimeInterval(-41), now: now) == "just now")
        #expect(FileDisplay.relativeText(now.addingTimeInterval(-90), now: now) == "1 min ago")
    }

    @Test("Durations: one wording, compact in rows")
    func durations() {
        #expect(slurmDurationText(seconds: 23 * 3600 + 21 * 60, compact: true) == "23 h 21")
        #expect(slurmDurationText(seconds: 23 * 3600 + 21 * 60) == "23 h 21 min")
        #expect(slurmDurationText(seconds: 28 * 3600 + 5 * 60, compact: true) == "1 day 4 h")
        #expect(slurmDurationText(seconds: 45, compact: true) == "45 s")
        #expect(JobListFormat.duration(seconds: 3 * 86_400) == "3 days")
    }
}

@Suite("Job memory in binary units")
struct JobMemoryUnitTests {
    @Test("A job's memory reads in GiB and MiB, as storage does")
    func memory() {
        #expect(JobUsageFormat.gigabytes(1434) == "1.4 GiB")
        #expect(JobUsageFormat.gigabytes(512) == "512 MiB")
        #expect(JobUsageFormat.gigabytes(81_920) == "80.0 GiB")
    }
}
