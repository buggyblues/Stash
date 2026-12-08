import Combine
import Foundation
import StashCore

/// Serialize panel reads and skip superseded work before it enters SQLite.
private actor PanelReader {
    let repository: Repository

    init(_ repository: Repository) {
        self.repository = (try? repository.makePanelReader()) ?? repository
    }

    func items(_ options: GetItemsOptions) throws -> [ClipboardItem] {
        try Task.checkCancellation()
        return try repository.getItems(options: options)
    }

    func item(_ id: String) throws -> ClipboardItem? {
        try Task.checkCancellation()
        return try repository.getItemById(id)
    }

    struct Sidebar: Sendable {
        var starred: Int
        var types: [String: Int]
        var sources: [SourceApp]
        var tags: [TagWithCount]
    }

    func sidebar(_ options: ContentTypeCountsOptions) throws -> Sidebar {
        try Task.checkCancellation()
        return try Sidebar(starred: repository.getStarredCount(),
                           types: repository.getContentTypeCounts(options: options),
                           sources: repository.getSourceApps(),
                           tags: repository.listTagsWithCounts())
    }
}

/// Provides stable row IDs and indices without copying every item on selection changes.
struct IndexedClipboardItems: RandomAccessCollection {
    let items: [ClipboardItem]
    var startIndex: Int { items.startIndex }
    var endIndex: Int { items.endIndex }
    subscript(index: Int) -> (offset: Int, element: ClipboardItem) { (index, items[index]) }
}

struct PanelPayloadVersion: Hashable, Sendable {
    let id: String
    let hash: String
}

extension ClipboardItem {
    var panelPayloadVersion: PanelPayloadVersion {
        PanelPayloadVersion(id: id, hash: contentHash)
    }
}

/// The displayed panel state is confined to the main actor.
@MainActor
public final class PanelViewModel: ObservableObject {
    // MARK: - List state

    @Published public var items: [ClipboardItem] = []
    @Published public var itemsRevision = 0
    @Published public var selectedIndex = 0
    @Published public var searchQuery = ""
    @Published public var hasMore = true
    @Published public var isLoadingMore = false
    @Published private(set) var isRefreshingRows = false
    @Published public var starredCount = 0

    // MARK: - Filters

    @Published public var filterType: String?
    @Published public var leftFilter: LeftFilter = .all
    @Published public var sourceAppFilter: String?
    @Published public var sortBy: SortBy = .recent

    // MARK: - Collapsed regions

    @Published public var previewCollapsed = false
    @Published public var filtersCollapsed = false
    @Published public var tagBarCollapsed = false
    @Published public var typeFilterCollapsed = false
    @Published public var sourceAppFilterCollapsed = false

    // MARK: - Queue & multi selection

    @Published public var sequenceQueue: [ClipboardItem] = []
    @Published public var selectedItems: Set<String> = []

    // MARK: - Related data

    @Published public var tags: [TagWithCount] = []
    @Published public var sourceApps: [SourceApp] = []
    @Published public var typeCounts: [String: Int] = [:]

    // MARK: - Transient UI state

    @Published public var previewItemId: String?
    @Published public var editingItemId: String?
    @Published public var tagPickerItemId: String?
    @Published public var tagPickerQuery = ""
    @Published public var tagPickerCursor = 0
    /// The tag slugs currently applied to the item the picker was opened for.
    @Published public var appliedTagSlugs: Set<String> = []
    @Published public var isVisible = false {
        didSet { if !isVisible { pendingPasteOptions = nil } }
    }
    /// Set while an inline title editor is open. The editor consumes the
    /// Enter and Escape keys before the panel handles them.
    @Published public var isEditingTitle = false
    /// Set when a clipboard item was captured while the panel was hidden. The
    /// list is reloaded the next time the panel becomes visible so that the
    /// active filters are applied again.
    @Published public var hasPendingReload = false

    // MARK: - Dependencies

    private let repository: Repository
    private var pendingContentRequests: [PanelPayloadVersion: Task<String?, Never>] = [:]
    private let reader: PanelReader
    private var listTask: Task<Void, Never>?
    private var sidebarTask: Task<Void, Never>?
    private var pageTask: Task<Void, Never>?
    private var displayedOptions: GetItemsOptions?
    private var pendingPasteOptions: GetItemsOptions?

