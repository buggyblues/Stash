import AppKit
import CryptoKit
import Foundation
import StashCore

/// Snapshots the pasteboard on the main thread. A serial worker classifies and
/// stores observed copies in order without blocking the panel or retaining an
/// unbounded backlog of pasteboard images.
public final class ClipboardMonitor {
    private var timer: Timer?
    private var lastChangeCount: Int?
    private let pasteboard: NSPasteboard
    private let worker = DispatchQueue(label: "Stash.clipboard.capture", qos: .userInitiated)
    private var readingPasteboard = false
    private var pendingCount = 0
    private var pollWhenReady = false
    private var generation = 0

    // Worker-owned. Keep only the digests; the original image bytes can be released.
    private var lastImageHashes: (raw: String, normalized: String)?

    private enum Payload {
        case text(String)
        case image(Data)
    }

    private let repository: Repository
    private var onNewItem: ((ClipboardItem) -> Void)?

    /// Images larger than this are stored as a file instead of base64.
    private static let maxImageBase64Size = 5 * 1024 * 1024

    public init(repository: Repository, pasteboard: NSPasteboard = .general) {
        self.repository = repository
        self.pasteboard = pasteboard
    }

    /// Called whenever a new (or refreshed) clipboard item was recorded.
    public var onNewItemHandler: ((ClipboardItem) -> Void)? {
        get { onNewItem }
        set { onNewItem = newValue }
    }

