import AppKit
import Foundation

/// 用 CoreGraphics 画 App 图标并生成 .icns：深蓝底上一页论文，一行被荧光笔标出，右下角是核对通过的对勾。
enum IconMaker {
    static func draw(_ ctx: CGContext, _ s: CGFloat) {
        let u = s / 1024
        let rgb = CGColorSpaceCreateDeviceRGB()
        func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(red: r, green: g, blue: b, alpha: a) }
        // 圆角底
        let bg = CGPath(roundedRect: CGRect(x: 100 * u, y: 100 * u, width: 824 * u, height: 824 * u), cornerWidth: 186 * u, cornerHeight: 186 * u, transform: nil)
        ctx.saveGState()
        ctx.addPath(bg); ctx.clip()
        let grad = CGGradient(colorsSpace: rgb, colors: [color(0.20, 0.33, 0.78), color(0.11, 0.17, 0.42)] as CFArray, locations: [0, 1])!
        ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: 924 * u), end: CGPoint(x: 0, y: 100 * u), options: [])
        ctx.restoreGState()
        // 纸
        let page = CGRect(x: 292 * u, y: 232 * u, width: 440 * u, height: 560 * u)
        ctx.setShadow(offset: CGSize(width: 0, height: -10 * u), blur: 30 * u, color: color(0, 0, 0, 0.3))
        ctx.addPath(CGPath(roundedRect: page, cornerWidth: 34 * u, cornerHeight: 34 * u, transform: nil))
        ctx.setFillColor(color(0.98, 0.98, 0.97)); ctx.fillPath()
        ctx.setShadow(offset: .zero, blur: 0, color: nil)
        // 标题和正文行
        func line(_ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ c: CGColor, x: CGFloat = 346) {
            ctx.addPath(CGPath(roundedRect: CGRect(x: x * u, y: y * u, width: w * u, height: h * u), cornerWidth: h * u / 2, cornerHeight: h * u / 2, transform: nil))
            ctx.setFillColor(c); ctx.fillPath()
        }
        line(700, 250, 30, color(0.16, 0.22, 0.42))
        let grey = color(0.72, 0.75, 0.82)
        line(632, 332, 18, grey); line(586, 300, 18, grey)
        // 荧光笔标出的一行
        ctx.addPath(CGPath(roundedRect: CGRect(x: 334 * u, y: 520 * u, width: 356 * u, height: 46 * u), cornerWidth: 10 * u, cornerHeight: 10 * u, transform: nil))
        ctx.setFillColor(color(1.0, 0.86, 0.25)); ctx.fillPath()
        line(534, 310, 18, color(0.35, 0.33, 0.20))
        line(474, 332, 18, grey); line(428, 260, 18, grey); line(382, 300, 18, grey); line(336, 180, 18, grey)
        // 对勾
        let c = CGPoint(x: 700 * u, y: 286 * u)
        ctx.setShadow(offset: CGSize(width: 0, height: -6 * u), blur: 16 * u, color: color(0, 0, 0, 0.3))
        ctx.addEllipse(in: CGRect(x: c.x - 104 * u, y: c.y - 104 * u, width: 208 * u, height: 208 * u))
        ctx.setFillColor(color(0.20, 0.72, 0.42)); ctx.fillPath()
        ctx.setShadow(offset: .zero, blur: 0, color: nil)
        ctx.setStrokeColor(color(1, 1, 1)); ctx.setLineWidth(30 * u); ctx.setLineCap(.round); ctx.setLineJoin(.round)
        ctx.move(to: CGPoint(x: c.x - 46 * u, y: c.y + 2 * u))
        ctx.addLine(to: CGPoint(x: c.x - 12 * u, y: c.y - 34 * u))
        ctx.addLine(to: CGPoint(x: c.x + 50 * u, y: c.y + 38 * u))
        ctx.strokePath()
    }

    static func png(_ size: Int) -> Data? {
        guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        draw(ctx, CGFloat(size))
        guard let img = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])
    }

    static func make() -> Bool {
        let fm = FileManager.default
        let out = URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("Resources/AppIcon")
        let set = out.appendingPathComponent("AppIcon.iconset")
        try? fm.removeItem(at: set)
        try? fm.createDirectory(at: set, withIntermediateDirectories: true)
        for (name, size) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128), ("128x128@2x", 256),
                             ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
            guard let d = png(size) else { return false }
            try? d.write(to: set.appendingPathComponent("icon_\(name).png"))
        }
        try? png(512)?.write(to: out.appendingPathComponent("preview.png"))
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
        p.arguments = ["-c", "icns", set.path, "-o", out.appendingPathComponent("AppIcon.icns").path]
        try? p.run()
        p.waitUntilExit()
        try? fm.removeItem(at: set)
        return p.terminationStatus == 0
    }
}