    var indexedItems: IndexedClipboardItems { IndexedClipboardItems(items: items) }
    var hasCurrentResults: Bool { !isRefreshingRows && displayedOptions == listOptions }

    /// The database the panel reads from.
    public var database: Repository { repository }

    /// Called when an item should be pasted into the previously active app.
    public var onPaste: ((ClipboardItem) -> Void)?
    /// Called when the panel should close.
    public var onHide: (() -> Void)?
    /// Called when the filter selection changed and the widget should follow.
    public var onFilterChanged: (() -> Void)?
    public var onDataChanged: (() -> Void)?

    public init(repository: Repository) {
        self.repository = repository
        reader = PanelReader(repository)
    }

    // MARK: - Derived state

    public var selectedItem: ClipboardItem? {
        guard items.indices.contains(selectedIndex) else { return nil }
        return items[selectedIndex]
    }

    public var isQueueActive: Bool { !sequenceQueue.isEmpty }

    public func isItemSelected(_ id: String) -> Bool { selectedItems.contains(id) }

    public func isItemInQueue(_ id: String) -> Bool { sequenceQueue.contains { $0.id == id } }

    public func queuePosition(for id: String) -> Int {
        (sequenceQueue.firstIndex { $0.id == id } ?? -1) + 1
    }

    // MARK: - Loading

    private var listOptions: GetItemsOptions {
        GetItemsOptions(limit: 50, contentType: filterType, leftFilter: leftFilter,
                        sourceApp: sourceAppFilter, sortBy: sortBy,
                        includeContent: false, searchQuery: searchQuery)
    }

    public func loadItems() {
        if hasPendingReload { hasPendingReload = false }
        reloadRows()
        refreshSidebar()
    }

