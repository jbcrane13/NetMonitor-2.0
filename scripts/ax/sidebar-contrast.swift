// Measures contrast on pixels (#540). Usage: sidebar-contrast <window.png> <x> <y> <w> <h> <window width in points>
// x y w h: the row's icon frame in window points (axdrive frame). The row's fill is the most common
// color around it; the marker (3 pt wide, left of the icon) is the pixel farthest from the fill in
// its columns, the icon the pixel farthest from the fill in the icon frame (an antialiased edge reads
// lower, so the ratio is conservative). The scale (1x or 2x) is the PNG's width over the window's.
// Prints: fill=#RRGGBB marker=#RRGGBB:ratio icon=#RRGGBB:ratio
import CoreGraphics
import Foundation
import ImageIO

guard CommandLine.arguments.count == 7,
      let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: CommandLine.arguments[1]) as CFURL, nil),
      let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
    print("usage: sidebar-contrast <window.png> <x> <y> <w> <h> <window width pt>")
    exit(2)
}

let width = image.width, height = image.height
var pixels = [UInt8](repeating: 0, count: width * height * 4)
let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

typealias RGB = (r: Int, g: Int, b: Int)
func pixel(_ x: Int, _ y: Int) -> RGB { let i = (y * width + x) * 4
    return (Int(pixels[i]), Int(pixels[i + 1]), Int(pixels[i + 2]))
}

func luminance(_ c: RGB) -> Double {
    func lin(_ v: Int) -> Double { let s = Double(v) / 255
        return s <= 0.03928 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b)
}

func ratio(_ a: RGB, _ b: RGB) -> Double {
    let la = luminance(a), lb = luminance(b)
    return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
}

func hex(_ c: RGB) -> String { String(format: "#%02X%02X%02X", c.r, c.g, c.b) }

let scale = Double(width) / (Double(CommandLine.arguments[6]) ?? 1)
let frameValues = CommandLine.arguments[2...5].compactMap(Double.init)
guard frameValues.count == 4 else { exit(2) }
let (fx, fy, fw, fh) = (frameValues[0], frameValues[1], frameValues[2], frameValues[3])
// The row band: the icon's rows, 3 pt either side; columns from before the marker to after the icon.
let rows = Int((fy - 3) * scale)..<Int((fy + fh + 3) * scale)
let bandColumns = Int((fx - 22) * scale)..<Int((fx + fw + 2) * scale)
var counts: [Int: Int] = [:]
for y in rows { for x in bandColumns { let c = pixel(x, y)
    counts[(c.r << 16) | (c.g << 8) | c.b, default: 0] += 1
} }
let modal = counts.max { $0.value < $1.value }!.key
let fill: RGB = (modal >> 16, (modal >> 8) & 255, modal & 255)

func farthest(columns: Range<Int>) -> RGB {
    var best = fill, bestDistance = -1
    for y in rows { for x in columns { let c = pixel(x, y)
        let d = abs(c.r - fill.r) + abs(c.g - fill.g) + abs(c.b - fill.b)
        if d > bestDistance {
            bestDistance = d
            best = c
        }
    } }
    return best
}

let marker = farthest(columns: Int((fx - 20) * scale)..<Int((fx - 8) * scale))
let icon = farthest(columns: Int(fx * scale)..<Int((fx + fw) * scale))
print("fill=\(hex(fill)) marker=\(hex(marker)):\(String(format: "%.2f", ratio(marker, fill))) icon=\(hex(icon)):\(String(format: "%.2f", ratio(icon, fill)))")
