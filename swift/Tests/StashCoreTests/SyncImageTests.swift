import CryptoKit
import Foundation
import XCTest
@testable import StashCore

final class SyncImageTests: XCTestCase {
    private let png = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+kqS8AAAAASUVORK5CYII=")!

    private func image(at path: String) -> ClipboardItem {
        let hash = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
        return ClipboardItem(id: "image", content: path, contentType: "image",
                             contentHash: hash, createdAt: 1, updatedAt: 1)
    }

    private func withRoot(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    private func repository() throws -> Repository {
        let connection = try SQLiteConnection(path: ":memory:")
        try Schema.createTables(in: connection)
        return Repository(db: connection)
    }

    private func service(_ repo: Repository, root: URL, name: String) throws -> ICloudSync {
        let profile = root.appendingPathComponent(name)
        let images = profile.appendingPathComponent("images")
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
        return ICloudSync(repository: repo, syncDirectory: root.appendingPathComponent("cloud"),
                          stateURL: profile.appendingPathComponent("state.json"),
                          deviceIdURL: profile.appendingPathComponent("device"), imagesDirectory: images)
    }

    func testUpgradeRepairsOldPathFromEncryptedPortableCopyWithoutOverwritingNewerMetadata() throws {
        try withRoot { root in
            let sender = try repository()
            let receiver = try repository()
            _ = try service(sender, root: root, name: "a")
            let file = root.appendingPathComponent("a/images/capture.png")
            try png.write(to: file)
            let entry = image(at: file.path)
            try sender.insertItem(entry)
            try sender.connection.execute("DELETE FROM sync_pending_items")
            try Data(#"{"lastSyncTime":100,"processedFiles":[]}"#.utf8)
                .write(to: root.appendingPathComponent("a/state.json"))

            var broken = entry
            broken.content = "/Users/old-mac/images/broken.png"
            broken.updatedAt = 20
            broken.title = "local edit"
            try receiver.insertItem(broken)
            let writer = try service(sender, root: root, name: "a")
            writer.setSyncPassword("test-image")
            writer.exportChanges()
            XCTAssertEqual(try sender.getItemById("image")?.content, file.path)
            let reader = try service(receiver, root: root, name: "b")
            reader.setSyncPassword("test-image")
            reader.importChanges()
            let repaired = try XCTUnwrap(receiver.getItemById("image"))
            XCTAssertEqual(Data(base64Encoded: repaired.content), png)
            XCTAssertEqual(repaired.title, "local edit")
            XCTAssertEqual(repaired.updatedAt, 20)
        }
    }

    func testMissingOrLinkedAssetRetriedAfterRestartWithoutBlockingHealthyChanges() throws {
        try withRoot { root in
            let sender = try repository()
            let receiver = try repository()
            let writer = try service(sender, root: root, name: "a")
            let reader = try service(receiver, root: root, name: "b")
            let outside = root.appendingPathComponent("outside.png")
            try png.write(to: outside)
            let local = root.appendingPathComponent("a/images/capture.png")
            try FileManager.default.createSymbolicLink(at: local, withDestinationURL: outside)
            try sender.insertItem(image(at: local.path))
            try sender.insertItem(ClipboardItem(id: "ok", content: "hello", contentType: "text",
                                               contentHash: "text", createdAt: 1, updatedAt: 1))
            writer.exportChanges()
            reader.importChanges()
            XCTAssertEqual(try receiver.getItems().map(\.id), ["ok"])
            XCTAssertEqual(try sender.connection.scalarInt("SELECT COUNT(*) FROM sync_pending_items"), 1)
            try FileManager.default.removeItem(at: local)
            try service(sender, root: root, name: "a").exportChanges()
            XCTAssertEqual(try sender.connection.scalarInt("SELECT COUNT(*) FROM sync_pending_items"), 1)
            try png.write(to: local)
            try service(sender, root: root, name: "a").exportChanges()
            reader.importChanges()
            XCTAssertEqual(try receiver.getItemById("image")?.content, png.base64EncodedString())
            XCTAssertEqual(try sender.connection.scalarInt("SELECT COUNT(*) FROM sync_pending_items"), 0)
        }
    }

    func testLegacyPeerPathsDoNotBecomeLocalImageContent() throws {
        try withRoot { root in
            let receiver = try repository()
            let reader = try service(receiver, root: root, name: "b")
            let local = root.appendingPathComponent("b/images/capture.png")
            try png.write(to: local)
            let image = image(at: local.path)
            let text = ClipboardItem(id: "ok", content: "hello", contentType: "text", contentHash: "text",
                                     createdAt: 1, updatedAt: 1)
            let changes = [image, text].map { SyncChange(operation: "add", item: $0, timestamp: 1, deviceId: "other") }
            let cloud = root.appendingPathComponent("cloud")
            try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
            try JSONEncoder().encode(SyncFile(deviceId: "other", changes: changes, exportedAt: 1))
                .write(to: cloud.appendingPathComponent("sync_other_1.json"))
            reader.importChanges()
            XCTAssertNil(try receiver.getItemById("image"))
            XCTAssertNotNil(try receiver.getItemById("ok"))
        }
    }
}