    private func reloadRows(selectionID: String? = nil, fallbackIndex: Int = 0) {
        listTask?.cancel()
        if !isRefreshingRows { isRefreshingRows = true }
        pageTask?.cancel()
        pageTask = nil
        if isLoadingMore { isLoadingMore = false }
        let options = listOptions
        if pendingPasteOptions != options { pendingPasteOptions = nil }
        listTask = Task { [weak self, reader] in
            do {
                let fetched = try await reader.items(options)
                guard !Task.isCancelled, let self else { return }
                // A sync import can replace the payload while retaining the item ID.
                let loaded = Dictionary(self.items.lazy.filter { !$0.content.isEmpty }
                    .map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                self.displayedOptions = options
                self.items = fetched.map { item in
                    guard let old = loaded[item.id], old.contentHash == item.contentHash else { return item }
                    var copy = item
                    copy.content = old.content
                    return copy
                }
                self.itemsRevision += 1
                self.hasMore = fetched.count == options.limit
                self.selectedItems.formIntersection(self.items.map(\.id))
                let index = selectionID.flatMap { id in self.items.firstIndex { $0.id == id } }
                self.setSelectedIndex(index ?? fallbackIndex)
                self.listTask = nil
                self.isRefreshingRows = false
                let shouldPaste = self.pendingPasteOptions == options && self.isVisible
                self.pendingPasteOptions = nil
                if shouldPaste, let item = self.selectedItem { self.pasteItem(item.id) }
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.listTask = nil
                self.isRefreshingRows = false
                self.pendingPasteOptions = nil
                self.hasPendingReload = true
                NSLog("[Panel] failed to load items: \(error.localizedDescription)")
            }
        }
    }

    public func loadNextPage() {
        guard !isLoadingMore, hasMore, hasCurrentResults else { return }
        isLoadingMore = true
        var options = listOptions
        options.offset = items.count
        pageTask = Task { [weak self, reader] in
            do {
                let page = try await reader.items(options)
                guard !Task.isCancelled, let self else { return }
                // External writes may shift offsets between reads.
                var existing = Set(self.items.map(\.id))
                let additions = page.filter { existing.insert($0.id).inserted }
                self.items.append(contentsOf: additions)
                self.hasMore = page.count == options.limit && !additions.isEmpty
            } catch {
                guard !Task.isCancelled else { return }
                NSLog("[Panel] failed to load more items: \(error.localizedDescription)")
            }
            self?.isLoadingMore = false
            self?.pageTask = nil
        }
    }

    private func refreshSidebar() {
        sidebarTask?.cancel()
        let options = ContentTypeCountsOptions(leftFilter: leftFilter, sourceApp: sourceAppFilter)
        sidebarTask = Task { [weak self, reader] in
            do {
                let sidebar = try await reader.sidebar(options)
                guard !Task.isCancelled, let self else { return }
                if self.starredCount != sidebar.starred { self.starredCount = sidebar.starred }
                if self.typeCounts != sidebar.types { self.typeCounts = sidebar.types }
                if self.sourceApps != sidebar.sources { self.sourceApps = sidebar.sources }
                if self.tags != sidebar.tags { self.tags = sidebar.tags }
            } catch {
                guard !Task.isCancelled else { return }
                NSLog("[Panel] failed to refresh filters: \(error.localizedDescription)")
            }
            self?.sidebarTask = nil
        }
    }

    public func loadStarredCount() { refreshSidebar() }
    public func loadTypeCounts() { refreshSidebar() }
    public func loadSourceApps() { refreshSidebar() }
    public func loadTags() { refreshSidebar() }

    /// Waits for the requested rows, page and sidebar to be published.
    func waitForPendingReads() async {
        await listTask?.value
        await pageTask?.value
        await sidebarTask?.value
    }

    /// Loads the (potentially large) content of an item on demand.
    public func loadItemContent(_ id: String) async -> String? {
        guard !Task.isCancelled else { return nil }
        guard let summary = items.first(where: { $0.id == id }) else {
            return (try? await reader.item(id))?.content
        }
        if !summary.content.isEmpty { return summary.content }
        let version = summary.panelPayloadVersion
        if let pending = pendingContentRequests[version] { return await pending.value }

        let task = Task<String?, Never> { [weak self, reader] in
            guard let full = try? await reader.item(id), full.panelPayloadVersion == version,
                  let self, let index = self.items.firstIndex(where: { $0.panelPayloadVersion == version })
            else { return nil }
            self.items[index].content = full.content
            return full.content
        }
        pendingContentRequests[version] = task
        let value = await task.value
        pendingContentRequests.removeValue(forKey: version)
        return value
    }

    // MARK: - Search

    public func search(_ query: String) {
        guard searchQuery != query else {
            reloadIfNeeded()
            return
        }
        searchQuery = query
        reloadRows()
    }

    // MARK: - Filters

    public func setFilterType(_ type: String?) {
        guard filterType != type else { return }
        filterType = type
        reloadRows()
        onFilterChanged?()
    }

    public func setLeftFilter(_ filter: LeftFilter) {
        guard leftFilter != filter else { return }
        leftFilter = filter
        reloadRows()
        refreshSidebar()
        onFilterChanged?()
    }

    public func setSourceAppFilter(_ bundleId: String?) {
        guard sourceAppFilter != bundleId else { return }
        sourceAppFilter = bundleId
        reloadRows()
        refreshSidebar()
        onFilterChanged?()
    }

    public func setSortBy(_ sort: SortBy) {
        guard sortBy != sort else { return }
        sortBy = sort
        reloadRows()
        onFilterChanged?()
    }

    func resetFilters() {
        guard leftFilter != .all || filterType != nil || sourceAppFilter != nil || sortBy != .recent else { return }
        let sidebarChanged = leftFilter != .all || sourceAppFilter != nil
        leftFilter = .all
        filterType = nil
        sourceAppFilter = nil
        sortBy = .recent
        reloadRows()
        if sidebarChanged { refreshSidebar() }
        onFilterChanged?()
    }

    public func toggleFilters() { filtersCollapsed.toggle() }
    public func toggleTagBar() { tagBarCollapsed.toggle() }
    public func toggleTypeFilter() { typeFilterCollapsed.toggle() }
    public func toggleSourceAppFilter() { sourceAppFilterCollapsed.toggle() }
    public func togglePreview() { previewCollapsed.toggle() }

    // MARK: - Selection

    public func setSelectedIndex(_ index: Int) {
        let next = min(max(index, 0), max(0, items.count - 1))
        if selectedIndex != next { selectedIndex = next }
        updatePreviewSelection()
    }

    public func moveSelection(by offset: Int) {
        setSelectedIndex(selectedIndex + offset)
    }

    public func toggleSelectItem(_ id: String) {
        if selectedItems.contains(id) {
            selectedItems.remove(id)
        } else {
            selectedItems.insert(id)
        }
    }

    public func clearSelection() {
        selectedItems.removeAll()
    }

    public func updatePreviewSelection() {
        let target = selectedItem?.id
        if previewItemId != target { previewItemId = target }
    }

    public var previewItem: ClipboardItem? {
        if selectedItem?.id == previewItemId { return selectedItem }
        guard let previewItemId else { return nil }
        return items.first { $0.id == previewItemId }
    }

    /// Enter during a search applies only to that query's eventual result.
    func pasteSelectionWhenReady() {
        if hasCurrentResults, let item = selectedItem {
            pasteItem(item.id)
        } else if listTask != nil {
            pendingPasteOptions = listOptions
        }
    }

    // MARK: - Item actions

    public func deleteItem(_ id: String) {
        do {
            try repository.deleteItem(id)
            let index = selectedIndex
            selectedItems.remove(id)
            if editingItemId == id { editingItemId = nil }
            reloadRows(fallbackIndex: index)
            refreshSidebar()
            onDataChanged?()
        } catch { NSLog("[Panel] delete failed: \(error)") }
    }

    public func toggleFavorite(_ id: String) {
        do {
            try repository.toggleFavorite(id)
            refreshAfterMutation()
        } catch { NSLog("[Panel] favorite failed: \(error)") }
    }

    public func togglePin(_ id: String) {
        do {
            try repository.togglePin(id)
            refreshAfterMutation()
        } catch { NSLog("[Panel] pin failed: \(error)") }
    }

    public func updateTitle(_ id: String, title: String?) {
        do {
            try repository.updateItemTitle(id, title: title)
            refreshAfterMutation()
        } catch { NSLog("[Panel] title failed: \(error)") }
    }

    public func clearAll() {
        do {
            try repository.clearAll()
            loadItems()
            onDataChanged?()
        } catch { NSLog("[Panel] clear failed: \(error)") }
    }

    private func refreshAfterMutation() {
        reloadRows(selectionID: selectedItem?.id)
        refreshSidebar()
        onDataChanged?()
    }

    public func openEditor(for id: String) {
        guard let item = items.first(where: { $0.id == id }), item.contentType != ContentType.image.rawValue else { return }
        editingItemId = id
        previewCollapsed = false
    }

    public func pasteItem(_ id: String) {
        guard items.contains(where: { $0.id == id }) else { return }
        // The list is loaded without the content column, so the full row is
        // read again before it is written to the pasteboard.
        if let full = try? repository.getItemById(id) {
            onPaste?(full)
        }
    }

    public func addItem(_ item: ClipboardItem) {
        if isVisible {
            reloadRows(selectionID: selectedItem?.id)
            refreshSidebar()
        } else if !hasPendingReload {
            hasPendingReload = true
        }
    }

    /// Reloads the list when items were captured while the panel was hidden.
    public func reloadIfNeeded() {
        if hasPendingReload || (displayedOptions == nil && listTask == nil) { loadItems() }
    }

    func prepareForPresentation() {
        let clearedQuery = !searchQuery.isEmpty
        if clearedQuery { searchQuery = "" }
        setSelectedIndex(0)
        if hasPendingReload || (displayedOptions == nil && listTask == nil) {
            loadItems()
        } else if clearedQuery {
            reloadRows()
        }
    }

    // MARK: - Queue

    public func addToQueue(_ item: ClipboardItem) {
        guard !sequenceQueue.contains(where: { $0.id == item.id }) else { return }
        sequenceQueue.append(item)
    }

    public func addMultipleToQueue(_ newItems: [ClipboardItem]) {
        let existing = Set(sequenceQueue.map(\.id))
        let additions = newItems.filter { !existing.contains($0.id) }
        guard !additions.isEmpty else { return }
        sequenceQueue.append(contentsOf: additions)
    }

    public func removeFromQueue(at index: Int) {
        guard sequenceQueue.indices.contains(index) else { return }
        sequenceQueue.remove(at: index)
    }

    public func clearQueue() {
        sequenceQueue.removeAll()
    }

    // MARK: - Tags

    public func applyTags(_ itemId: String, slugs: [String]) {
        do {
            try repository.applyTags(itemId: itemId, slugs: slugs)
            refreshAfterMutation()
        } catch { NSLog("[Panel] tagging failed: \(error)") }
    }

    public func removeTag(_ itemId: String, slug: String) {
        do {
            try repository.removeTag(itemId: itemId, slug: slug)
            refreshAfterMutation()
        } catch { NSLog("[Panel] untagging failed: \(error)") }
    }

    public func tagSlugs(for itemId: String) -> [String] {
        (try? repository.getItemTagSlugs(itemId)) ?? []
    }

    public func similarTags(to name: String) -> [Tag] {
        let slug = Slug.make(name)
        guard !slug.isEmpty else { return [] }
        let exact = slug
        return ((try? repository.getSimilarTags(name: name)) ?? []).filter { $0.slug != exact }
    }

    /// The tags shown in the picker for the given query.
    public func filteredTags(query: String) -> [TagWithCount] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return tags }
        let slug = Slug.make(trimmed)
        let lowered = trimmed.lowercased()
        return tags.filter { $0.slug.contains(slug) || $0.name.lowercased().contains(lowered) }
    }

    // MARK: - Tag picker

    /// The tags currently offered by the tag picker.
    public var tagPickerOptions: [TagWithCount] {
        filteredTags(query: tagPickerQuery)
    }

    /// Whether the tag picker offers to create a new tag.
    public var tagPickerCanCreate: Bool {
        let trimmed = tagPickerQuery.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        let slug = Slug.make(trimmed)
        return !tags.contains { $0.slug == slug }
    }

    /// Opens the tag picker for an item.
    public func openTagPicker(for itemId: String) {
        tagPickerItemId = itemId
        tagPickerQuery = ""
        tagPickerCursor = 0
        appliedTagSlugs = Set(tagSlugs(for: itemId))
    }

    /// Closes the tag picker.
    public func closeTagPicker() {
        tagPickerItemId = nil
        tagPickerQuery = ""
        tagPickerCursor = 0
    }

    /// Moves the keyboard cursor of the tag picker.
    public func moveTagPickerCursor(by offset: Int) {
        let total = tagPickerOptions.count + (tagPickerCanCreate ? 1 : 0)
        guard total > 0 else {
            tagPickerCursor = 0
            return
        }
        tagPickerCursor = min(max(tagPickerCursor + offset, 0), total - 1)
    }

    /// Applies the option the keyboard cursor is on.
    public func applyTagPickerCursor() {
        let options = tagPickerOptions
        if tagPickerCursor < options.count {
            let tag = options[tagPickerCursor]
            toggleTag(slug: tag.slug, name: tag.name)
        } else if tagPickerCanCreate {
            createTag(name: tagPickerQuery.trimmingCharacters(in: .whitespaces))
        }
    }

    /// Adds or removes a tag on the item the picker was opened for.
    public func toggleTag(slug: String, name: String) {
        guard let itemId = tagPickerItemId else { return }
        if appliedTagSlugs.contains(slug) {
            removeTag(itemId, slug: slug)
        } else {
            applyTags(itemId, slugs: [name])
        }
        appliedTagSlugs = Set(tagSlugs(for: itemId))
    }

    /// Creates a new tag and applies it.
    public func createTag(name: String) {
        guard let itemId = tagPickerItemId else { return }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        let slug = Slug.make(trimmed)
        guard !slug.isEmpty else { return }
        applyTags(itemId, slugs: [trimmed])
        appliedTagSlugs = Set(tagSlugs(for: itemId))
        tagPickerQuery = ""
        tagPickerCursor = 0
    }
}
