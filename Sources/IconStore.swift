// Real menu bar icons for the panel.
//
// Each item's window is captured with ScreenCaptureKit (needs the Screen Recording
// permission). macOS cannot capture a window while it is off-screen, so icons are taken
// whenever an item is on screen (a brief reveal, Arrange mode, or while an item is being
// opened) and cached on disk. Without the permission the panel falls back to app icons.

import AppKit
import ScreenCaptureKit

struct CapturedIcon {
    let image: NSImage
    /// Drawn light, i.e. for a dark menu bar: the panel then uses a dark appearance.
    let isLight: Bool
}

final class IconStore {
    private struct Meta: Codable {
        var file: String
        var width: Double
        var height: Double
        var light: Bool
        var updated: Date
    }

    private var icons: [String: CapturedIcon] = [:]
    private var meta: [String: Meta] = [:]
    private let dir: URL
    private var indexURL: URL { dir.appendingPathComponent("index.json") }

    static var canCapture: Bool { CGPreflightScreenCaptureAccess() }

    init() {
        dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("local.menudots/icons", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        load()
    }

    func icon(for key: String) -> CapturedIcon? { icons[key] }

    func isFresh(_ key: String, maxAge: TimeInterval = 1800) -> Bool {
        guard let m = meta[key], icons[key] != nil else { return false }
        return Date().timeIntervalSince(m.updated) < maxAge
    }

    /// Captures the given items, which must be on screen. `done` runs on the main thread.
    func capture(_ items: [BarItem], done: (() -> Void)? = nil) {
        guard Self.canCapture, !items.isEmpty else { done?(); return }
        let targets = items.map { item -> Target in
            let p = CGPoint(x: item.frame.midX, y: item.frame.midY)
            return Target(key: item.key, point: p, scale: Geometry.scale(at: p))
        }
        Task {
            let shots = await Self.shoot(targets)
            await MainActor.run {
                for (key, icon) in shots { self.store(icon, for: key) }
                if !shots.isEmpty { self.saveIndex() }
                done?()
            }
        }
    }

    // MARK: Capturing

    private struct Target {
        let key: String
        let point: CGPoint
        let scale: CGFloat
    }

    private static func shoot(_ targets: [Target]) async -> [(String, CapturedIcon)] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else { return [] }
        let windows = content.windows.filter { $0.windowLayer == StatusWindows.level }
        var out: [(String, CapturedIcon)] = []
        for t in targets {
            guard let win = windows.filter({ $0.frame.contains(t.point) }).min(by: { $0.frame.width < $1.frame.width }),
                  win.frame.width < 400 else { continue }
            let cfg = SCStreamConfiguration()
            cfg.width = Int((win.frame.width * t.scale).rounded())
            cfg.height = Int((win.frame.height * t.scale).rounded())
            cfg.showsCursor = false
            cfg.ignoreShadowsSingleWindow = true
            guard let img = try? await SCScreenshotManager.captureImage(
                    contentFilter: SCContentFilter(desktopIndependentWindow: win), configuration: cfg),
                  let icon = trimmed(img, scale: t.scale) else { continue }
            out.append((t.key, icon))
        }
        return out
    }

    /// Crops the transparent margin around the icon and measures how light it is.
    /// Returns nil for an empty capture.
    private static func trimmed(_ img: CGImage, scale: CGFloat) -> CapturedIcon? {
        let w = img.width, h = img.height
        guard w > 0, h > 0,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data else { return nil }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        let px = data.bindMemory(to: UInt8.self, capacity: w * h * 4)   // row 0 = top

        var minX = w, minY = h, maxX = -1, maxY = -1
        var luma = 0.0, weight = 0.0
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                let a = Double(px[i + 3]) / 255
                guard a > 0.03 else { continue }
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
                // Premultiplied, so this is already luma × alpha.
                luma += (0.299 * Double(px[i]) + 0.587 * Double(px[i + 1]) + 0.114 * Double(px[i + 2])) / 255
                weight += a
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }

        let m = Int(scale.rounded())   // keep 1pt of margin
        let x0 = max(minX - m, 0), y0 = max(minY - m, 0)
        let x1 = min(maxX + m, w - 1), y1 = min(maxY + m, h - 1)
        let rect = CGRect(x: x0, y: y0, width: x1 - x0 + 1, height: y1 - y0 + 1)
        guard let cropped = img.cropping(to: rect) else { return nil }
        let image = NSImage(cgImage: cropped, size: NSSize(width: rect.width / scale, height: rect.height / scale))
        return CapturedIcon(image: image, isLight: weight > 0 && luma / weight > 0.5)
    }

    // MARK: Disk cache

    private func store(_ icon: CapturedIcon, for key: String) {
        icons[key] = icon
        let file = Self.fileName(for: key)
        if let cg = icon.image.cgImage(forProposedRect: nil, context: nil, hints: nil),
           let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) {
            try? png.write(to: dir.appendingPathComponent(file))
        }
        meta[key] = Meta(file: file, width: icon.image.size.width, height: icon.image.size.height,
                         light: icon.isLight, updated: Date())
    }

    private func load() {
        guard let data = try? Data(contentsOf: indexURL),
              let saved = try? JSONDecoder().decode([String: Meta].self, from: data) else { return }
        for (key, m) in saved {
            guard let img = NSImage(contentsOf: dir.appendingPathComponent(m.file)) else { continue }
            img.size = NSSize(width: m.width, height: m.height)
            icons[key] = CapturedIcon(image: img, isLight: m.light)
            meta[key] = m
        }
    }

    private func saveIndex() {
        if let data = try? JSONEncoder().encode(meta) { try? data.write(to: indexURL) }
    }

    private static func fileName(for key: String) -> String {
        var h: UInt64 = 5381   // djb2
        for b in key.utf8 { h = (h &* 33) &+ UInt64(b) }
        return String(h, radix: 16) + ".png"
    }
}
