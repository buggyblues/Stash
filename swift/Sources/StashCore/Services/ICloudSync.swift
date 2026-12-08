import Foundation

/// A single change exported to the sync folder.
public struct SyncChange: Codable, Equatable, Sendable {
    public var operation: String // "add" | "update" | "delete"
    public var item: ClipboardItem
    public var timestamp: Int64
    public var deviceId: String

    public init(operation: String, item: ClipboardItem, timestamp: Int64, deviceId: String) {
        self.operation = operation
        self.item = item
        self.timestamp = timestamp
        self.deviceId = deviceId
    }
}

/// The plaintext sync file written into the iCloud Drive folder.
public struct SyncFile: Codable, Equatable, Sendable {
    public var deviceId: String
    public var changes: [SyncChange]
    public var exportedAt: Int64

    public init(deviceId: String, changes: [SyncChange], exportedAt: Int64) {
        self.deviceId = deviceId
        self.changes = changes
        self.exportedAt = exportedAt
    }
}

/// The encrypted sync file (version 2).
public struct EncryptedSyncFile: Codable, Equatable, Sendable {
    public var version: Int
    public var encrypted: Bool
    public var data: EncryptedPayload

    public init(version: Int, encrypted: Bool, data: EncryptedPayload) {
        self.version = version
        self.encrypted = encrypted
        self.data = data
    }
}

/// Local bookkeeping for the sync loop.
public struct SyncState: Codable, Equatable, Sendable {
    public var lastSyncTime: Int64
    public var processedFiles: [String]

    public init(lastSyncTime: Int64 = 0, processedFiles: [String] = []) {
        self.lastSyncTime = lastSyncTime
        self.processedFiles = processedFiles
    }
}

/// Synchronises the clipboard history through an iCloud Drive folder.
///
/// The on-disk format matches the previous implementation exactly, so folders
/// written by the Electron build can be imported and vice versa.
public final class ICloudSync {
    private let repository: Repository
    private let syncDirectory: URL
    private let stateURL: URL
    private let deviceIdURL: URL

    private let worker = DispatchQueue(label: "com.zpaste.sync", qos: .utility)
    @MainActor private var timer: Timer?
    @MainActor private var syncing = false
    @MainActor private var completions: [() -> Void] = []
    private var lastSyncTime: Int64 = 0
    private var processedFiles: Set<String> = []
    private var syncPassword: String?
    public var onImported: (() -> Void)?

    /// The interval between two automatic syncs.
    public static let syncInterval: TimeInterval = 5 * 60

    public init(
        repository: Repository,
        syncDirectory: URL = AppPaths.iCloudSyncDirectory,
        stateURL: URL = AppPaths.syncStateURL,
        deviceIdURL: URL = AppPaths.deviceIdURL
    ) {
        self.repository = repository
        self.syncDirectory = syncDirectory
        self.stateURL = stateURL
        self.deviceIdURL = deviceIdURL
        self.deviceId = Self.loadDeviceId(from: deviceIdURL)
        loadState()
    }

    /// The stable identifier of this device.
    public let deviceId: String

    public func setSyncPassword(_ password: String?) {
        worker.sync { syncPassword = password }
    }

    // MARK: - Lifecycle

