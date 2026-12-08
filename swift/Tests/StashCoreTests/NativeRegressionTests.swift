import AppKit
import SwiftUI
import XCTest
@testable import StashCore
@testable import StashUI
@testable import StashApp

final class NativeRegressionTests: XCTestCase {
    @MainActor func testNativeMenuProvidesCommandWToCloseCurrentWindow() async {
        let menu = MainMenuBuilder.build(language: .simplifiedChinese)
        let command = menu.items.compactMap(\.submenu).flatMap(\.items)
            .first { $0.action == #selector(NSWindow.performClose(_:)) }
        XCTAssertNotNil(command)
        XCTAssertEqual(command?.keyEquivalent, "w")
        XCTAssertEqual(command?.keyEquivalentModifierMask, .command)
        XCTAssertNil(command?.target)
    }

    func repository() throws -> Repository {
        let db = try SQLiteConnection(path: ":memory:")
        try Schema.createTables(in: db)
        return Repository(db: db)
    }

    func item(_ id: String, type: String = "text", timestamp: Int64 = 1) -> ClipboardItem {
        ClipboardItem(id: id, content: "payload-" + id, contentType: type, contentHash: "hash-" + id,
                      preview: "preview-" + id, createdAt: timestamp, updatedAt: timestamp)
    }

    @MainActor private func waitForPreview(_ id: String, in model: PanelViewModel,
                                          file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while model.previewItem?.id != id && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.previewItem?.id, id, file: file, line: line)
    }

    func testDefaultCarbonHotKeysUseMacVirtualCodes() {
        let expected: [String: UInt32] = ["Shift+CommandOrControl+V": 9, "CommandOrControl+J": 38,
            "Alt+W": 13, "Alt+1": 18, "Alt+5": 23, "Alt+9": 25,
            "CommandOrControl+;": 41, "CommandOrControl+\u{27}": 39]
        for (shortcut, code) in expected {
            XCTAssertEqual(HotKeyDescriptor(accelerator: shortcut)?.keyCode, code, shortcut)
        }
        XCTAssertNil(HotKeyDescriptor(accelerator: "Alt"))
        XCTAssertNil(HotKeyDescriptor(accelerator: "Invalid"))
    }

    func testFunctionKeyRegistrationAndUnknownModifiers() {
        XCTAssertEqual(HotKeyDescriptor(accelerator: "CommandOrControl+F13")?.keyCode, 105)
        XCTAssertEqual(HotKeyDescriptor(accelerator: "Alt+PageDown")?.keyCode, 121)
        XCTAssertNil(HotKeyDescriptor(accelerator: "Invalid+V"))
    }

