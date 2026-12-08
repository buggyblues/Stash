import Foundation
import XCTest
@testable import StashCore

final class SyncLatencyTests: XCTestCase {
    // The fixture has one changed text entry and 9,999 unchanged 1 KiB entries.
    // Both revisions exercise the public exporter, SQLite, real JSON and atomic file I/O.
    func testSingleChangeExportLatency() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cloud = dir.appendingPathComponent("cloud")
        let state = dir.appendingPathComponent("state.json")
        let db = try SQLiteConnection(path: dir.appendingPathComponent("history.db").path)
        try Schema.createTables(in: db)
        let repo = Repository(db: db)
        let text = String(repeating: "x", count: 1_024)
        try db.transaction {
            for id in 0..<10_000 {
                try repo.insertItem(ClipboardItem(id: String(id), content: text + String(id), contentType: "text",
                    contentHash: String(id), createdAt: 1, updatedAt: 1))
            }
        }
        func service() -> ICloudSync {
            ICloudSync(repository: repo, syncDirectory: cloud, stateURL: state,
                       deviceIdURL: dir.appendingPathComponent("device"))
        }
        // Publish the initial history outside the measurement on both revisions.
        service().exportChanges()
        var samples: [Double] = []
        for round in 0...20 {
            for file in try FileManager.default.contentsOfDirectory(at: cloud, includingPropertiesForKeys: nil) {
                try FileManager.default.removeItem(at: file)
            }
            try JSONEncoder().encode(SyncState(lastSyncTime: 100)).write(to: state)
            try db.execute("UPDATE clipboard_items SET updated_at = ? WHERE id = '9999'", [.int(Int64(101 + round))])
            let sync = service()
            let start = DispatchTime.now().uptimeNanoseconds
            sync.exportChanges()
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            let files = try FileManager.default.contentsOfDirectory(at: cloud, includingPropertiesForKeys: nil)
            XCTAssertEqual(files.count, 1)
            let output = try JSONDecoder().decode(SyncFile.self, from: Data(contentsOf: XCTUnwrap(files.first)))
            XCTAssertEqual(output.changes.map(\.item.id), ["9999"])
            if round > 0 { samples.append(elapsed) }
        }
        samples.sort()
        print(String(format: "STASH_BENCH export_one_of_10000 n=%d p50_ms=%.3f p95_ms=%.3f",
                     samples.count, (samples[9] + samples[10]) / 2, samples[18]))
    }
}
