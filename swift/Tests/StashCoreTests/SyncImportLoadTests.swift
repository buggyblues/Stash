import XCTest
@testable import StashCore

final class SyncImportLoadTests: XCTestCase {
    func testTaggedFilesCommitAndNotifyOnce() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cloud = dir.appendingPathComponent("cloud")
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try SQLiteConnection(path: dir.appendingPathComponent("clipboard.db").path)
        try Schema.createTables(in: db)
        let repo = Repository(db: db)
        let service = ICloudSync(repository: repo, syncDirectory: cloud,
                                 stateURL: dir.appendingPathComponent("state.json"),
                                 deviceIdURL: dir.appendingPathComponent("device"))
        var refreshes = 0
        service.onImported = { refreshes += 1 }
        let count = 256
        for index in 0..<count {
            let id = String(index)
            let item = ClipboardItem(id: id, content: "hello", contentType: "text", contentHash: id,
                                     createdAt: 1, updatedAt: 10, tagSlugs: "work")
            let change = SyncChange(operation: "add", item: item, timestamp: 10, deviceId: "peer")
            let data = try JSONEncoder().encode(SyncFile(deviceId: "peer", changes: [change], exportedAt: 10))
            try data.write(to: cloud.appendingPathComponent("sync_peer_\(id).json"))
        }
        service.importChanges()
        let committed = try repo.getItemCount()
        let tagged = try db.scalarInt("SELECT COUNT(*) FROM clipboard_item_tags")
        print("STASH_SYNC_BATCH files=\(count) committed=\(committed) tagged=\(tagged) refreshes=\(refreshes)")
        XCTExpectFailure("Baseline tagged imports start a transaction inside the file transaction.") {
            XCTAssertEqual([committed, tagged, refreshes], [count, count, 1])
        }
    }
}
