// Draws Halo's icons from code (no design files needed to rebuild them):
//   Resources/AppIcon.icns         app icon, "lid glow": a closed lid with a glowing amber dot
//   Resources/MenuBarIcon.pdf      menu bar template glyph, Halo on  (lid + dot)
//   Resources/MenuBarIconOff.pdf   menu bar template glyph, Halo off (lid only)
// Usage: swift scripts/make_icons.swift   (run from the repository root)
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let tile = CGColor(red: 0x14 / 255, green: 0x16 / 255, blue: 0x1B / 255, alpha: 1)
let lid = CGColor(red: 0xF4 / 255, green: 0xF3 / 255, blue: 0xEE / 255, alpha: 1)
func amber(_ a: CGFloat) -> CGColor { CGColor(red: 1, green: 0xB0 / 255, blue: 0x20 / 255, alpha: a) }

/// App icon on a 1024 grid (macOS template: 824 pt body, 100 pt margin), y axis pointing down.
func drawAppIcon(_ c: CGContext, size: CGFloat) {
    c.saveGState()
    c.translateBy(x: 0, y: size)
    c.scaleBy(x: size / 1024, y: -size / 1024)
    c.addPath(CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824), cornerWidth: 185, cornerHeight: 185, transform: nil))
    c.setFillColor(tile)
    c.fillPath()
    c.addPath(CGPath(roundedRect: CGRect(x: 232, y: 302, width: 560, height: 400), cornerWidth: 40, cornerHeight: 40, transform: nil))
    c.setStrokeColor(lid)
    c.setLineWidth(30)
    c.strokePath()
    for (r, a) in [(138.0, 0.14), (96.0, 0.32), (54.0, 1.0)] {
        c.setFillColor(amber(a))
        c.fillEllipse(in: CGRect(x: 512 - r, y: 502 - r, width: 2 * r, height: 2 * r))
    }
    c.restoreGState()
}

/// Menu bar glyph on an 18 × 18 pt grid, y axis pointing down. Black only: macOS tints template images.
func drawGlyph(_ c: CGContext, on: Bool) {
    c.saveGState()
    c.translateBy(x: 0, y: 18)
    c.scaleBy(x: 1, y: -1)
    c.setStrokeColor(CGColor(gray: 0, alpha: 1))
    c.setFillColor(CGColor(gray: 0, alpha: 1))
    c.addPath(CGPath(roundedRect: CGRect(x: 2, y: 3.5, width: 14, height: 11), cornerWidth: 2, cornerHeight: 2, transform: nil))
    c.setLineWidth(on ? 1.6 : 1.4)
    c.strokePath()
    if on { c.fillEllipse(in: CGRect(x: 9 - 2.1, y: 9 - 2.1, width: 4.2, height: 4.2)) }
    c.restoreGState()
}

func png(size: Int, to url: URL) {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let c = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { fatalError("context") }
    c.interpolationQuality = .high
    c.setShouldAntialias(true)
    drawAppIcon(c, size: CGFloat(size))
    guard let img = c.makeImage(),
          let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { fatalError("png") }
    CGImageDestinationAddImage(dest, img, nil)
    guard CGImageDestinationFinalize(dest) else { fatalError("write \(url.path)") }
}

func pdf(on: Bool, to url: URL) {
    var box = CGRect(x: 0, y: 0, width: 18, height: 18)
    guard let c = CGContext(url as CFURL, mediaBox: &box, nil) else { fatalError("pdf") }
    c.beginPDFPage(nil)
    drawGlyph(c, on: on)
    c.endPDFPage()
    c.closePDF()
}

let fm = FileManager.default
let resources = URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("Resources")
let iconset = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("AppIcon-\(getpid()).iconset")
try fm.createDirectory(at: resources, withIntermediateDirectories: true)
try? fm.removeItem(at: iconset)
try fm.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    png(size: base, to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    png(size: base * 2, to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", resources.appendingPathComponent("AppIcon.icns").path]
try iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else { fatalError("iconutil failed") }
png(size: 1024, to: resources.appendingPathComponent("AppIcon-1024.png"))  // for the README
pdf(on: true, to: resources.appendingPathComponent("MenuBarIcon.pdf"))
pdf(on: false, to: resources.appendingPathComponent("MenuBarIconOff.pdf"))
try? fm.removeItem(at: iconset)
print("wrote Resources/AppIcon.icns, AppIcon-1024.png, MenuBarIcon.pdf, MenuBarIconOff.pdf")
