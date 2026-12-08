import AppKit
import StashCore

/// The paste queue used by the sequence and batch paste shortcuts.
public final class SequenceQueueManager {
    public struct QueueItem: Equatable {
        public var id: String
        public var content: String
        public var contentType: String

        public init(id: String, content: String, contentType: String) {
            self.id = id
            self.content = content
            self.contentType = contentType
        }
    }

    private let repository: Repository
    private let writeItem: (String, String) -> Bool
    private let writeText: (String) -> Bool
    private let writeMixedBatch: ([QueueItem], String) -> Bool
    private let postPaste: (pid_t) -> Bool
    private let frontmostPID: () -> pid_t?
    private let pasteboardRevision: () -> Int
    private let canPaste: () -> Bool
    private var pendingPaste: UUID?
    private var queue: [QueueItem] = []
    private var index = 0
    private var batchSeparator = "\n"

    /// Called when the queue changed.
    public var onUpdated: ((Int) -> Void)?
    /// Called after the paste keystroke for one item was posted.
    public var onPasted: ((Int, Int) -> Void)?
    /// Called after the batch paste keystroke was posted.
    public var onBatchPasted: ((Int) -> Void)?
    /// Called when the queue was cleared.
    public var onFinished: (() -> Void)?

    public init(repository: Repository,
                writeItem: @escaping (String, String) -> Bool = { PasteService.shared.write(content: $0, contentType: $1) },
                writeText: ((String) -> Void)? = nil,
                simulatePaste: (() -> Void)? = nil,
                canPaste: @escaping () -> Bool = { AXIsProcessTrusted() },
                frontmostPID: @escaping () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier },
                pasteboardRevision: @escaping () -> Int = { NSPasteboard.general.changeCount },
                writeMixedBatch: (([QueueItem], String) -> Bool)? = nil) {
        self.repository = repository
        self.writeItem = writeItem
        self.writeText = { text in
            if let writeText {
                writeText(text)
                return true
            }
            return writeItem(text, "text")
        }
        self.postPaste = { pid in
            if let simulatePaste {
                simulatePaste()
                return true
            }
            return PasteService.shared.postPaste(to: pid)
        }
        self.writeMixedBatch = writeMixedBatch ?? { PasteService.shared.writeMixedBatch($0, separator: $1) }
        self.canPaste = canPaste
        self.frontmostPID = frontmostPID
        self.pasteboardRevision = pasteboardRevision
    }

    public func setBatchSeparator(_ separator: String) {
        batchSeparator = separator
    }

    public var count: Int { queue.count }
    public var items: [QueueItem] { queue }

    public func add(id: String) {
        guard !queue.contains(where: { $0.id == id }), let resolved = resolve(id) else { return }
        queue.append(resolved)
        onUpdated?(queue.count)
    }

    public func addMultiple(ids: [String]) {
        var existing = Set(queue.map(\.id))
        let additions = ids
            .filter { existing.insert($0).inserted }
            .compactMap(resolve)
        guard !additions.isEmpty else { return }
        queue.append(contentsOf: additions)
        onUpdated?(queue.count)
    }

    public func clear() {
        pendingPaste = nil
        queue.removeAll()
        index = 0
        onUpdated?(0)
    }

    /// Pastes the next queued item.
    public func pasteNext() {
        guard queue.indices.contains(index) else { return }
        let item = queue[index]
        deliver(write: { writeItem(item.content, item.contentType) }) { [self] in
            index += 1
            onPasted?(index, queue.count)
            finishIfConsumed()
        }
    }

    /// Pastes the unconsumed queue in one request to the destination.
    public func pasteAll() {
        guard queue.indices.contains(index) else { return }
        let end = queue.count
        let remaining = Array(queue[index..<end])
        deliver(write: {
            if remaining.contains(where: { $0.contentType == "image" }) {
                return writeMixedBatch(remaining, batchSeparator)
            }
            return writeText(remaining.map(\.content).joined(separator: batchSeparator))
        }) { [self] in
            index = end
            onBatchPasted?(remaining.count)
            finishIfConsumed()
        }
    }

    private func deliver(write: () -> Bool, didPost: @escaping () -> Void) {
        guard pendingPaste == nil, canPaste(), let pid = frontmostPID(), write() else { return }
        let revision = pasteboardRevision()
        let token = UUID()
        pendingPaste = token
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [self] in
            guard pendingPaste == token else { return }
            pendingPaste = nil
            guard canPaste(), frontmostPID() == pid, pasteboardRevision() == revision, postPaste(pid) else { return }
            didPost()
        }
    }

    private func finishIfConsumed() {
        if index >= queue.count {
            clear()
            onFinished?()
        }
    }

    private func resolve(_ id: String) -> QueueItem? {
        guard let item = try? repository.getItemById(id) else { return nil }
        return QueueItem(id: item.id, content: item.content, contentType: item.contentType)
    }
}
