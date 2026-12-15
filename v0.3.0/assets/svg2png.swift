import Foundation
import AppKit

// 用法: svg2png <input.svg> <output.png> <size>
// 用 macOS 原生 NSImage 渲染 SVG（支持渐变/透明），输出精确 size×size 的 PNG。
let args = CommandLine.arguments
guard args.count >= 4 else { exit(2) }
let svgPath = args[1], outPath = args[2], size = Int(args[3])!
guard let img = NSImage(contentsOfFile: svgPath) else { print("ERR load svg"); exit(3) }
img.size = NSMakeSize(CGFloat(size), CGFloat(size))
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
img.draw(in: NSMakeRect(0, 0, CGFloat(size), CGFloat(size)))
NSGraphicsContext.restoreGraphicsState()
guard let png = rep.representation(using: .png, properties: [:]) else { print("ERR png"); exit(4) }
try! png.write(to: URL(fileURLWithPath: outPath))
print("OK \(size)x\(size) -> \(outPath)")
