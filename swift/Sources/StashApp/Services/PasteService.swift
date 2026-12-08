import AppKit
import CoreGraphics
import Foundation

/// Writes clipboard content back to the system pasteboard and simulates a
/// ⌘V into the previously focused application.
public final class PasteService {
    public static let shared = PasteService()

    private let pasteboard: NSPasteboard

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    /// The bundle identifier of the application that currently has focus.
    public var frontmostBundleIdentifier: String? {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    }

    /// Writes a clipboard item's content to the system pasteboard.
    ///
    /// Images are written as PNG data, everything else as plain text.
    @discardableResult
    public func write(content: String, contentType: String) -> Bool {
        if contentType == "image" {
            if let data = imageData(for: content) {
                pasteboard.clearContents()
                return pasteboard.setData(data, forType: .png)
            }
            return false
        }

        pasteboard.clearContents()
        return pasteboard.setString(content, forType: .string)
    }

    /// Writes plain text to the system pasteboard.
    public func write(text: String) {
        _ = write(content: text, contentType: "text")
    }

    /// Keeps image bytes and adjacent runs of text in their original order.
    /// Prepare the entire batch before replacing the user's pasteboard.
    func writeMixedBatch(_ items: [SequenceQueueManager.QueueItem], separator: String) -> Bool {
        var objects: [NSPasteboardItem] = []
        var textRun: [String] = []

        func flushText() -> Bool {
            guard !textRun.isEmpty else { return true }
            let item = NSPasteboardItem()
            guard item.setString(textRun.joined(separator: separator), forType: .string) else { return false }
            objects.append(item)
            textRun.removeAll(keepingCapacity: true)
            return true
        }

        for entry in items {
            if entry.contentType == "image" {
                guard flushText(), let data = imageData(for: entry.content) else { return false }
                let item = NSPasteboardItem()
                guard item.setData(data, forType: .png) else { return false }
                objects.append(item)
            } else {
                textRun.append(entry.content)
            }
        }
        guard flushText(), !objects.isEmpty else { return false }
        pasteboard.clearContents()
        return pasteboard.writeObjects(objects)
    }

    /// Returns the PNG payload of an image item, either base64 encoded or
    /// stored as a file on disk.
    private func imageData(for content: String) -> Data? {
        let isFilePath = content.hasPrefix("/") || content.hasPrefix("~")
        if isFilePath {
            let path = content.hasPrefix("~")
                ? (content as NSString).expandingTildeInPath
                : content
            if let data = try? Data(contentsOf: URL(fileURLWithPath: path)), !data.isEmpty {
                return data
            }
            return nil
        }
        guard let data = Data(base64Encoded: content), !data.isEmpty else { return nil }
        return data
    }

    /// Simulates a ⌘V keystroke.
    public func simulatePaste(into bundleId: String? = nil, attempts: Int = 20, expectedChangeCount: Int? = nil) {
        let revision = expectedChangeCount ?? pasteboard.changeCount
        guard pasteboard.changeCount == revision,
              let app = NSWorkspace.shared.frontmostApplication else { return }
        if let bundleId, app.bundleIdentifier != bundleId {
            guard attempts > 0 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                self.simulatePaste(into: bundleId, attempts: attempts - 1, expectedChangeCount: revision)
            }
            return
        }
        _ = postPaste(to: app.processIdentifier)
    }

    /// CoreGraphics reports event construction, but does not acknowledge
    /// whether a destination accepted the paste.
    func postPaste(to pid: pid_t) -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let source = CGEventSource(stateID: .combinedSessionState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false) else {
            return false
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.postToPid(pid)
        up.postToPid(pid)
        return true
    }

    /// Brings the given application to the front.
    public func activate(bundleId: String) {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first else {
            return
        }
        app.activate(options: [.activateIgnoringOtherApps])
    }
}