    public func start() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.poll()
        }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
        pollWhenReady = false
        generation += 1
        // AppDelegate closes SQLite immediately after stop(). Finish all snapshots
        // already handed to the worker. The worker never waits on the main queue.
        worker.sync {}
    }

    func poll() {
        guard !readingPasteboard else { return }
        let revision = pasteboard.changeCount
        guard revision != lastChangeCount else { return }
        // One copy can be processed while the next waits. A later timer tick or
        // completion will re-read the current revision when capacity is available.
        guard pendingCount < 2 else {
            pollWhenReady = true
            return
        }
        readingPasteboard = true
        defer { readingPasteboard = false }

        let payload: Payload?
        if let text = pasteboard.string(forType: .string),
           text.rangeOfCharacter(from: Self.nonTrimCharacters) != nil {
            payload = .text(text)
        } else if let raw = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff),
                  !raw.isEmpty {
            payload = .image(raw)
        } else {
            payload = nil
        }

        // Promised pasteboard data can take time to materialise. Retry on the next
        // poll if ownership changed while we were reading this revision.
        guard pasteboard.changeCount == revision else { return }
        lastChangeCount = revision
        guard let payload else { return }

        let source = currentSourceApp()
        let timestamp = Self.now()
        let epoch = generation
        pendingCount += 1
        worker.async { [self] in
            let result = autoreleasepool {
                Result {
                    switch payload {
                    case let .text(text):
                        return try recordText(text, source: source, timestamp: timestamp)
                    case let .image(data):
                        return try recordImage(data, source: source, timestamp: timestamp)
                    }
                }
            }
            DispatchQueue.main.async { [self] in
                pendingCount -= 1
                switch result {
                case let .success(item):
                    if epoch == generation { onNewItem?(item) }
                case let .failure(error):
                    NSLog("[Clipboard] capture failed: \(error)")
                    if lastChangeCount == revision { lastChangeCount = nil }
                }
                if pollWhenReady && epoch == generation {
                    pollWhenReady = false
                    poll()
                }
            }
        }
    }

    private func recordText(_ text: String, source: String?, timestamp: Int64) throws -> ClipboardItem {
        let hash = Self.sha256(Data(text.utf8))
        if let existing = try repository.refreshItemByHash(hash, at: timestamp) { return existing }

        let detection = ContentDetector.detect(text)
        let preview = String(text.prefix(200))
        let item = ClipboardItem(
            id: Self.makeId(),
            content: text,
            contentType: detection.type.rawValue,
            contentHash: hash,
            preview: preview,
            metadata: detection.metadata.map { Self.encodeMetadata($0) },
            isFavorite: false,
            isPinned: false,
            sourceApp: source,
            tags: nil,
            title: nil,
            categoryId: nil,
            createdAt: timestamp,
            updatedAt: timestamp,
            useCount: 0
        )

        try repository.insertItem(item)
        return item
    }

    private func recordImage(_ raw: Data, source: String?, timestamp: Int64) throws -> ClipboardItem {
        let rawHash = Self.sha256(raw)
        if let cached = lastImageHashes, cached.raw == rawHash,
           let existing = try repository.refreshItemByHash(cached.normalized, at: timestamp) {
            return existing
        }

        // Preserve the normalized PNG hash used by existing databases, including
        // when the same picture arrives as TIFF. Repeated identical pasteboard
        // bytes can use the cached hash without decoding or encoding any pixels.
        let (data, size) = Self.normalizedPNG(from: raw)
        let hash = Self.sha256(data)
        lastImageHashes = (rawHash, hash)
        if let existing = try repository.refreshItemByHash(hash, at: timestamp) { return existing }

        var storedFile: URL?
        let content: String
        if data.count > Self.maxImageBase64Size {
            let directory = AppPaths.imagesDirectory
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let fileURL = directory.appendingPathComponent("\(Self.makeId()).png")
            do {
                try data.write(to: fileURL, options: .atomic)
                storedFile = fileURL
                content = fileURL.path
            } catch {
                content = data.base64EncodedString()
            }
        } else {
            content = data.base64EncodedString()
        }

        let item = ClipboardItem(
            id: Self.makeId(),
            content: content,
            contentType: ContentType.image.rawValue,
            contentHash: hash,
            preview: size.map { "Image \($0.width)x\($0.height)" },
            metadata: size.map { Self.encodeImageMetadata(width: $0.width, height: $0.height) },
            isFavorite: false,
            isPinned: false,
            sourceApp: source,
            tags: nil,
            title: nil,
            categoryId: nil,
            createdAt: timestamp,
            updatedAt: timestamp,
            useCount: 0
        )

        do {
            try repository.insertItem(item)
            return item
        } catch {
            if let storedFile { try? FileManager.default.removeItem(at: storedFile) }
            throw error
        }
    }

    // MARK: - Helpers

    /// The application that was frontmost when the copy happened.
    private func currentSourceApp() -> String? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let bundleId = app.bundleIdentifier ?? ""
        guard !bundleId.isEmpty, bundleId != "com.apple.loginwindow" else { return nil }
        let name = app.localizedName ?? ""
        guard !name.isEmpty else { return nil }
        return SourceApp(name: name, bundleId: bundleId).encoded()
    }

    private static func encodeMetadata(_ values: [String: String]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: values),
              let text = String(data: data, encoding: .utf8)
        else { return "{}" }
        return text
    }

    /// Encodes the image dimensions as numbers, like the previous build.
    private static func encodeImageMetadata(width: Int, height: Int) -> String {
        guard let data = try? JSONSerialization.data(
            withJSONObject: ["width": width, "height": height]
        ), let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    /// Converts any pasteboard image into PNG and reports its pixel size.
    static func normalizedPNG(from raw: Data) -> (data: Data, size: (width: Int, height: Int)?) {
        guard let image = NSImage(data: raw),
              let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff)
        else {
            return (raw, imageSize(from: raw))
        }
        let size = (width: bitmap.pixelsWide, height: bitmap.pixelsHigh)
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            return (raw, size)
        }
        return (png, size)
    }

    /// The characters that are stripped by the JavaScript `String.trim()`.
    static let trimCharacters = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "\u{FEFF}"))

    private static let nonTrimCharacters = trimCharacters.inverted

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func makeId() -> String {
        let alphabet = Array("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_-")
        return String((0..<21).map { _ in alphabet.randomElement()! })
    }

    static func now() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    /// Reads the pixel dimensions out of a PNG file.
    static func imageSize(from data: Data) -> (width: Int, height: Int)? {
        guard data.count > 24 else { return nil }
        let bytes = [UInt8](data.prefix(24))
        // PNG signature followed by the IHDR chunk.
        guard bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47 else {
            return nil
        }
        let width = Int(bytes[16]) << 24 | Int(bytes[17]) << 16 | Int(bytes[18]) << 8 | Int(bytes[19])
        let height = Int(bytes[20]) << 24 | Int(bytes[21]) << 16 | Int(bytes[22]) << 8 | Int(bytes[23])
        return (width, height)
    }
}
