// Only the offline Python generator invokes this helper, on bounded private copies.
import CoreGraphics
import Foundation
import ImageIO

private let side = 30
private let digits = Array("0123456789abcdef".utf8)
private let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

private func pixels(at path: String) -> String? {
    let url = URL(fileURLWithPath: path) as CFURL
    guard let source = CGImageSourceCreateWithURL(url, [kCGImageSourceShouldCache: false] as CFDictionary),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? Int,
          let height = properties[kCGImagePropertyPixelHeight] as? Int,
          (1...4096).contains(width), (1...4096).contains(height),
          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
              kCGImageSourceCreateThumbnailFromImageAlways: true,
              kCGImageSourceCreateThumbnailWithTransform: true,
              kCGImageSourceThumbnailMaxPixelSize: 256,
          ] as CFDictionary) else { return nil }

    var rgba = [UInt8](repeating: 0, count: side * side * 4)
    let rendered = rgba.withUnsafeMutableBytes { bytes -> Bool in
        let bitmap = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(data: bytes.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                  bytesPerRow: side * 4, space: sRGB, bitmapInfo: bitmap) else { return false }
        let scale = CGFloat(side) / CGFloat(min(image.width, image.height))
        let w = CGFloat(image.width) * scale, h = CGFloat(image.height) * scale
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: (CGFloat(side) - w) / 2, y: (CGFloat(side) - h) / 2, width: w, height: h))
        return true
    }
    guard rendered else { return nil }

    var hex = [UInt8]()
    hex.reserveCapacity(rgba.count * 2)
    var visible = false
    for offset in stride(from: 0, to: rgba.count, by: 4) {
        let alpha = Int(rgba[offset + 3])
        visible = visible || alpha > 0
        for channel in 0...3 {
            var value = Int(rgba[offset + channel])
            if channel != 3, alpha > 0, alpha < 255 {
                value = min(255, (value * 255 + alpha / 2) / alpha)
            }
            hex.append(digits[value >> 4])
            hex.append(digits[value & 15])
        }
    }
    return visible ? String(decoding: hex, as: UTF8.self) : nil
}

for path in CommandLine.arguments.dropFirst() {
    print(pixels(at: path) ?? "")
}
