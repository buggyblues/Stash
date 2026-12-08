import Foundation
import XCTest
@testable import StashCore
@testable import StashUI

/// Keep this fixture source-compatible with 38100b7 for same-runner comparisons.
final class PanelLatencyTests: XCTestCase {
    @MainActor func testPanelModelLatency() async throws {
        let connection = try SQLiteConnection(path: ":memory:")
        try Schema.createTables(in: connection)
        let repository = Repository(db: connection)
        for index in 0..<2_000 {
            let id = "fixture-\(index)"
            let content = String(repeating: "Clipboard fixture ", count: 8) + "needle-\(index)-end"
            try repository.insertItem(ClipboardItem(id: id, content: content, contentType: "text",
                contentHash: id, preview: "Clipboard fixture", createdAt: Int64(index), updatedAt: Int64(index)))
        }
        let model = PanelViewModel(repository: repository)
        model.loadItems()
        try await wait { model.items.count == 50 }
        var preview = [Double]()
        var search = [Double]()
        for index in 0..<25 {
            let row = index.isMultiple(of: 2) ? 1 : 0
            let id = model.items[row].id
            let start = DispatchTime.now().uptimeNanoseconds
            model.setSelectedIndex(row)
            // Previous panels forwarded SwiftUI's selection change to this method.
            model.updatePreviewSelection()
            try await wait { model.previewItem?.id == id }
            preview.append(elapsedMS(since: start))
        }
        for index in 0..<25 {
            let target = index * 73
            let start = DispatchTime.now().uptimeNanoseconds
            model.search("needle-\(target)-end")
            try await wait { model.items.count == 1 && model.items.first?.id == "fixture-\(target)" }
            search.append(elapsedMS(since: start))
        }

        printSummary("selection_to_preview_id", preview)
        printSummary("query_to_rows", search)
    }

    private func elapsedMS(since start: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }

    @MainActor private func wait(until ready: () -> Bool) async throws {
        let start = DispatchTime.now().uptimeNanoseconds
        while !ready() {
            guard elapsedMS(since: start) < 10_000 else { throw LatencyError.timeout }
            // Polling only applies when publication is asynchronous.
            try await Task.sleep(nanoseconds: 100_000)
        }
    }

    private func printSummary(_ name: String, _ samples: [Double]) {
        let sorted = samples.sorted()
        let p50 = sorted[(sorted.count - 1) / 2]
        let p95 = sorted[Int(ceil(Double(sorted.count) * 0.95)) - 1]
        print(String(format: "STASH_PANEL_BENCH %@ rows=2000 n=%d p50_ms=%.6f p95_ms=%.6f",
                     name, sorted.count, p50, p95))
    }

    private enum LatencyError: Error { case timeout }
}
