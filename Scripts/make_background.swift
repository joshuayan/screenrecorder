// DMG 安装窗口背景图：660×400pt @2x（浅色渐变 + 拖拽箭头 + 提示文案）
// 用法: swift make_background.swift <输出路径.png>
import AppKit
import CoreText

let args = CommandLine.arguments
guard args.count >= 2 else {
    print("usage: make_background <out.png>")
    exit(1)
}

let width = 1320.0, height = 800.0
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
guard let ctx = CGContext(data: nil, width: Int(width), height: Int(height),
                          bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
    exit(2)
}

// 浅色渐变底
let colors = [CGColor(red: 0.97, green: 0.97, blue: 0.985, alpha: 1),
              CGColor(red: 0.90, green: 0.91, blue: 0.94, alpha: 1)] as CFArray
let gradient = CGGradient(colorsSpace: cs, colors: colors, locations: [0, 1])!
ctx.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: height), options: [])

// 图标位置（pt，Finder 布局）：app 左上 (180,190)、Applications 左上 (480,190)，图标 128pt
// 换算到 @2x CG 坐标（y 向上）：app 中心 (488, 292)、Applications 中心 (1088, 292)
let accent = CGColor(red: 0.35, green: 0.45, blue: 0.95, alpha: 0.85)

// 拖拽箭头
ctx.setStrokeColor(accent)
ctx.setFillColor(accent)
ctx.setLineWidth(10)
ctx.setLineCap(.round)
ctx.move(to: CGPoint(x: 540, y: 292))
ctx.addLine(to: CGPoint(x: 1000, y: 292))
ctx.strokePath()
ctx.move(to: CGPoint(x: 1040, y: 292))
ctx.addLine(to: CGPoint(x: 975, y: 326))
ctx.addLine(to: CGPoint(x: 975, y: 258))
ctx.closePath()
ctx.fillPath()

// 提示文案
let text = "拖移 ScreenRecorder 到 Applications 安装" as CFString
let font = CTFontCreateWithName("PingFang SC" as CFString, 42, nil)
let attrs: [CFString: Any] = [
    kCTFontAttributeName: font,
    kCTForegroundColorAttributeName: CGColor(red: 0.25, green: 0.28, blue: 0.35, alpha: 1)
]
if let attrString = CFAttributedStringCreate(nil, text, attrs as CFDictionary) {
    let line = CTLineCreateWithAttributedString(attrString)
    let textWidth = CTLineGetTypographicBounds(line, nil, nil, nil)
    ctx.textPosition = CGPoint(x: (width - textWidth) / 2, y: 90)
    CTLineDraw(line, ctx)
}

guard let image = ctx.makeImage(),
      let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
    exit(3)
}
try! data.write(to: URL(fileURLWithPath: args[1]))
print("背景图已生成: \(args[1]) (\(Int(width))x\(Int(height)))")
