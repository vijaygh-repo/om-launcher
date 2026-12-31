import AppKit
import CoreGraphics
import Foundation

enum AppIconRenderer {
    struct IconsetEntry {
        let filename: String
        let pixelSize: Int
    }

    static let standardIconsetEntries: [IconsetEntry] = [
        IconsetEntry(filename: "icon_16x16.png", pixelSize: 16),
        IconsetEntry(filename: "icon_16x16@2x.png", pixelSize: 32),
        IconsetEntry(filename: "icon_32x32.png", pixelSize: 32),
        IconsetEntry(filename: "icon_32x32@2x.png", pixelSize: 64),
        IconsetEntry(filename: "icon_128x128.png", pixelSize: 128),
        IconsetEntry(filename: "icon_128x128@2x.png", pixelSize: 256),
        IconsetEntry(filename: "icon_256x256.png", pixelSize: 256),
        IconsetEntry(filename: "icon_256x256@2x.png", pixelSize: 512),
        IconsetEntry(filename: "icon_512x512.png", pixelSize: 512),
        IconsetEntry(filename: "icon_512x512@2x.png", pixelSize: 1024)
    ]

    static func makeNSImage(pixelSize: Int = 512) -> NSImage {
        guard let rep = renderBitmap(pixelSize: pixelSize) else {
            return NSImage(size: NSSize(width: pixelSize, height: pixelSize))
        }
        let image = NSImage(size: NSSize(width: pixelSize, height: pixelSize))
        image.addRepresentation(rep)
        return image
    }

    static func exportIconset(to directoryURL: URL) throws {
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        for entry in standardIconsetEntries {
            guard let rep = renderBitmap(pixelSize: entry.pixelSize),
                  let pngData = rep.representation(using: .png, properties: [:])
            else {
                throw NSError(
                    domain: "AppIconRenderer",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Failed to encode \(entry.filename)"]
                )
            }
            let fileURL = directoryURL.appendingPathComponent(entry.filename)
            try pngData.write(to: fileURL, options: .atomic)
        }
    }

