import HPCCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Files tab: a Finder-like browser over ONE cluster's live SSH session.
/// Rendered outside the shared dashboard ScrollView (like the terminal)
/// because the table manages its own scrolling. All state that must survive
/// tab and sidebar switches lives in the session's `FileBrowserModel`; the
/// @State here is transient dialog plumbing only.
///
/// Every place a path is acted on (dialogs, drop target, preview, banners)
/// names the cluster: home is the same /users directory on every cluster,
/// but scratch and flash are not, and an upload or delete aimed at the wrong
/// cluster is exactly the mistake a multi-cluster browser must prevent.
struct FilesDashboard: View {
    @ObservedObject var session: ClusterSession
    @ObservedObject var files: FileBrowserModel
    /// Wired by ClusterDashboardView: switches this cluster's dashboard to
    /// the terminal tab and opens a shell landing in the given directory.
    var onOpenShellAt: (@MainActor (String) -> Void)? = nil
    /// Wired by ClusterDashboardView: switches to the terminal tab and opens
    /// vim on the given file over this cluster's session.
    var onOpenVim: (@MainActor (String) -> Void)? = nil

    /// Opened from the tab row (`FilesTabActions`) and from the context
    /// menu; ClusterDashboardView binds them to its dashboard state.
    @Binding var showNewFolderSheet: Bool
    @Binding var showUploadImporter: Bool
    @State private var renameTarget: RemoteFileEntry?
    @State private var trashCandidates: [RemoteFileEntry] = []
    @State private var showTrashConfirmation = false
    @State private var deleteCandidates: [RemoteFileEntry] = []
    @State private var showDeleteStepOne = false
    @State private var showDeleteStepTwo = false
    @State private var isDropTargeted = false
    /// Where a ⇧-click range starts and where the keys move from; the
    /// selected paths themselves are the browser's `selection`.
    @State private var selectionAnchor: String?
    @State private var selectionCursor: String?
    @State private var listWidth: CGFloat = 0
    @State private var typeSelectBuffer = ""
    @State private var typeSelectTime = Date.distantPast
    @FocusState private var listFocused: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.signInFlow) private var signInFlow

    /// Margin kept free in home when deciding whether a quota copy fits:
    /// a full home quota breaks logins, shells and jobs on every cluster.
    private static let homeSafetyMargin: Int64 = 1_000_000_000

    var body: some View {
        let _ = RenderCounter.tick("FilesDashboard")
        VStack(alignment: .leading, spacing: Spacing.group) {
            navigationRow
            content
            statusRow
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // ContentView keys each cluster's dashboard by cluster id, so this
        // also runs on every sidebar switch to this cluster.
        .onAppear {
            files.reconcileConnectionIdentity()
            openHomeIfFirstVisit()
            // Coming back to the tab: files may have changed in the
            // terminal or under a running job since this was listed.
            files.refreshIfStale()
        }
        .onChange(of: session.isLoggedIn) {
            // A sign-in may be under a new account or host: drop the old
            // identity's folder first. Connecting while the tab is open then
            // lands in Home without an extra click, exactly as opening the
            // tab on a live session does.
            files.reconcileConnectionIdentity()
            openHomeIfFirstVisit()
        }
        .sheet(isPresented: $showNewFolderSheet) {
            NameEntrySheet(
                title: "New Folder",
                prompt: "Create a folder in \(files.currentPath) on \(clusterName)",
                confirmLabel: "Create",
                initialName: ""
            ) { name in
                files.mkdir(name: name)
            }
        }
        .sheet(item: $renameTarget) { entry in
            NameEntrySheet(
                title: "Rename",
                prompt: "Rename “\(entry.name)”",
                confirmLabel: "Rename",
                initialName: entry.name
            ) { name in
                files.rename(entry: entry, to: name)
            }
        }
        .sheet(item: $files.activePreview) { preview in
            FilePreviewSheet(
                files: files,
                activity: files.activity,
                profile: session.profile,
                entry: preview.entry,
                onOpenVim: onOpenVim,
                onOpenPager: { path in
                    openPager(for: path)
                }
            )
        }
        .sheet(isPresented: $files.isTrashPresented) {
            TrashSheet(files: files, trash: files.trash, profile: session.profile)
        }
        .fileImporter(
            isPresented: $showUploadImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result {
                files.upload(urls: urls)
            }
        }
        .confirmationDialog(
            trashDialogTitle,
            isPresented: $showTrashConfirmation,
            titleVisibility: .visible
        ) {
            Button("Move to Trash", role: .destructive) {
                files.trash(entries: trashCandidates)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(trashDialogMessage)
        }
        .confirmationDialog(
            "Copy \(clusterName) items into your shared home quota?",
            isPresented: quotaTrashDialogBinding,
            titleVisibility: .visible,
            presenting: files.pendingQuotaTrash
        ) { pending in
            if quotaCopyBlocker(pending) == nil {
                Button(quotaCopyButtonTitle(pending), role: .destructive) {
                    files.confirmQuotaTrash(pending)
                }
            }
            Button("Delete permanently…", role: .destructive) {
                files.cancelQuotaTrash()
                beginDelete(pending.entries)
            }
            Button("Cancel", role: .cancel) {
                files.cancelQuotaTrash()
            }
        } message: { pending in
            Text(quotaTrashMessage(pending))
        }
        .confirmationDialog(
            "Permanently delete \(FileBrowserModel.itemCount(deleteCandidates.count)) on \(clusterName)?",
            isPresented: $showDeleteStepOne,
            titleVisibility: .visible
        ) {
            Button("Continue…", role: .destructive) {
                showDeleteStepTwo = true
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "This skips the server-side trash (\(RemoteFileService.trashDirectoryName)). "
                    + "You will be asked to confirm once more."
            )
        }
        .confirmationDialog(
            "This cannot be undone",
            isPresented: $showDeleteStepTwo,
            titleVisibility: .visible
        ) {
            Button(
                "Delete \(FileBrowserModel.itemCount(deleteCandidates.count)) permanently",
                role: .destructive
            ) {
                files.deleteForever(entries: deleteCandidates)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(deleteStepTwoMessage)
        }
    }

    private var clusterName: String {
        session.displayName
    }

    private func openHomeIfFirstVisit() {
        if !files.hasLoadedOnce, !files.isLoading, session.isLoggedIn {
            files.openHome()
        }
    }

    /// Files preview → terminal: pages the file from its end with less
    /// over this cluster's session. The path is untrusted listing data and
    /// is single-quoted before interpolation.
    private func openPager(for path: String) {
        withAnimation(AppMotion.tabSwitch) {
            session.dashboard.selectedTab = .terminal
        }
        session.terminals.open(
            command: "less +G -- \(SSHTerminalCommand.shellQuote(path))",
            title: "less \((path as NSString).lastPathComponent)",
            settings: session.settings
        )
    }

    // MARK: Header actions

    // MARK: Toolbar

    /// Back and forward, the places menu and the breadcrumb, then the
    /// filter, hidden files and reload. ⌘[ and ⌘] go back and forward, ⌘↑
    /// to the enclosing folder, ⌘L types a path.
    private var navigationRow: some View {
        HStack(spacing: Spacing.item) {
            ControlGroup {
                Button {
                    files.goBack()
                } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(!files.canGoBack)
                .keyboardShortcut("[", modifiers: .command)
                .help("Back (⌘[)")
                .accessibilityLabel("Back")

                Button {
                    files.goForward()
                } label: {
                    Image(systemName: "chevron.right")
                }
                .disabled(!files.canGoForward)
                .keyboardShortcut("]", modifiers: .command)
                .help("Forward (⌘])")
                .accessibilityLabel("Forward")
            }
            .fixedSize()

            FilesLocationBar(path: files.currentPath, places: files.shortcuts) { path in
                files.navigate(to: path)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            searchField

            Toggle(isOn: $files.showHidden) {
                Image(systemName: files.showHidden ? "eye" : "eye.slash")
            }
            .toggleStyle(.button)
            .help(files.showHidden ? "Hide hidden files" : "Show hidden files")
            .accessibilityLabel("Show hidden files")

            Button {
                files.refreshCurrent()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .disabled(files.currentPath.isEmpty || files.isLoading)
            .help("Reload the listing")
            .accessibilityLabel("Reload the listing")
        }
        .background {
            // ⌘↑, as in Finder: the enclosing folder.
            Button("Enclosing Folder") {
                if let parent = FileBreadcrumb.parent(of: files.currentPath) {
                    files.navigate(to: parent)
                }
            }
            .keyboardShortcut(.upArrow, modifiers: .command)
            .disabled(FileBreadcrumb.parent(of: files.currentPath) == nil)
            .opacity(0)
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
        }
    }

    private var searchField: some View {
        HStack(spacing: Spacing.iconToLabel) {
            Image(systemName: "magnifyingglass")
                .font(AppFont.caption)
                .foregroundStyle(AppColor.textSecondary)
            TextField("Filter", text: $files.filterText)
                .textFieldStyle(.plain)
                .font(AppFont.body)
                .frame(width: 140)
                .onExitCommand {
                    files.filterText = ""
                }
            if files.isAwaitingServerFilter {
                ProgressView()
                    .controlSize(.mini)
                    .accessibilityLabel("Searching the whole folder")
            }
            if !files.filterText.isEmpty {
                Button {
                    files.filterText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(AppFont.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(AppColor.textSecondary)
                .accessibilityLabel("Clear filter")
            }
        }
        .chipSurface(horizontal: Spacing.item, vertical: Spacing.tight)
        .help(
            files.listing?.truncated == true
                ? "Filter searches the whole folder on \(clusterName), not just the entries shown"
                : "Filter the entries shown by name"
        )
        .accessibilityLabel("Filter listing")
    }

    // MARK: Main content

    @ViewBuilder
    private var content: some View {
        if !files.hasLoadedOnce && !files.isLoading {
            EmptyStateView(content: FilesEmptyState.make(
                clusterName: session.displayName,
                isLoggedIn: session.isLoggedIn,
                spaces: spacesSummary,
                sharingNote: FilesEmptyState.sharingNote(for: session.profile)
            )) { action in
                switch action {
                case .connect:
                    signInFlow?.connect([session.id])
                default:
                    files.openHome()
                }
            }
        } else {
            listArea
        }
    }

    private var listArea: some View {
        fileList
            .overlay {
                if files.isLoading && !files.isAwaitingServerFilter {
                    loadingOverlay
                } else if files.visibleEntries.isEmpty {
                    emptyListingOverlay
                }
            }
            .overlay {
                if isDropTargeted {
                    dropOverlay
                }
            }
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                handleDrop(providers)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The listing in the Jobs list's family: a pinned header that sorts,
    /// rows at explicit column widths, Finder's selection rules
    /// (`FileSelection`) and keys: ↑ ↓ (⇧ grows the range), Return opens as
    /// a double-click does, typing selects by name, Delete moves to the
    /// trash, Esc clears the selection.
    private var fileList: some View {
        let entries = files.visibleEntries
        let layout = FileListLayout(width: listWidth)
        let selected = files.selection
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    Section {
                        ForEach(entries) { entry in
                            row(entry, layout: layout, isSelected: selected.contains(entry.id))
                        }
                    } header: {
                        FileListHeaderRow(layout: layout, sort: sortBinding)
                            .background(AppColor.windowBackground)
                    }
                }
                .background {
                    GeometryReader { geometry in
                        Color.clear.preference(key: FileListWidthKey.self, value: geometry.size.width)
                    }
                }
            }
            .onPreferenceChange(FileListWidthKey.self) { width in
                if abs(width - listWidth) >= 1 {
                    listWidth = width
                }
            }
            .contextMenu {
                contextMenuItems(for: [])
            }
            .focusable()
            .focused($listFocused)
            .focusEffectDisabled()
            .onMoveCommand { direction in
                let step: Int
                switch direction {
                case .up: step = -1
                case .down: step = 1
                default: return
                }
                let moved = FileSelection.move(by: step, extending: NSEvent.modifierFlags.contains(.shift), in: selectionState, order: order)
                apply(moved)
                if let cursor = moved.cursor {
                    proxy.scrollTo(cursor)
                }
            }
            .onKeyPress(.return) {
                openSelection()
                return .handled
            }
            .onKeyPress(characters: .alphanumerics.union(.punctuationCharacters), phases: .down) { press in
                guard press.modifiers.isDisjoint(with: [.command, .control, .option]) else {
                    return .ignored
                }
                let now = Date()
                typeSelectBuffer = now.timeIntervalSince(typeSelectTime) < 1 ? typeSelectBuffer + press.characters : press.characters
                typeSelectTime = now
                if let id = FileSelection.typeSelect(typeSelectBuffer, rows: files.visibleEntries.map { (id: $0.id, name: $0.name) }) {
                    apply(FileSelectionState(selected: [id], anchor: id, cursor: id))
                    proxy.scrollTo(id)
                }
                return .handled
            }
            .onCommand(#selector(NSResponder.selectAll(_:))) {
                apply(FileSelectionState(selected: Set(order), anchor: order.first, cursor: order.last))
            }
            .onDeleteCommand {
                beginTrash(files.selectedEntries)
            }
            .onExitCommand {
                apply(FileSelectionState())
            }
        }
    }

    private func row(_ entry: RemoteFileEntry, layout: FileListLayout, isSelected: Bool) -> some View {
        FileListRowView(
            entry: entry,
            layout: layout,
            isSelected: isSelected,
            isFocused: listFocused,
            isPending: files.pendingPaths.contains(entry.path)
        )
        .equatable()
        .id(entry.id)
        .onTapGesture(count: 2) {
            openEntries([entry])
        }
        .simultaneousGesture(TapGesture().onEnded {
            let flags = NSEvent.modifierFlags
            apply(FileSelection.click(entry.id, command: flags.contains(.command), shift: flags.contains(.shift), in: selectionState, order: order))
            listFocused = true
        })
        .contextMenu {
            contextMenuItems(for: FileSelection.contextTargets(clicked: entry.id, selected: files.selection))
        }
        .accessibilityAction {
            apply(FileSelectionState(selected: [entry.id], anchor: entry.id, cursor: entry.id))
            openEntries([entry])
        }
    }

    private var order: [String] {
        files.visibleEntries.map(\.id)
    }

    private var selectionState: FileSelectionState {
        FileSelectionState(selected: files.selection, anchor: selectionAnchor, cursor: selectionCursor)
    }

    private func apply(_ state: FileSelectionState) {
        if files.selection != state.selected {
            files.selection = state.selected
        }
        selectionAnchor = state.anchor
        selectionCursor = state.cursor
    }

    /// Return opens the one selected item, as a double-click does.
    private func openSelection() {
        let targets = files.selectedEntries
        if targets.count == 1 {
            openEntries(targets)
        }
    }

    private var sortBinding: Binding<FileListSort> {
        Binding(
            get: { FileListSort(files.sortOrder) },
            set: { files.sortOrder = $0.comparators }
        )
    }

    private var loadingOverlay: some View {
        HStack(spacing: Spacing.item) {
            ProgressView()
                .controlSize(.small)
            Text("Listing \(files.currentPath) on \(clusterName)")
                .font(AppFont.caption)
                .foregroundStyle(AppColor.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, Spacing.group)
        .padding(.vertical, Spacing.item)
        .materialBackground(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
        .transition(.opacity)
        .accessibilityLabel("Loading \(clusterName) directory listing")
    }

    private var emptyListingOverlay: some View {
        ContentUnavailableView(
            emptyTitle,
            systemImage: files.filterText.isEmpty ? "folder" : "magnifyingglass",
            description: Text(emptySubtitle)
        )
        .allowsHitTesting(false)
    }

    /// A capped listing only holds the first entries, so "No matches" is
    /// only ever stated once the server has searched the whole folder.
    private var emptyTitle: String {
        if files.filterText.isEmpty {
            return "This folder is empty"
        }
        if files.isAwaitingServerFilter, let listing = files.listing {
            return "Searching all \(listing.totalCount.formatted()) entries…"
        }
        return "No matches for “\(files.filterText)”"
    }

    private var emptySubtitle: String {
        if files.filterText.isEmpty {
            return "Drop files here to upload them, or create a folder."
        }
        if files.isAwaitingServerFilter {
            return "This folder has more entries than are shown, so the filter searches it on \(clusterName)."
        }
        if let listing = files.listing, !listing.filter.isEmpty {
            return "Searched every entry in this folder on \(clusterName). Try a different filter, or clear it."
        }
        return "Try a different filter, or clear it to see everything."
    }

    /// The drop target, in the system accent colour as macOS marks one.
    private var dropOverlay: some View {
        RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
            .fill(Color.accentColor.opacity(Opacity.selection))
            .overlay {
                RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(Opacity.dimmed), style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
            }
            .overlay {
                VStack(spacing: Spacing.iconToLabel) {
                    Image(systemName: "square.and.arrow.down.on.square")
                        .font(AppSymbol.emptyState)
                    Text("Drop to upload to \(files.currentPath) on \(clusterName)")
                        .font(AppFont.bodyEmphasised)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .foregroundStyle(Color.accentColor.legibleText(in: colorScheme))
                .padding(Spacing.groupLarge)
                .materialBackground(.regularMaterial, in: RoundedRectangle(cornerRadius: Radius.group, style: .continuous))
            }
            .allowsHitTesting(false)
            .transition(.opacity)
    }

    // MARK: Footer

    /// The footer's item count. A capped listing says so in orange, and that
    /// line is the only sign the folder holds more than is shown, so it uses
    /// the legible text shade: a plain system orange caption measures about
    /// 2:1 on the light window background (and plain `.secondary` about 4:1).
    nonisolated static func itemsSummaryColor(truncated: Bool, in scheme: ColorScheme) -> Color {
        truncated ? Color.orange.legibleText(in: scheme) : AppColor.textSecondary
    }

    /// One strip at the page's bottom: what the listing holds on the left,
    /// file activity and the latest message on the right
    /// (`FilesActivityStatus`).
    private var statusRow: some View {
        HStack(spacing: Spacing.group) {
            if files.listing != nil {
                Text(itemsSummary)
                    .font(AppFont.caption.monospacedDigit())
                    .foregroundStyle(Self.itemsSummaryColor(truncated: files.listing?.truncated == true, in: colorScheme))
                    .lineLimit(1)
                    .layoutPriority(1)
                    .help(itemsHelp)
            }

            if let listedAt = files.listedAt {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    Text("listed \(FileDisplay.relativeText(listedAt, now: context.date))")
                        .font(AppFont.caption)
                        .foregroundStyle(AppColor.textSecondary.legibleText(in: colorScheme))
                }
                .help("When this listing was fetched from \(clusterName). Refresh to update it.")
            }

            if let listing = files.listing,
               !listing.resolvedPath.isEmpty,
               listing.resolvedPath != listing.requestedPath {
                Text("resolves to \(listing.resolvedPath)")
                    .font(AppFont.identifier)
                    .foregroundStyle(AppColor.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if let usage = files.diskUsageResult {
                diskUsageChip(usage)
            }

            Spacer(minLength: Spacing.item)

            // A message gives way to the counts and truncates (its full
            // text is one click away); the activity line keeps its action.
            FilesActivityStatus(
                activity: files.activity,
                banner: files.banner,
                onBannerAction: { files.perform($0) },
                onDismissBanner: { files.dismissBanner() }
            )
            .frame(minWidth: 160, alignment: .trailing)
        }
        .frame(minHeight: 20)
    }

    /// Counts that never pretend a capped listing is complete.
    private var itemsSummary: String {
        guard let listing = files.listing else {
            return FileBrowserModel.itemCount(0)
        }
        let shown = files.visibleEntries.count
        let selected = files.selection.count
        var text: String
        if files.isAwaitingServerFilter {
            let total = listing.filter.isEmpty ? listing.totalCount : max(listing.totalCount, listing.matchedCount)
            text = "Searching all \(total.formatted()) entries on \(clusterName)…"
        } else if listing.truncated {
            if listing.filter.isEmpty {
                text = "Showing \(shown.formatted()) of \(listing.totalCount.formatted()) — type in Filter to search all"
            } else {
                text = "Showing \(shown.formatted()) of \(listing.matchedCount.formatted()) matches"
            }
        } else if !files.filterText.isEmpty {
            let total = listing.filter.isEmpty ? listing.entries.count : listing.totalCount
            text = "\(shown.formatted()) of \(FileBrowserModel.itemCount(total))"
        } else {
            text = FileBrowserModel.itemCount(shown)
        }
        if selected > 0 {
            text += " (\(selected) selected)"
        }
        return text
    }

    private var itemsHelp: String {
        guard let listing = files.listing, listing.truncated else {
            return "Entries in this folder"
        }
        return "Only the first \(RemoteFileService.entryCap.formatted()) entries (folders first, then by name) are "
            + "listed. Typing in Filter searches all \(listing.totalCount.formatted()) on \(clusterName)."
    }

    private func diskUsageChip(_ usage: FileBrowserModel.DiskUsageResult) -> some View {
        HStack(spacing: Spacing.iconToLabel) {
            if usage.isPending {
                ProgressView()
                    .controlSize(.mini)
            } else {
                Image(systemName: "internaldrive")
                    .font(AppFont.caption)
            }
            Text("\((usage.path as NSString).lastPathComponent): \(usage.summary)")
                .font(AppFont.caption.monospacedDigit())
                .lineLimit(1)
                .truncationMode(.middle)
            Button {
                files.dismissDiskUsage()
            } label: {
                Image(systemName: "xmark")
                    .font(AppSymbol.control)
                    .imageScale(.small)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss folder size")
        }
        .foregroundStyle(AppColor.textSecondary)
        .chipSurface(horizontal: Spacing.item, vertical: Spacing.tight)
        .help(usage.path)
        .transition(.opacity)
    }

    // MARK: Context menu / actions

    /// Right-clicking inside the current selection acts on all of it;
    /// right-clicking elsewhere acts on the clicked row only.
    private func contextTargets(for ids: Set<RemoteFileEntry.ID>) -> [RemoteFileEntry] {
        files.entries(withIDs: ids)
    }

    @ViewBuilder
    private func contextMenuItems(for ids: Set<RemoteFileEntry.ID>) -> some View {
        let targets = contextTargets(for: ids)
        if targets.isEmpty {
            Button("Refresh") {
                files.refreshCurrent()
            }
            Button("New Folder…") {
                showNewFolderSheet = true
            }
            if !files.currentPath.isEmpty {
                Button("Open Shell Here") {
                    onOpenShellAt?(files.currentPath)
                }
                .disabled(onOpenShellAt == nil)
            }
        } else if targets.contains(where: \.nameIsLossy) {
            Text(FileListFormat.menuTitle(for: targets.map(\.name)))
            Divider()
            Button("Copy Path") {
                if let entry = targets.first {
                    copyPath(entry)
                }
            }
            Text("Name is not valid UTF-8 — rename it in the Terminal")
        } else {
            let actionable = targets.filter { !files.isPending($0) }
            // What the menu acts on: a right-click does not select the row.
            Text(FileListFormat.menuTitle(for: targets.map(\.name)))
            Divider()
            Button("Open") {
                openEntries(targets)
            }
            if targets.count == 1, let entry = targets.first {
                if entry.isPreviewable {
                    Button("Preview") {
                        files.preview(entry: entry)
                    }
                }
                // Trash runs are managed in the Trash sheet: a renamed run
                // (or .aire-trash folder) would only show there as missing
                // until it is renamed back.
                if !RemoteFileService.isInsideTrash(entry.path) {
                    Button("Rename…") {
                        renameTarget = entry
                    }
                    .disabled(actionable.isEmpty)
                }
                Button("Copy Path") {
                    copyPath(entry)
                }
                if entry.isDirectoryLike {
                    Button("Folder Size") {
                        files.requestDiskUsage(for: entry)
                    }
                    Button("Open Shell Here") {
                        onOpenShellAt?(entry.path)
                    }
                    .disabled(onOpenShellAt == nil)
                }
            }
            if targets.contains(where: \.isDownloadable) {
                Button("Download") {
                    files.download(entries: targets)
                }
            }
            Divider()
            if !targets.contains(where: { RemoteFileService.isInsideTrash($0.path) }) {
                Button("Move to Trash", role: .destructive) {
                    beginTrash(targets)
                }
                .disabled(actionable.isEmpty)
            }
            Button("Delete Permanently…", role: .destructive) {
                beginDelete(targets)
            }
            .disabled(actionable.isEmpty)
        }
    }

    private func openEntries(_ entries: [RemoteFileEntry]) {
        guard let entry = entries.first else {
            return
        }
        if entry.isNavigable {
            files.navigate(to: entry.path)
        } else if entry.isPreviewable {
            files.preview(entry: entry)
        } else {
            files.showInfo("“\(entry.name)” is a pipe, socket or device — there is nothing to open.")
        }
    }

    private func copyPath(_ entry: RemoteFileEntry) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(entry.path, forType: .string)
        files.showInfo("Copied the \(clusterName) path \(entry.path) to the clipboard")
    }

    /// Rows with a mutation already in flight are left out, so a second
    /// Delete cannot start another trash of items that are still moving.
    private func beginTrash(_ entries: [RemoteFileEntry]) {
        let targets = entries.filter { !files.isPending($0) }
        guard !targets.isEmpty else {
            return
        }
        if targets.contains(where: { RemoteFileService.isInsideTrash($0.path) }) {
            // Same refusal (and wording) as the model, before any dialog.
            files.trash(entries: targets)
            return
        }
        trashCandidates = targets
        showTrashConfirmation = true
    }

    private func beginDelete(_ entries: [RemoteFileEntry]) {
        let targets = entries.filter { !files.isPending($0) }
        guard !targets.isEmpty else {
            return
        }
        deleteCandidates = targets
        showDeleteStepOne = true
    }

    private var trashDialogTitle: String {
        if trashCandidates.count == 1, let first = trashCandidates.first {
            return "Move “\(first.name)” to trash?"
        }
        return "Move \(trashCandidates.count) items to trash?"
    }

    /// Multi-item confirmations name what they act on — the selection may
    /// include rows scrolled away or (before pruning) filtered out, so the
    /// count alone is not enough to know what is being trashed.
    private var trashDialogMessage: String {
        let note = trashLocationNote
        guard trashCandidates.count > 1 else {
            return note
        }
        var names = trashCandidates.prefix(5).map(\.name).joined(separator: ", ")
        if trashCandidates.count > 5 {
            names += ", …"
        }
        return "\(names)\n\(note)"
    }

    /// Where trashed items go, and what they keep costing. Home is one NFS
    /// export shared by every cluster, so the home trash is the same folder
    /// everywhere; everything else is trashed beside itself on its own
    /// filesystem (a rename, never a copy), which keeps counting toward that
    /// filesystem's quota. Clusters whose snapshot reports Lustre PROJECT
    /// quotas (Calder scratch and flash) get that called out by name: the
    /// project quota follows the data, not the folder it sits in.
    private var trashLocationNote: String {
        let trash = RemoteFileService.trashDirectoryName
        var note = "Items move to a \(trash) folder; restore or empty them from Trash in the Files toolbar. "
            + "Home items go to \(RemoteFileService.homeTrashDisplayPath) — one folder seen from "
            + "\(FileBrowserModel.sharedHomeClusterList), because home is shared. "
            + "Items elsewhere are moved, never copied, into a \(trash) folder beside them "
            + "and keep using that filesystem's quota until you empty the trash."
        let projectQuotaSpaces = (session.snapshot?.sortedStorage ?? [])
            .filter { $0.quotaType == "lustre-project" }
            .map(\.label)
        if !projectQuotaSpaces.isEmpty {
            let spaces = ListFormatter.localizedString(byJoining: projectQuotaSpaces)
            let quota = projectQuotaSpaces.count == 1
                ? "has a Lustre project quota, which counts"
                : "have Lustre project quotas, which count"
            note += " On \(clusterName), \(spaces) \(quota) trashed data too."
        }
        return note
    }

    private var deleteStepTwoMessage: String {
        var names = deleteCandidates.prefix(5).map(\.name).joined(separator: ", ")
        if deleteCandidates.count > 5 {
            names += ", …"
        }
        return "On \(clusterName): \(names)"
    }

    /// Presents the quota-copy confirmation whenever the model parks a trash
    /// request; dismissal (Escape / click outside) cancels it. Button
    /// actions use the dialog's `presenting` value, so this setter clearing
    /// the model state can never race them.
    private var quotaTrashDialogBinding: Binding<Bool> {
        Binding(
            get: { files.pendingQuotaTrash != nil },
            set: { isPresented in
                if !isPresented {
                    files.cancelQuotaTrash()
                }
            }
        )
    }

    /// Why the copy cannot be offered, or nil when it fits in home with a
    /// safety margin to spare.
    private func quotaCopyBlocker(_ pending: FileBrowserModel.PendingQuotaTrash) -> String? {
        guard let bytes = pending.bytes else {
            return "Their size could not be measured in time, so copying them into home is not offered."
        }
        guard let available = files.homeAvailableBytes else {
            return "Home's free space is unknown until the next refresh, so copying \(FileDisplay.byteText(bytes)) is not offered."
        }
        if bytes > available - Self.homeSafetyMargin {
            return "\(FileDisplay.byteText(bytes)) would not fit in the \(FileDisplay.byteText(max(0, available))) "
                + "free in home (with \(FileDisplay.byteText(Self.homeSafetyMargin)) kept spare)."
        }
        return nil
    }

    private func quotaCopyButtonTitle(_ pending: FileBrowserModel.PendingQuotaTrash) -> String {
        guard let bytes = pending.bytes else {
            return "Copy to Home Trash"
        }
        return "Copy \(FileDisplay.byteText(bytes)) to Home Trash"
    }

    private func quotaTrashMessage(_ pending: FileBrowserModel.PendingQuotaTrash) -> String {
        let count = pending.affectedPaths.count
        let items = FileBrowserModel.itemCount(count)
        var paths = pending.affectedPaths.prefix(3).joined(separator: "\n")
        if count > 3 {
            paths += "\n…"
        }
        let size = pending.bytes.map { " (\(FileDisplay.byteText($0)))" } ?? ""
        var message = "No \(RemoteFileService.trashDirectoryName) folder could be created beside "
            + "\(items)\(size) on \(clusterName). Moving to trash would copy that data into "
            + "\(RemoteFileService.homeTrashDisplayPath), which counts against your home quota — "
            + "one quota shared by \(FileBrowserModel.sharedHomeClusterList)."
        if let blocker = quotaCopyBlocker(pending) {
            message += " \(blocker) You can skip the trash and delete permanently instead."
        } else {
            message += " You can copy anyway (it runs in the background and can be cancelled), "
                + "or skip the trash and delete permanently."
        }
        return message + "\n\(paths)"
    }

    /// "home, scratch, and flash" for the first-visit state: the spaces this
    /// cluster actually reported (its location shortcuts), falling back to
    /// the volumes its profile always collects. An optional space, such as
    /// a flash area with no personal directory yet, is named only once the
    /// snapshot shows it exists.
    private var spacesSummary: String {
        var labels = files.shortcuts.map { $0.label.lowercased() }
        if labels.isEmpty {
            labels = session.profile.storage.filter { !$0.optional }.map { $0.label.lowercased() }
        }
        return labels.isEmpty ? "home" : ListFormatter.localizedString(byJoining: labels)
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard !files.currentPath.isEmpty else {
            return false
        }
        var handled = false
        // Local capture: the provider completion runs off the main actor, so
        // it must not touch the view's main-actor-isolated property.
        let browser = files
        for provider in providers where provider.canLoadObject(ofClass: URL.self) {
            handled = true
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url, url.isFileURL else {
                    return
                }
                Task { @MainActor in
                    browser.upload(urls: [url])
                }
            }
        }
        return handled
    }
}

// MARK: - Display helpers

/// Formatting is main-actor-only so the shared formatters need no locking.
@MainActor
enum FileDisplay {
    static func sizeText(_ entry: RemoteFileEntry) -> String {
        guard entry.kind != .directory, let size = entry.size, size >= 0 else {
            return missingValuePlaceholder
        }
        return byteSizeText(size)
    }

    /// The app's relative wording ("10 min ago", "2 h ago", "3 d ago")
    /// for the last month, then the date ("12 Mar 2025"). A file written
    /// moments ago on a login node whose clock runs a little ahead is "just
    /// now"; a larger future offset is real information and stays visible
    /// ("in 2 h").
    nonisolated static func modifiedText(_ date: Date?, now: Date = Date()) -> String {
        guard let date else {
            return missingValuePlaceholder
        }
        let age = now.timeIntervalSince(date)
        if age < 0 {
            return age > -300 ? "just now" : SlurmTimestamp.distanceText(to: date, now: now)
        }
        if age < 30 * 86_400 {
            return SlurmTimestamp.ageText(from: date, now: now, minutesOnly: true)
        }
        return date.formatted(.dateTime.day().month(.abbreviated).year())
    }

    static func modifiedTooltip(_ date: Date?) -> String {
        guard let date else {
            return "Modification time unavailable"
        }
        return date.formatted(date: .abbreviated, time: .standard)
    }

    /// "just now" for the first minute, then "2 min ago": the app's one
    /// wording, redrawn every 30 s.
    nonisolated static func relativeText(_ date: Date, now: Date) -> String {
        SlurmTimestamp.ageText(from: date, now: now, minutesOnly: true)
    }

    /// Bytes in the storage figures' binary units (`byteSizeText`).
    static func byteText(_ bytes: Int64) -> String {
        byteSizeText(bytes)
    }

    /// "12.3 MiB/s".
    static func rateText(_ bytesPerSecond: Double) -> String {
        byteSizeText(Int64(bytesPerSecond.rounded())) + "/s"
    }
}

// MARK: - Name entry sheet (rename / new folder)

private struct NameEntrySheet: View {
    let title: String
    let prompt: String
    let confirmLabel: String
    let initialName: String
    let onSubmit: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var name: String

    init(
        title: String,
        prompt: String,
        confirmLabel: String,
        initialName: String,
        onSubmit: @escaping (String) -> Void
    ) {
        self.title = title
        self.prompt = prompt
        self.confirmLabel = confirmLabel
        self.initialName = initialName
        self.onSubmit = onSubmit
        _name = State(initialValue: initialName)
    }

    private var validationMessage: String? {
        FileBrowserModel.validateName(name)
    }

    private var isUnchangedRename: Bool {
        !initialName.isEmpty && name.trimmingCharacters(in: .whitespacesAndNewlines) == initialName
    }

    private var canSubmit: Bool {
        validationMessage == nil && !isUnchangedRename
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.groupLarge) {
            Text(title)
                .font(AppFont.sectionTitle)
            Text(prompt)
                .font(AppFont.caption)
                .foregroundStyle(AppColor.textSecondary)
                .lineLimit(2)
                .truncationMode(.middle)

            TextField("Name", text: $name)
                .textFieldStyle(.roundedBorder)
                .font(AppFont.identifier)
                .onSubmit {
                    submit()
                }

            if let validationMessage, !name.isEmpty {
                Label(validationMessage, systemImage: "exclamationmark.triangle")
                    .font(AppFont.caption)
                    .foregroundStyle(Color.orange.legibleText(in: colorScheme))
            }

            HStack {
                Spacer()
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button(confirmLabel) {
                    submit()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!canSubmit)
            }
        }
        .padding(Spacing.pageMargin)
        .frame(width: 380)
        .background(DashboardBackdrop())
        .pageRoot()
    }

    private func submit() {
        guard canSubmit else {
            return
        }
        onSubmit(name.trimmingCharacters(in: .whitespacesAndNewlines))
        dismiss()
    }
}