    @MainActor public func start() {
        guard timer == nil else { return }
        requestSync()
        let timer = Timer(timeInterval: Self.syncInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.requestSync() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    @MainActor public func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// Manual and scheduled requests share the in-flight pass. UI callbacks
    /// are delivered once the atomic writes and import transactions finish.
    @MainActor public func requestSync(completion: (() -> Void)? = nil) {
        if let completion { completions.append(completion) }
        guard !syncing else { return }
        syncing = true
        worker.async {
            self.exportOnWorker()
            let imported = self.importOnWorker()
            DispatchQueue.main.async {
                self.syncing = false
                let callbacks = self.completions
                self.completions.removeAll()
                if imported { self.onImported?() }
                callbacks.forEach { $0() }
            }
        }
    }

    public func fullSync() {
        let imported = worker.sync {
            exportOnWorker()
            return importOnWorker()
        }
        if imported { onImported?() }
    }

    public func syncNow() {
        fullSync()
    }

    // MARK: - Export

    public func exportChanges() {
        worker.sync { exportOnWorker() }
    }

    private func exportOnWorker() {
        do {
            try ensureSyncDirectory()
            let boundary = Self.now()
            // Capture workers and remote peers may commit an older timestamp.
            // A sequence watermark preserves those writes even across a crash.
            let pending = try repository.connection.scalarInt("SELECT MAX(sequence) FROM sync_pending_items")
            if pending == 0 {
                let hasChanges = try repository.connection.scalarInt(
                    "SELECT EXISTS(SELECT 1 FROM clipboard_items WHERE updated_at BETWEEN ? AND ?)",
                    [.int(lastSyncTime), .int(boundary)])
                if hasChanges == 0 { return }
            }
            // Only retire old deltas after the complete replacement is on disk.
            let previous = try FileManager.default.contentsOfDirectory(atPath: syncDirectory.path)
                .filter { $0.hasPrefix("sync_\(deviceId)_") && $0.hasSuffix(".json") }
            let compact = previous.lazy.filter { !$0.hasSuffix(".snapshot.json") }.count >= 5
            let snapshot = compact || lastSyncTime == 0
            var batch: [SyncChange] = []
            var bytes = 0
            try repository.visitSyncItems(since: compact ? nil : lastSyncTime, through: boundary, pendingThrough: pending) { item in
                let change = SyncChange(operation: "add", item: item, timestamp: item.updatedAt, deviceId: deviceId)
                let size = item.content.utf8.count + (item.preview?.utf8.count ?? 0)
                    + (item.metadata?.utf8.count ?? 0) + 256
                if !batch.isEmpty && (bytes + size > 8 * 1024 * 1024 || batch.count >= 4096) {
                    try writeBatch(batch, at: boundary, snapshot: snapshot)
                    batch.removeAll(keepingCapacity: true)
                    bytes = 0
                }
                batch.append(change)
                bytes += size
            }
            if !batch.isEmpty { try writeBatch(batch, at: boundary, snapshot: snapshot) }
            if compact {
                for old in previous {
                    try? FileManager.default.removeItem(at: syncDirectory.appendingPathComponent(old))
                }
            }
            if pending > 0 {
                try repository.connection.execute("DELETE FROM sync_pending_items WHERE sequence <= ?", [.int(Int64(pending))])
            }
            lastSyncTime = boundary
            saveState()
        } catch {
            NSLog("[iCloudSync] export error: \(error.localizedDescription)")
        }
    }

    private func writeBatch(_ changes: [SyncChange], at boundary: Int64, snapshot: Bool) throws {
        let encoder = JSONEncoder()
        let file = SyncFile(deviceId: deviceId, changes: changes, exportedAt: boundary)
        let plaintext = try encoder.encode(file)
        let data: Data
        if let password = syncPassword {
            let payload = try Encryption.encryptWithPassword(String(decoding: plaintext, as: UTF8.self), password: password)
            data = try encoder.encode(EncryptedSyncFile(version: 2, encrypted: true, data: payload))
        } else {
            data = plaintext
        }
        let suffix = snapshot ? ".snapshot.json" : ".json"
        let filename = "sync_\(deviceId)_\(boundary)_\(UUID().uuidString)\(suffix)"
        try data.write(to: syncDirectory.appendingPathComponent(filename), options: .atomic)
    }

    // MARK: - Import

    public func importChanges() {
        if worker.sync(execute: { importOnWorker() }) { onImported?() }
    }

    private func importOnWorker() -> Bool {
        var imported = false
        do {
            try ensureSyncDirectory()
            let files = try FileManager.default.contentsOfDirectory(atPath: syncDirectory.path)
                .filter { $0.hasPrefix("sync_") && $0.hasSuffix(".json") && !$0.hasPrefix("sync_\(deviceId)_") }
                .sorted()

            let oldProcessed = processedFiles
            processedFiles.formIntersection(files)
            for file in files where !processedFiles.contains(file) {
                do {
                    let url = syncDirectory.appendingPathComponent(file)
                    let data = try Data(contentsOf: url)
                    guard let syncFile = parseSyncFile(data) else { continue }
                    let modified = try repository.connection.transaction {
                        var modified = false
                        for change in syncFile.changes {
                            if try apply(change) { modified = true }
                        }
                        return modified
                    }
                    processedFiles.insert(file)
                    imported = imported || modified
                } catch {
                    NSLog("[iCloudSync] failed to import \(file)")
                }
            }

            if processedFiles != oldProcessed { saveState() }
        } catch {
            NSLog("[iCloudSync] import error: \(error.localizedDescription)")
        }
        return imported
    }

    /// Parses a sync file, handling both the encrypted v2 and legacy formats.
    func parseSyncFile(_ content: String) -> SyncFile? {
        parseSyncFile(Data(content.utf8))
    }

    private func parseSyncFile(_ data: Data) -> SyncFile? {

        if let encrypted = try? JSONDecoder().decode(EncryptedSyncFile.self, from: data) {
            guard encrypted.version == 2, encrypted.encrypted else { return nil }
            guard let password = syncPassword else { return nil }
            guard let plaintext = try? Encryption.decryptWithPassword(encrypted.data, password: password),
                  let plaintextData = plaintext.data(using: .utf8),
                  let file = try? JSONDecoder().decode(SyncFile.self, from: plaintextData)
            else { return nil }
            return file
        }

        // Legacy plaintext format.
        if let file = try? JSONDecoder().decode(SyncFile.self, from: data) {
            return file
        }
        return nil
    }

    /// Resolves a conflict between the local and the remote copy of an item.
    public func resolveConflict(local: ClipboardItem, remote: ClipboardItem) -> ClipboardItem {
        remote.updatedAt > local.updatedAt ? remote : local
    }

    private func apply(_ change: SyncChange) throws -> Bool {
        switch change.operation {
        case "add", "update":
            let existing = try repository.getItemByHash(change.item.contentHash)
                ?? repository.getItemById(change.item.id)
            var merged = change.item
            if let existing {
                guard change.item.updatedAt > existing.updatedAt else { return false }
                merged.id = existing.id
                if try !repository.getItemTagSlugs(existing.id).isEmpty { merged.isFavorite = false }
                try repository.updateItem(merged)
            } else {
                try repository.insertItem(merged)
            }
            try repository.applyTags(itemId: merged.id, slugs: change.item.tagSlugList, modifiedAt: merged.updatedAt)
            return true
        case "delete":
            let existing = try repository.getItemByHash(change.item.contentHash)
                ?? repository.getItemById(change.item.id)
            guard let existing, existing.updatedAt <= change.timestamp else { return false }
            try repository.deleteItem(existing.id)
            return true
        default:
            return false
        }
    }

    // MARK: - Housekeeping

    private func ensureSyncDirectory() throws {
        try FileManager.default.createDirectory(at: syncDirectory, withIntermediateDirectories: true)
    }

    private func loadState() {
        guard let data = try? Data(contentsOf: stateURL),
              let state = try? JSONDecoder().decode(SyncState.self, from: data)
        else { return }
        lastSyncTime = state.lastSyncTime
        processedFiles = Set(state.processedFiles)
    }

    private func saveState() {
        let state = SyncState(lastSyncTime: lastSyncTime, processedFiles: Array(processedFiles))
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: stateURL, options: .atomic)
    }

    private static func loadDeviceId(from url: URL) -> String {
        if let existing = try? String(contentsOf: url, encoding: .utf8) {
            let trimmed = existing.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        let host = ProcessInfo.processInfo.hostName
        let identifier = "device_\(host)_\(Self.now())_\(String(UUID().uuidString.prefix(8)))"
        try? identifier.write(to: url, atomically: true, encoding: .utf8)
        return identifier
    }

    private static func now() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }
}
