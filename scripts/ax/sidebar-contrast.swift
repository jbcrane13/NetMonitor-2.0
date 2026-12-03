// Measures contrast on pixels (#540). Usage: sidebar-contrast <window.png> <x> <y> <w> <h> <window width in points> [<base #RRGGBB>]
// x y w h: the row's icon frame in window points (axdrive frame). The row's fill is the most common
// color around it; the marker (3 pt wide, left of the icon) is the pixel farthest from the fill in
// its columns, the icon the pixel farthest from the fill in the icon frame (an antialiased edge reads
// lower, so the ratio is conservative). The scale (1x or 2x) is the PNG's width over the window's.
// Prints: fill=#RRGGBB marker=#RRGGBB:ratio icon=#RRGGBB:ratio
// With the sidebar's base colour (an unselected row's fill) it adds the fill against the base and the
// row's edge (the pixel farthest from the fill in the column between marker and icon, 12 pt above and
// below the icon, where an Increase Contrast outline is drawn) against the fill and the base:
//   base=#RRGGBB:fill-vs-base edge=#RRGGBB:vs-fill:vs-base
import CoreGraphics
import Foundation
import ImageIO

guard [7, 8].contains(CommandLine.arguments.count),
      let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: CommandLine.arguments[1]) as CFURL, nil),
      let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
    print("usage: sidebar-contrast <window.png> <x> <y> <w> <h> <window width pt> [<base #RRGGBB>]")
    exit(2)
}

let width = image.width, height = image.height
var pixels = [UInt8](repeating: 0, count: width * height * 4)
guard let space = CGColorSpace(name: CGColorSpace.sRGB),
      let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                              space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { exit(2) }
context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

typealias RGB = (r: Int, g: Int, b: Int)
func pixel(_ x: Int, _ y: Int) -> RGB { let i = (y * width + x) * 4
    return (Int(pixels[i]), Int(pixels[i + 1]), Int(pixels[i + 2]))
}

func luminance(_ color: RGB) -> Double {
    func linear(_ value: Int) -> Double {
        let unit = Double(value) / 255
        return unit <= 0.03928 ? unit / 12.92 : pow((unit + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * linear(color.r) + 0.7152 * linear(color.g) + 0.0722 * linear(color.b)
}

func ratio(_ first: RGB, _ second: RGB) -> Double {
    let lumFirst = luminance(first), lumSecond = luminance(second)
    return (max(lumFirst, lumSecond) + 0.05) / (min(lumFirst, lumSecond) + 0.05)
}

func hex(_ color: RGB) -> String { String(format: "#%02X%02X%02X", color.r, color.g, color.b) }

let scale = Double(width) / (Double(CommandLine.arguments[6]) ?? 1)
let frameValues = CommandLine.arguments[2...5].compactMap(Double.init)
guard frameValues.count == 4 else { exit(2) }
let (fx, fy, fw, fh) = (frameValues[0], frameValues[1], frameValues[2], frameValues[3])
// The row band: the icon's rows, 3 pt either side; columns from before the marker to after the icon.
let rows = Int((fy - 3) * scale)..<Int((fy + fh + 3) * scale)
let bandColumns = Int((fx - 22) * scale)..<Int((fx + fw + 2) * scale)
var counts: [Int: Int] = [:]
for y in rows { for x in bandColumns { let color = pixel(x, y)
    counts[(color.r << 16) | (color.g << 8) | color.b, default: 0] += 1
} }
guard let modal = counts.max(by: { $0.value < $1.value })?.key else { exit(2) }
let fill: RGB = (modal >> 16, (modal >> 8) & 255, modal & 255)

func farthest(columns: Range<Int>, rows: Range<Int> = rows) -> RGB {
    var best = fill, bestDistance = -1
    for y in rows { for x in columns { let color = pixel(x, y)
        let distance = abs(color.r - fill.r) + abs(color.g - fill.g) + abs(color.b - fill.b)
        if distance > bestDistance {
            bestDistance = distance
            best = color
        }
    } }
    return best
}

let marker = farthest(columns: Int((fx - 20) * scale)..<Int((fx - 8) * scale))
let icon = farthest(columns: Int(fx * scale)..<Int((fx + fw) * scale))
var line = "fill=\(hex(fill)) marker=\(hex(marker)):\(String(format: "%.2f", ratio(marker, fill))) icon=\(hex(icon)):\(String(format: "%.2f", ratio(icon, fill)))"
if CommandLine.arguments.count == 8, let value = Int(CommandLine.arguments[7].dropFirst(), radix: 16) {
    let base: RGB = (value >> 16, (value >> 8) & 255, value & 255)
    let column = Int((fx - 5) * scale)..<Int((fx - 3) * scale)
    let edge = farthest(columns: column, rows: max(0, Int((fy - 12) * scale))..<min(height, Int((fy + fh + 12) * scale)))
    line += " base=\(hex(base)):\(String(format: "%.2f", ratio(fill, base)))"
    line += " edge=\(hex(edge)):\(String(format: "%.2f", ratio(edge, fill))):\(String(format: "%.2f", ratio(edge, base)))"
}

print(line)
