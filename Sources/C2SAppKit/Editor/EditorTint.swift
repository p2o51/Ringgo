import AppKit
import SwiftUI
import C2SCore

/// 编辑器窗口的颜色:从这张截图里取;灰图用系统强调色。浅色 / 深色各一套,都修到看得清(见 `PictureTint`)。
struct EditorTint {
    let accentColor: NSColor
    let onAccentColor: NSColor
    let canvasColor: NSColor

    var accent: Color { Color(nsColor: accentColor) }
    var onAccent: Color { Color(nsColor: onAccentColor) }

    init(picture: CGImage) {
        self.init(key: PictureTint.key(of: Self.pixels(of: picture)))
    }

    init(key: PictureTint.RGB?) {
        func dynamic(_ part: @escaping @Sendable (PictureTint.Palette) -> PictureTint.RGB) -> NSColor {
            NSColor(name: nil) { appearance in
                let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                let colour = part(PictureTint.palette(for: key ?? Self.systemAccent(appearance), dark: dark,
                                                      tintsCanvas: key != nil))
                return NSColor(srgbRed: colour.r, green: colour.g, blue: colour.b, alpha: 1)
            }
        }
        accentColor = dynamic(\.accent)
        onAccentColor = dynamic(\.onAccent)
        canvasColor = dynamic(\.canvas)
    }

    private static func systemAccent(_ appearance: NSAppearance) -> PictureTint.RGB {
        var result = PictureTint.RGB(0, 0.48, 1)
        appearance.performAsCurrentDrawingAppearance {
            if let c = NSColor.controlAccentColor.usingColorSpace(.sRGB) {
                result = PictureTint.RGB(c.redComponent, c.greenComponent, c.blueComponent)
            }
        }
        return result
    }

    /// 缩到 56×56 以内取色(几毫秒,开窗前做完,颜色不会事后跳一下)。
    static func pixels(of image: CGImage) -> [PictureTint.RGB] {
        let side = 56
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return [] }
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let data = context.data else { return [] }
        let bytes = data.bindMemory(to: UInt8.self, capacity: side * side * 4)
        return (0..<side * side).compactMap { i in
            let p = bytes + i * 4
            guard p[3] > 200 else { return nil }
            return PictureTint.RGB(Double(p[0]) / 255, Double(p[1]) / 255, Double(p[2]) / 255)
        }
    }
}
