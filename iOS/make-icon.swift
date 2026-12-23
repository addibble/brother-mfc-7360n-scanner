// swift make-icon.swift out.png
import AppKit
let c = CGContext(data: nil, width: 1024, height: 1024, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
func fill(_ r: CGRect, _ radius: CGFloat, _ color: NSColor) { c.setFillColor(color.cgColor); c.addPath(CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)); c.fillPath() }
fill(CGRect(x: 0, y: 0, width: 1024, height: 1024), 0, NSColor(srgbRed: 0.10, green: 0.36, blue: 0.75, alpha: 1))
fill(CGRect(x: 292, y: 200, width: 440, height: 624), 28, .white)
for (i, w) in [300, 300, 220].enumerated() { fill(CGRect(x: 362, y: 690 - i * 70, width: w, height: 26), 13, NSColor(white: 0.78, alpha: 1)) }
fill(CGRect(x: 180, y: 430, width: 664, height: 40), 20, NSColor(srgbRed: 0.20, green: 0.85, blue: 0.65, alpha: 1))
try! NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