    func testNativeNavigationAndOptionKeysAreNormalized() throws {
        for (code, key) in [(UInt16(125), "ArrowDown"), (126, "ArrowUp"), (53, "Escape"), (36, "Enter")] {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: 0, context: nil, characters: "\u{F700}", charactersIgnoringModifiers: "\u{F700}",
                isARepeat: false, keyCode: code))
            XCTAssertEqual(NativeKeyboard.info(for: event).key, key)
        }
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .option,
            timestamp: 0, windowNumber: 0, context: nil, characters: "∑", charactersIgnoringModifiers: "∑",
            isARepeat: false, keyCode: 13))
        XCTAssertTrue(Shortcut.matches(NativeKeyboard.info(for: event), "Alt+W"))
        XCTAssertEqual(Shortcut.definition(from: NativeKeyboard.info(for: event)), "Alt+W")
    }

    func testControlDoesNotMatchCommand() {
        XCTAssertTrue(Shortcut.matches(KeyEventInfo(key: "1", code: "Digit1", ctrlKey: true), "Control+1"))
        XCTAssertFalse(Shortcut.matches(KeyEventInfo(key: "1", code: "Digit1", metaKey: true), "Control+1"))
        XCTAssertFalse(Shortcut.matches(KeyEventInfo(key: "f", code: "KeyF", ctrlKey: true), "CommandOrControl+F"))
        XCTAssertNil(Shortcut.definition(from: KeyEventInfo(key: "")))
    }

    func testSQLitePreservesEmbeddedNullsAndUnicode() throws {
        let repo = try repository()
        var entry = item("unicode")
        entry.content = "你好\0after\n😀"
        try repo.insertItem(entry)
        XCTAssertEqual(try repo.getItemById(entry.id)?.content, entry.content)
    }

    func testSourceFilterAcceptsPrettyJsonAndLiteralWildcards() throws {
        let repo = try repository()
        var entry = item("source")
        entry.sourceApp = "{\"bundleId\": \"com.example_%\", \"name\": \"Example\"}"
        try repo.insertItem(entry)
        XCTAssertEqual(try repo.getItems(options: GetItemsOptions(sourceApp: "com.example_%")).count, 1)
        XCTAssertEqual(try repo.getContentTypeCounts(options: ContentTypeCountsOptions(sourceApp: "com.example_%"))["text"], 1)
        XCTAssertTrue(try repo.getItems(options: GetItemsOptions(sourceApp: "com.exampleXY")).isEmpty)
    }

    @MainActor func testSearchAndFiltersComposeAndNewCaptureRespectsFilter() async throws {
        let repo = try repository()
        try repo.insertItem(item("alpha"))
        try repo.insertItem(item("beta", type: "url"))
        let model = PanelViewModel(repository: repo)
        model.isVisible = true
        model.search("payload")
        await model.waitForPendingReads()
        XCTAssertEqual(model.items.count, 2)
        model.setFilterType("url")
        await model.waitForPendingReads()
        XCTAssertEqual(model.searchQuery, "payload")
        XCTAssertEqual(model.items.map(\.id), ["beta"])
        let new = item("new-text", timestamp: 10)
        try repo.insertItem(new)
        model.addItem(new)
        await model.waitForPendingReads()
        XCTAssertEqual(model.items.map(\.id), ["beta"])
        model.search("alpha")
        await model.waitForPendingReads()
        XCTAssertTrue(model.items.isEmpty)
    }

    @MainActor func testTaggedFavoriteAndPinnedOrderStayConsistentWithDatabase() async throws {
        let repo = try repository()
        try repo.insertItem(item("old", timestamp: 1))
        try repo.insertItem(item("new", timestamp: 2))
        try repo.applyTags(itemId: "old", slugs: ["work"])
        let model = PanelViewModel(repository: repo)
        model.loadItems()
        await model.waitForPendingReads()
        model.toggleFavorite("old")
        await model.waitForPendingReads()
        XCTAssertFalse(try XCTUnwrap(model.items.first { $0.id == "old" }).isFavorite)
        model.togglePin("new")
        await model.waitForPendingReads()
        XCTAssertEqual(model.items.first?.id, "new")
        model.setLeftFilter(.starred)
        await model.waitForPendingReads()
        XCTAssertTrue(model.items.isEmpty)
    }

    @MainActor func testPreviewFollowsReplacementAtSameIndexAndDeleteUpdatesCounts() async throws {
        let repo = try repository()
        try repo.insertItem(item("first", timestamp: 2))
        try repo.insertItem(item("second", timestamp: 1))
        try repo.toggleFavorite("first")
        let model = PanelViewModel(repository: repo)
        model.loadItems()
        await model.waitForPendingReads()
        try await waitForPreview("first", in: model)
        model.deleteItem("first")
        await model.waitForPendingReads()
        try await waitForPreview("second", in: model)
        XCTAssertEqual(model.starredCount, 0)
        XCTAssertEqual(model.typeCounts["text"], 1)
    }

    @MainActor func testPasteResolvesFullContentAndDeletedRowsNeverPasteEmptySummary() async throws {
        let repo = try repository()
        try repo.insertItem(item("full"))
        let model = PanelViewModel(repository: repo)
        model.loadItems()
        await model.waitForPendingReads()
        XCTAssertEqual(model.items.first?.content, "")
        var pasted: [ClipboardItem] = []
        model.onPaste = { pasted.append($0) }
        model.pasteItem("full")
        XCTAssertEqual(pasted.first?.content, "payload-full")
        try repo.deleteItem("full")
        model.pasteItem("full")
        XCTAssertEqual(pasted.count, 1)
    }

    @MainActor func testFastSearchOnlyPastesLatestResultAndCleanReopenReusesRows() async throws {
        let repo = try repository()
        try repo.insertItem(item("alpha"))
        try repo.insertItem(item("beta"))
        let model = PanelViewModel(repository: repo)
        model.isVisible = true
        model.prepareForPresentation()
        await model.waitForPendingReads()
        let revision = model.itemsRevision
        model.prepareForPresentation()
        await model.waitForPendingReads()
        XCTAssertEqual(model.itemsRevision, revision)

        var pasted = [String]()
        model.onPaste = { pasted.append($0.id) }
        model.search("alpha")
        model.pasteSelectionWhenReady()
        model.search("beta")
        model.pasteSelectionWhenReady()
        await model.waitForPendingReads()
        XCTAssertEqual(model.items.map(\.id), ["beta"])
        XCTAssertEqual(model.previewItem?.id, "beta")
        XCTAssertEqual(pasted, ["beta"])

        model.search("alpha")
        model.pasteSelectionWhenReady()
        model.isVisible = false
        await model.waitForPendingReads()
        XCTAssertEqual(pasted, ["beta"])
    }

    @MainActor func testSearchCanPageBeyondFirstFiftyAndSelectionPreviewIsImmediate() async throws {
        let repo = try repository()
        for index in 0..<65 {
            try repo.insertItem(item("result-\(index)", timestamp: Int64(index)))
        }
        let model = PanelViewModel(repository: repo)
        model.search("result-")
        await model.waitForPendingReads()
        XCTAssertEqual(model.items.count, 50)
        model.loadNextPage()
        await model.waitForPendingReads()
        XCTAssertEqual(Set(model.items.map(\.id)).count, 65)
        XCTAssertFalse(model.hasMore)
        model.setSelectedIndex(60)
        XCTAssertEqual(model.previewItem?.id, model.items[60].id)
    }

    @MainActor func testWidgetFollowFilterAndClosePreservePinState() async throws {
        let repo = try repository()
        try repo.insertItem(item("text"))
        try repo.insertItem(item("url", type: "url"))
        let model = WidgetViewModel(repository: repo)
        model.setFollowFilter(true)
        model.setFilter(.init(contentType: "url"))
        model.load()
        XCTAssertEqual(model.items.map(\.id), ["url"])
        model.close()
        XCTAssertTrue(model.isPinned)
    }

    @MainActor func testClipboardChangesCaptureOnceAndDuplicateImagesNotify() async throws {
        let repo = try repository()
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let monitor = ClipboardMonitor(repository: repo, pasteboard: pasteboard)
        let firstThree = expectation(description: "text, image, refreshed image")
        firstThree.expectedFulfillmentCount = 3
        var captured: [ClipboardItem] = []
        monitor.onNewItemHandler = { item in
            XCTAssertTrue(Thread.isMainThread)
            captured.append(item)
            firstThree.fulfill()
        }
        pasteboard.setString("marker", forType: .string)
        monitor.poll()
        monitor.poll()
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)!
        bitmap.setColor(.red, atX: 0, y: 0)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        for _ in 0..<2 {
            pasteboard.clearContents()
            pasteboard.setData(png, forType: .png)
            monitor.poll()
        }
        await fulfillment(of: [firstThree], timeout: 10)
        XCTAssertEqual(try repo.getItemCount(), 2)
        XCTAssertEqual(captured.map(\.contentType), ["text", "image", "image"])
        let images = captured.filter { $0.contentType == "image" }
        XCTAssertEqual(Set(images.map(\.id)).count, 1)
        XCTAssertEqual(images.first?.preview, "Image 2x2")

        let refreshed = expectation(description: "refreshed text")
        monitor.onNewItemHandler = { item in
            XCTAssertEqual(item.id, captured.first?.id)
            refreshed.fulfill()
        }
        pasteboard.clearContents()
        pasteboard.setString("marker", forType: .string)
        monitor.poll()
        await fulfillment(of: [refreshed], timeout: 10)
    }

    @MainActor func testClipboardPollReturnsWhileDatabaseBusyAndStopDrainsPendingSnapshot() async throws {
        let repo = try repository()
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let monitor = ClipboardMonitor(repository: repo, pasteboard: pasteboard)
        let lockHeld = expectation(description: "writer holds database")
        let release = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            do {
                try repo.connection.transaction {
                    lockHeld.fulfill()
                    // The main thread can release the writer immediately after poll().
                    // A synchronous capture would hold it here until the timeout.
                    XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
                }
            } catch {
                XCTFail("Could not hold writer transaction: \(error)")
            }
        }
        await fulfillment(of: [lockHeld], timeout: 10)
        pasteboard.setString("capture while writer is busy", forType: .string)
        monitor.poll()
        release.signal()
        monitor.stop()
        XCTAssertEqual(try repo.getItems().map(\.content), ["capture while writer is busy"])
    }

    @MainActor func testQueueUsesResolvedContentDeduplicatesAndDoesNotConsumeWithoutPermission() async throws {
        let repo = try repository()
        try repo.insertItem(item("one"))
        try repo.insertItem(item("two"))
        var writes: [String] = []
        var permitted = false
        var pastes = 0
        let queue = SequenceQueueManager(repository: repo, writeItem: { content, _ in writes.append(content); return true },
            writeText: { writes.append($0) }, simulatePaste: { pastes += 1 }, canPaste: { permitted },
            frontmostPID: { 42 }, pasteboardRevision: { 1 })
        queue.addMultiple(ids: ["one", "one", "missing", "two"])
        XCTAssertEqual(queue.count, 2)
        queue.pasteNext()
        XCTAssertTrue(writes.isEmpty)
        XCTAssertEqual(queue.count, 2)
        permitted = true
        queue.pasteNext()
        queue.pasteNext() // A second press must not overwrite the first payload before Cmd+V.
        XCTAssertEqual(writes, ["payload-one"])
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(pastes, 1)
        queue.pasteNext()
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(writes, ["payload-one", "payload-two"])
        XCTAssertEqual(queue.count, 0)
    }

    @MainActor func testQueueKeepsItemWhenTargetOrClipboardChangesAndClearCancelsPendingPaste() async throws {
        let repo = try repository()
        try repo.insertItem(item("one"))
        var pid: pid_t? = 42
        var revision = 1
        var events = 0
        var reported = 0
        let queue = SequenceQueueManager(repository: repo, writeItem: { _, _ in true },
            simulatePaste: { events += 1 }, canPaste: { true },
            frontmostPID: { pid }, pasteboardRevision: { revision })
        queue.onPasted = { _, _ in reported += 1 }
        queue.add(id: "one")
        queue.pasteNext()
        pid = 43
        try await Task.sleep(nanoseconds: 160_000_000)
        XCTAssertEqual(queue.count, 1)
        queue.pasteNext()
        revision += 1
        try await Task.sleep(nanoseconds: 160_000_000)
        XCTAssertEqual(queue.count, 1)
        queue.pasteNext()
        queue.clear()
        try await Task.sleep(nanoseconds: 160_000_000)
        XCTAssertEqual(events, 0)
        XCTAssertEqual(reported, 0)
    }

    @MainActor func testMixedBatchKeepsNativeImageAndOnlyPastesRemainingItems() async throws {
        let repo = try repository()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let service = PasteService(pasteboard: board)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        var image = item("picture", type: "image")
        image.content = png.base64EncodedString()
        for entry in [item("first"), image, item("two"), item("three")] { try repo.insertItem(entry) }
        let queue = SequenceQueueManager(repository: repo, writeItem: { service.write(content: $0, contentType: $1) },
            simulatePaste: {}, canPaste: { true }, frontmostPID: { 42 }, pasteboardRevision: { board.changeCount },
            writeMixedBatch: { service.writeMixedBatch($0, separator: $1) })
        queue.setBatchSeparator(" | ")
        queue.addMultiple(ids: ["first", "picture", "two", "three"])
        let first = expectation(description: "first item posted")
        queue.onPasted = { _, _ in first.fulfill() }
        queue.pasteNext()
        await fulfillment(of: [first], timeout: 5)

        let batch = expectation(description: "remaining mixed batch posted")
        queue.onBatchPasted = { count in
            XCTAssertEqual(count, 3)
            batch.fulfill()
        }
        queue.pasteAll()
        let objects = try XCTUnwrap(board.pasteboardItems)
        XCTAssertEqual(objects.compactMap { $0.data(forType: .png) }, [png])
        XCTAssertEqual(objects.compactMap { $0.string(forType: .string) }, ["payload-two | payload-three"])
        await fulfillment(of: [batch], timeout: 5)
        XCTAssertEqual(queue.count, 0)

        let before = board.changeCount
        let broken = SequenceQueueManager.QueueItem(id: "missing", content: "/does/not/exist.png", contentType: "image")
        XCTAssertFalse(service.writeMixedBatch([broken], separator: " "))
        XCTAssertEqual(board.changeCount, before)
    }

    @MainActor func testSettingsWindowContentSurvivesFirstOpenAndCloseCallback() async throws {
        _ = NSApplication.shared
        let controller = SettingsWindowController()
        var closed = false
        controller.onClosed = { closed = true }
        controller.setContent(Text("Settings regression marker"))
        controller.open()
        XCTAssertTrue(controller.isVisible)
        controller.close()
        XCTAssertTrue(closed)
        XCTAssertFalse(controller.isVisible)
    }

    @MainActor func testSettingsWindowAppearanceAppliesBeforeFirstDisplayAndUpdates() throws {
        _ = NSApplication.shared
        let controller = SettingsWindowController()
        controller.setContent(Text("Appearance regression marker"))
        controller.updateAppearance(.dark)
        controller.open()
        defer { controller.close() }
        let window = try XCTUnwrap(controller.window)
        XCTAssertEqual(window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), .darkAqua)
        XCTAssertTrue(window.isOpaque)
        XCTAssertGreaterThanOrEqual(window.contentLayoutRect.width, 660)
        XCTAssertGreaterThanOrEqual(window.contentLayoutRect.height, 440)
        XCTAssertTrue(window.styleMask.contains(.fullSizeContentView))
        XCTAssertTrue(window.contentViewController is NSHostingController<AnyView>)
        controller.updateAppearance(.light)
        XCTAssertEqual(window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), .aqua)
    }

    @MainActor func testQuickEditorGetsKeyboardFocusAfterWindowAttachment() async throws {
        _ = NSApplication.shared
        let controller = SettingsWindowController()
        controller.setContent(MonospacedTextEditor(text: .constant("initial content"), focusOnAppear: true))
        controller.open()
        defer { controller.close() }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(controller.window?.firstResponder is CommandTextView)
    }

    @MainActor func testWidgetStartsInsideVisibleScreen() async throws {
        _ = NSApplication.shared
        let controller = WidgetWindowController()
        controller.setContent(Text("test widget"))
        controller.show()
        defer { controller.hide() }
        let window = try XCTUnwrap(controller.window)
        let screen = try XCTUnwrap(window.screen)
        XCTAssertTrue(screen.visibleFrame.contains(window.frame))
    }

    func testUpdateVersionAndReleaseAssetSelection() {
        XCTAssertFalse(UpdateController.isNewer("1.6.6", than: "1.6.7"))
        XCTAssertFalse(UpdateController.isNewer("1.6.7", than: "1.6.7"))
        XCTAssertTrue(UpdateController.isNewer("1.10.0", than: "1.9.9"))
        XCTAssertFalse(UpdateController.isNewer("1.7.0-beta", than: "1.6.7"))
        let release: [String: Any] = ["assets": [
            ["name": "Stash-1.7.0-x64.zip", "browser_download_url": "https://github.com/o/r/releases/download/v1.7.0/x64.zip"],
            ["name": "Stash-1.7.0-arm64-mac.zip", "browser_download_url": "https://github.com/o/r/releases/download/v1.7.0/arm64.zip"]]]
        XCTAssertTrue(UpdateController.releaseAsset(release, architecture: "arm64")!.path.hasSuffix("arm64.zip"))
        XCTAssertNil(UpdateController.releaseAsset([:], architecture: "arm64"))
    }
}