    private static func renderBitmap(pixelSize: Int) -> NSBitmapImageRep? {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelSize,
            pixelsHigh: pixelSize,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return nil
        }
        rep.size = NSSize(width: pixelSize, height: pixelSize)

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }

        guard let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else {
            return nil
        }
        NSGraphicsContext.current = nsCtx
        let ctx = nsCtx.cgContext
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        drawIcon(in: ctx, size: CGFloat(pixelSize))
        return rep
    }

    private static func drawIcon(in ctx: CGContext, size: CGFloat) {
        let s = size / 1024.0
        let colorSpace = CGColorSpaceCreateDeviceRGB()

        ctx.clear(CGRect(x: 0, y: 0, width: size, height: size))

        // 1. macOS squircle tile with drop shadow
        let tileRect = CGRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s)
        let tileRadius = 185 * s
        let tilePath = CGPath(roundedRect: tileRect, cornerWidth: tileRadius, cornerHeight: tileRadius, transform: nil)

        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -16 * s),
            blur: 32 * s,
            color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.34)
        )
        ctx.addPath(tilePath)
        ctx.setFillColor(CGColor(red: 0.04, green: 0.18, blue: 0.16, alpha: 1.0))
        ctx.fillPath()
        ctx.restoreGState()

        // Squircle gradient fill + radial glow
        ctx.saveGState()
        ctx.addPath(tilePath)
        ctx.clip()

        if let bgGrad = CGGradient(
            colorsSpace: colorSpace,
            colors: [
                CGColor(red: 0.08, green: 0.42, blue: 0.31, alpha: 1.0),
                CGColor(red: 0.05, green: 0.25, blue: 0.21, alpha: 1.0),
                CGColor(red: 0.03, green: 0.13, blue: 0.14, alpha: 1.0)
            ] as CFArray,
            locations: [0.0, 0.55, 1.0]
        ) {
            ctx.drawLinearGradient(
                bgGrad,
                start: CGPoint(x: 140 * s, y: 924 * s),
                end: CGPoint(x: 884 * s, y: 100 * s),
                options: []
            )
        }

        if let glowGrad = CGGradient(
            colorsSpace: colorSpace,
            colors: [
                CGColor(red: 0.18, green: 0.86, blue: 0.54, alpha: 0.26),
                CGColor(red: 0.18, green: 0.86, blue: 0.54, alpha: 0.0)
            ] as CFArray,
            locations: [0.0, 1.0]
        ) {
            ctx.drawRadialGradient(
                glowGrad,
                startCenter: CGPoint(x: 430 * s, y: 780 * s),
                startRadius: 0,
                endCenter: CGPoint(x: 430 * s, y: 780 * s),
                endRadius: 480 * s,
                options: []
            )
        }

        // Subtle inner rim highlight
        let insetRect = tileRect.insetBy(dx: 3 * s, dy: 3 * s)
        let insetPath = CGPath(roundedRect: insetRect, cornerWidth: tileRadius - 3 * s, cornerHeight: tileRadius - 3 * s, transform: nil)
        ctx.addPath(insetPath)
        ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.16))
        ctx.setLineWidth(6 * s)
        ctx.strokePath()
        ctx.restoreGState()

        // 2. Three-tier server stack (Ops Manager + 3-node AppDB RS)
        let bladeYs: [(y: CGFloat, alpha: CGFloat)] = [
            (630, 0.97),
            (474, 0.91),
            (318, 0.85)
        ]

        for (idx, item) in bladeYs.enumerated() {
            let bladeRect = CGRect(x: 204 * s, y: item.y * s, width: 516 * s, height: 118 * s)
            let bladePath = CGPath(roundedRect: bladeRect, cornerWidth: 28 * s, cornerHeight: 28 * s, transform: nil)

            ctx.saveGState()
            ctx.setShadow(
                offset: CGSize(width: 0, height: -8 * s),
                blur: 18 * s,
                color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.25)
            )
            ctx.addPath(bladePath)
            ctx.setFillColor(CGColor(red: 0.95, green: 0.99, blue: 0.97, alpha: item.alpha))
            ctx.fillPath()
            ctx.restoreGState()

            let midY = (item.y + 59) * s

            // Active node LED indicator
            let ledCenter = CGPoint(x: 268 * s, y: midY)
            let ledGlowRect = CGRect(x: ledCenter.x - 28 * s, y: ledCenter.y - 28 * s, width: 56 * s, height: 56 * s)
            ctx.setFillColor(CGColor(red: 0.10, green: 0.78, blue: 0.45, alpha: 0.22))
            ctx.fillEllipse(in: ledGlowRect)

            let ledRect = CGRect(x: ledCenter.x - 18 * s, y: ledCenter.y - 18 * s, width: 36 * s, height: 36 * s)
            ctx.setFillColor(CGColor(red: 0.08, green: 0.74, blue: 0.42, alpha: 1.0))
            ctx.fillEllipse(in: ledRect)

            // Telemetry bars
            let primaryBar = CGRect(x: 320 * s, y: midY + 6 * s, width: 214 * s, height: 18 * s)
            ctx.addPath(CGPath(roundedRect: primaryBar, cornerWidth: 9 * s, cornerHeight: 9 * s, transform: nil))
            ctx.setFillColor(CGColor(red: 0.07, green: 0.24, blue: 0.20, alpha: 0.82))
            ctx.fillPath()

            let secondaryWidth: CGFloat = (idx == 0 ? 156 : 130) * s
            let secondaryBar = CGRect(x: 320 * s, y: midY - 22 * s, width: secondaryWidth, height: 14 * s)
            ctx.addPath(CGPath(roundedRect: secondaryBar, cornerWidth: 7 * s, cornerHeight: 7 * s, transform: nil))
            ctx.setFillColor(CGColor(red: 0.12, green: 0.42, blue: 0.34, alpha: 0.55))
            ctx.fillPath()

            // Right-side rack vents on upper two blades
            if idx < 2 {
                for ventX in [630.0, 662.0] {
                    let ventRect = CGRect(x: ventX * s, y: midY - 24 * s, width: 12 * s, height: 48 * s)
                    ctx.addPath(CGPath(roundedRect: ventRect, cornerWidth: 6 * s, cornerHeight: 6 * s, transform: nil))
                    ctx.setFillColor(CGColor(red: 0.07, green: 0.24, blue: 0.20, alpha: 0.28))
                    ctx.fillPath()
                }
            }
        }

        // 3. Bottom-right Launch badge
        let badgeCenter = CGPoint(x: 706 * s, y: 318 * s)
        let outerRingRadius = 158 * s
        let badgeRadius = 140 * s

        ctx.setFillColor(CGColor(red: 0.03, green: 0.15, blue: 0.14, alpha: 1.0))
        ctx.fillEllipse(
            in: CGRect(
                x: badgeCenter.x - outerRingRadius,
                y: badgeCenter.y - outerRingRadius,
                width: outerRingRadius * 2,
                height: outerRingRadius * 2
            )
        )

        let badgeRect = CGRect(
            x: badgeCenter.x - badgeRadius,
            y: badgeCenter.y - badgeRadius,
            width: badgeRadius * 2,
            height: badgeRadius * 2
        )

        ctx.saveGState()
        ctx.addEllipse(in: badgeRect)
        ctx.clip()
        if let badgeGrad = CGGradient(
            colorsSpace: colorSpace,
            colors: [
                CGColor(red: 0.22, green: 0.89, blue: 0.55, alpha: 1.0),
                CGColor(red: 0.05, green: 0.62, blue: 0.38, alpha: 1.0)
            ] as CFArray,
            locations: [0.0, 1.0]
        ) {
            ctx.drawLinearGradient(
                badgeGrad,
                start: CGPoint(x: badgeCenter.x - 60 * s, y: badgeCenter.y + badgeRadius),
                end: CGPoint(x: badgeCenter.x + 60 * s, y: badgeCenter.y - badgeRadius),
                options: []
            )
        }
        ctx.restoreGState()

        ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.28))
        ctx.setLineWidth(4 * s)
        ctx.strokeEllipse(in: badgeRect.insetBy(dx: 3 * s, dy: 3 * s))

        // Crisp upward launch arrow inside badge
        let arrow = CGMutablePath()
        let cx = badgeCenter.x
        let cy = badgeCenter.y
        arrow.move(to: CGPoint(x: cx, y: cy + 78 * s))
        arrow.addLine(to: CGPoint(x: cx + 66 * s, y: cy + 6 * s))
        arrow.addLine(to: CGPoint(x: cx + 28 * s, y: cy + 6 * s))
        arrow.addLine(to: CGPoint(x: cx + 28 * s, y: cy - 72 * s))
        arrow.addLine(to: CGPoint(x: cx - 28 * s, y: cy - 72 * s))
        arrow.addLine(to: CGPoint(x: cx - 28 * s, y: cy + 6 * s))
        arrow.addLine(to: CGPoint(x: cx - 66 * s, y: cy + 6 * s))
        arrow.closeSubpath()

        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -4 * s),
            blur: 10 * s,
            color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.24)
        )
        ctx.addPath(arrow)
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.98))
        ctx.fillPath()
        ctx.restoreGState()
    }
}
