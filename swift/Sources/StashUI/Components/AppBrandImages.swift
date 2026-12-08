import AppKit

/// Original Stash artwork shared by the native interface and menu bar.
public enum AppBrandImages {
    public static let logo: NSImage? = image(named: "icon")

    public static let menuBarIcon: NSImage? = {
        let icon = NSImage(size: NSSize(width: 16, height: 16))
        for pixels in [16, 32] {
            guard let url = resourceURL(named: "tray-\(pixels)"),
                  let data = try? Data(contentsOf: url),
                  let representation = NSBitmapImageRep(data: data) else { continue }
            representation.size = icon.size
            icon.addRepresentation(representation)
        }
        guard !icon.representations.isEmpty else { return nil }
        icon.isTemplate = true
        return icon
    }()

    private static func image(named name: String) -> NSImage? {
        resourceURL(named: name).flatMap { NSImage(contentsOf: $0) }
    }

    private static func resourceURL(named name: String) -> URL? {
        let packaged = Bundle.main.resourceURL?
            .appendingPathComponent("Stash_StashUI.bundle/Resources/\(name).png")
        if let packaged, FileManager.default.fileExists(atPath: packaged.path) { return packaged }
        guard Bundle.main.bundleURL.pathExtension != "app" else { return nil }
        return Bundle.module.url(forResource: name, withExtension: "png", subdirectory: "Resources")
    }
}
