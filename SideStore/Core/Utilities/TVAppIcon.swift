import UIKit
import SideSign

enum TVAppIcon {
    /// True when every sampled pixel is transparent or (near-)black: a
    /// broken rendition, not artwork. A tvOS layered icon whose flattened
    /// rendition is undecodable (iBuilder exports before 0.3.24 wrote it
    /// as a bare LZFSE stream instead of actool's KCBC chunks) extracts
    /// as a solid black image rather than nil, so callers must not stop
    /// at the first non-nil candidate. Genuinely black artwork is kept
    /// as the last-resort fallback in `load`, never discarded outright.
    static func isBlank(_ image: UIImage) -> Bool {
        guard let cgImage = image.cgImage, cgImage.width > 0, cgImage.height > 0 else { return true }
        let side = 32
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(data: &pixels, width: side, height: side, bitsPerComponent: 8,
                                      bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
        for i in stride(from: 0, to: pixels.count, by: 4) {
            if pixels[i + 3] > 16, pixels[i] > 16 || pixels[i + 1] > 16 || pixels[i + 2] > 16 { return false }
        }
        return true
    }

    static func load(bundleURL: URL) -> UIImage? {
        guard let app = ALTApplication(fileURL: bundleURL) else { return nil }
        // First blank candidate, returned only if nothing better exists.
        var blankFallback: UIImage?
        func accept(_ icon: UIImage?) -> UIImage? {
            guard let icon else { return nil }
            if isBlank(icon) {
                if blankFallback == nil { blankFallback = icon }
                return nil
            }
            return icon
        }
        if let icon = accept(app.icon) { return icon }
        guard let bundle = Bundle(url: bundleURL) else { return blankFallback }
        let info = app.infoPlist
        var names: [String] = []
        if let name = info["CFBundleIconName"] as? String { names.append(name) }
        if let name = info["CFBundleIconFile"] as? String { names.append(name) }
        if let files = info["CFBundleIconFiles"] as? [String] { names += files.reversed() }
        for key in ["CFBundleIcons~tv", "CFBundleIcons", "CFBundleIcons~ipad"] {
            guard let icons = info[key] as? [String: Any] else { continue }
            if let name = icons["CFBundlePrimaryIcon"] as? String { names.append(name) }
            if let primary = icons["CFBundlePrimaryIcon"] as? [String: Any] {
                if let name = primary["CFBundleIconName"] as? String { names.append(name) }
                if let files = primary["CFBundleIconFiles"] as? [String] { names += files.reversed() }
            }
        }
        names += ["App Icon - Small", "App Icon", "AppIcon", "AppIconSmall"]
        let tvTraits = UITraitCollection(traitsFrom: [UITraitCollection(userInterfaceIdiom: .tv), UITraitCollection(displayScale: 2)])
        for name in names {
            // Restrict plist-controlled names to the app bundle.
            guard !name.contains(".."), !name.hasPrefix("/") else { continue }
            if let icon = accept(UIImage(named: name, in: bundle, compatibleWith: tvTraits)
                ?? UIImage(named: name, in: bundle, compatibleWith: nil)) { return icon }
            for suffix in ["", ".png", "@2x.png", "@3x.png", ".lcr"] {
                if let icon = accept(UIImage(contentsOfFile: bundleURL.appendingPathComponent(name + suffix).path)) { return icon }
            }
        }
        // Loose PNGs beside a layered catalog: iBuilder tvOS exports ship
        // GameIconTV@2x.png and the square GameIcon60x60 pair even though
        // the home screen only reads Assets.car. They are the cover, so
        // they beat a black flattened rendition.
        for file in ["GameIconTV@2x.png", "GameIconTV.png",
                     "GameIcon60x60@3x.png", "GameIcon60x60@2x.png",
                     "AppIcon@3x.png", "AppIcon@2x.png", "Icon@3x.png", "Icon@2x.png"] {
            if let icon = accept(UIImage(contentsOfFile: bundleURL.appendingPathComponent(file).path)) { return icon }
        }
        // Any other icon-named PNG in the bundle root, largest first
        // (Top Shelf banners are not icons).
        let fm = FileManager.default
        if let entries = try? fm.contentsOfDirectory(at: bundleURL, includingPropertiesForKeys: [.fileSizeKey]) {
            let candidates = entries.filter {
                let name = $0.lastPathComponent.lowercased()
                return name.hasSuffix(".png") && name.contains("icon") && !name.contains("shelf")
            }.sorted {
                let a = (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                let b = (try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                return a > b
            }
            for url in candidates {
                if let icon = accept(UIImage(contentsOfFile: url.path)) { return icon }
            }
        }
        return blankFallback
    }
}
