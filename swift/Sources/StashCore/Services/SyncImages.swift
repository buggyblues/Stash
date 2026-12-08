import CryptoKit
import Darwin
import Foundation

/// Sync records carry image bytes in their existing base64 representation.
/// Only direct, regular PNG files in this profile's managed directory can be exported.
struct SyncImages {
    let directory: URL
    private static let signature: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]

    enum Export {
        case ready(ClipboardItem)
        case unavailable
        case foreignPath
    }

    func isPath(_ item: ClipboardItem) -> Bool {
        item.contentType == "image" && (item.content.hasPrefix("/") || item.content.hasPrefix("~"))
    }

    private func managedURL(_ item: ClipboardItem) -> URL? {
        let prefix = directory.path + "/"
        guard isPath(item), item.content.hasPrefix(prefix) else { return nil }
        let name = String(item.content.dropFirst(prefix.count))
        guard !name.contains("/"), !name.contains("\0"), name.hasSuffix(".png") else { return nil }
        return directory.appendingPathComponent(name)
    }

    private func openImage(_ url: URL) -> FileHandle? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), info.st_size > 0 else {
            Darwin.close(fd)
            return nil
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    func hasLocalFile(_ item: ClipboardItem) -> Bool {
        guard let url = managedURL(item), let handle = openImage(url) else { return false }
        try? handle.close()
        return true
    }

    func export(_ item: ClipboardItem) -> Export {
        guard isPath(item) else { return .ready(item) }
        guard let url = managedURL(item) else { return .foreignPath }
        guard let handle = openImage(url) else { return .unavailable }
        defer { try? handle.close() }
        guard let data = try? handle.readToEnd(), verifies(data, item) else { return .unavailable }
        var portable = item
        portable.content = data.base64EncodedString()
        return .ready(portable)
    }

    func verifiedInline(_ item: ClipboardItem) -> Bool {
        guard item.contentType == "image", !isPath(item), let data = Data(base64Encoded: item.content) else { return false }
        return verifies(data, item)
    }

    private func verifies(_ data: Data, _ item: ClipboardItem) -> Bool {
        guard data.starts(with: Self.signature) else { return false }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return hash == item.contentHash
    }
}
