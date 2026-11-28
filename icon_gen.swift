// icon_gen.swift — 生成应用图标 iconset（深色渐变圆角底 + ⏳ + 进度条）
// 用法: swift icon_gen.swift <输出目录>
import AppKit

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.iconset"
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

func render(px: Int) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let rect = NSRect(x: 0, y: 0, width: px, height: px)
    let path = NSBezierPath(roundedRect: rect, xRadius: CGFloat(px) * 0.185, yRadius: CGFloat(px) * 0.185)
    path.addClip()
    NSGradient(colors: [NSColor(red: 0.09, green: 0.10, blue: 0.14, alpha: 1),
                        NSColor(red: 0.17, green: 0.20, blue: 0.30, alpha: 1)])!.draw(in: path, angle: -90)
    // 底部“排队进度”条
    let barH = CGFloat(px) * 0.05
    let barRect = NSRect(x: CGFloat(px) * 0.20, y: CGFloat(px) * 0.16, width: CGFloat(px) * 0.60, height: barH)
    NSColor(white: 1.0, alpha: 0.25).setFill()
    NSBezierPath(roundedRect: barRect, xRadius: barH / 2, yRadius: barH / 2).fill()
    let done = NSRect(x: barRect.origin.x, y: barRect.origin.y, width: barRect.width * 0.72, height: barH)
    NSColor(red: 0.42, green: 0.98, blue: 0.55, alpha: 1).setFill()
    NSBezierPath(roundedRect: done, xRadius: barH / 2, yRadius: barH / 2).fill()
    // 主体 emoji
    let para = NSMutableParagraphStyle()
    para.alignment = .center
    NSAttributedString(string: "⏳", attributes: [.font: NSFont.systemFont(ofSize: CGFloat(px) * 0.46),
                                                 .paragraphStyle: para])
        .draw(in: NSRect(x: 0, y: CGFloat(px) * 0.24, width: CGFloat(px), height: CGFloat(px) * 0.68))
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

func write(_ px: Int, _ name: String) {
    let data = render(px: px).representation(using: .png, properties: [:])!
    try! data.write(to: URL(fileURLWithPath: "\(outDir)/\(name)"))
}

for s in [16, 32, 128, 256, 512] {
    write(s, "icon_\(s)x\(s).png")
    write(s * 2, "icon_\(s)x\(s)@2x.png")
}
print("iconset 已生成: \(outDir)")
