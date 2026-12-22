import AppKit

@MainActor
public final class IconProvider {
    public static let shared = IconProvider()

    private let cache = NSCache<NSString, NSImage>()

    public init() {
        cache.countLimit = 200
    }

    /// Retrieves or generates an icon for a DockItem
    public func icon(for item: DockItem, size: CGFloat = 64) -> NSImage {
        let cacheKey = "\(item.id.uuidString)-\(Int(size))" as NSString
        if let cached = cache.object(forKey: cacheKey) {
            return cached
        }

        let generatedImage: NSImage
        switch item.type {
        case .app:
            generatedImage = appIcon(for: item, size: size)
        case .folder:
            generatedImage = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: item.title) ?? NSImage()
        case .separator:
            generatedImage = NSImage(size: NSSize(width: size, height: size))
        }

        cache.setObject(generatedImage, forKey: cacheKey)
        return generatedImage
    }

    /// Retrieves or generates an icon for an arbitrary file or application path
    public func icon(forPath path: String, size: CGFloat = 64) -> NSImage {
        let cacheKey = "path-\(path)-\(Int(size))" as NSString
        if let cached = cache.object(forKey: cacheKey) {
            return cached
        }

        let img: NSImage
        if FileManager.default.fileExists(atPath: path) {
            img = NSWorkspace.shared.icon(forFile: path)
        } else {
            img = NSWorkspace.shared.icon(for: .applicationBundle)
        }
        img.size = NSSize(width: size, height: size)
        cache.setObject(img, forKey: cacheKey)
        return img
    }

    private func appIcon(for item: DockItem, size: CGFloat) -> NSImage {
        var image: NSImage?

        if let path = item.appPath, FileManager.default.fileExists(atPath: path) {
            image = NSWorkspace.shared.icon(forFile: path)
        } else if let bid = item.bundleIdentifier,
                  let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
            image = NSWorkspace.shared.icon(forFile: url.path)
        }

        let finalImage = image ?? NSWorkspace.shared.icon(for: .applicationBundle)
        finalImage.size = NSSize(width: size, height: size)
        return finalImage
    }
}
