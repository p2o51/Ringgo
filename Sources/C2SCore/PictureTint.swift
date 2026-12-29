import CoreGraphics
import Foundation

/// 编辑器窗口的颜色:从截图里取一个主色,再修到看得清(纯函数)。
///
/// - 只取色相与彩度;明度按对比度定:字 / 按钮与它的底至少 4.5:1,浅色、深色各算一次。
/// - 灰图(几乎没有颜色)取不出来 → nil,调用方改用系统强调色(同样修对比度)。
public enum PictureTint {

    public struct RGB: Equatable, Sendable {
        public var r, g, b: Double
        public init(_ r: Double, _ g: Double, _ b: Double) {
            self.r = r
            self.g = g
            self.b = b
        }
    }

    public struct Palette: Equatable, Sendable {
        /// 正在用的工具、「完成」的底。
        public var accent: RGB
        /// 「完成」上的字。
        public var onAccent: RGB
        /// 图四周的底色。
        public var canvas: RGB
    }

    public static let minimumContrast = 4.5
    /// 工具栏的底(浅 / 深)。
    public static let lightBar = RGB(0.97, 0.97, 0.97), darkBar = RGB(0.17, 0.17, 0.17)
    public static let neutralLight = RGB(0.925, 0.925, 0.925), neutralDark = RGB(0.115, 0.115, 0.115)

    // MARK: 取主色

    /// 从缩小后的像素里取主色;有颜色的部分太少 → nil。
    public static func key(of pixels: [RGB]) -> RGB? {
        guard !pixels.isEmpty else { return nil }
        let bins = 24
        var weight = [Double](repeating: 0, count: bins)
        var sum = [(l: Double, a: Double, b: Double)](repeating: (0, 0, 0), count: bins)
        var coloured = 0
        for pixel in pixels {
            let lab = oklab(pixel)
            let chroma = hypot(lab.a, lab.b)
            guard chroma > 0.035, lab.l > 0.12, lab.l < 0.97 else { continue }
            coloured += 1
            let hue = atan2(lab.b, lab.a) / (2 * .pi) + 0.5
            let bin = min(bins - 1, Int(hue * Double(bins)))
            let w = chroma * chroma // 鲜明的一小块比大片淡底更像「这张图的颜色」
            weight[bin] += w
            sum[bin].l += lab.l * w
            sum[bin].a += lab.a * w
            sum[bin].b += lab.b * w
        }
        guard Double(coloured) / Double(pixels.count) > 0.03 else { return nil }
        // 相邻三格一起看,颜色落在格子边界上也不会分票
        func around(_ i: Int) -> [Int] { [(i + bins - 1) % bins, i, (i + 1) % bins] }
        let best = (0..<bins).max { x, y in
            around(x).reduce(0) { $0 + weight[$1] } < around(y).reduce(0) { $0 + weight[$1] }
        } ?? 0
        let total = around(best).reduce(0) { $0 + weight[$1] }
        guard total > 0 else { return nil }
        var mean = (l: 0.0, a: 0.0, b: 0.0)
        for i in around(best) {
            mean.l += sum[i].l / total
            mean.a += sum[i].a / total
            mean.b += sum[i].b / total
        }
        return rgb(l: mean.l, a: mean.a, b: mean.b)
    }

    // MARK: 配色

    /// `tintsCanvas = false`:底色保持中性(灰图用系统强调色时)。
    public static func palette(for key: RGB, dark: Bool, tintsCanvas: Bool = true) -> Palette {
        let lab = oklab(key)
        let chroma = min(hypot(lab.a, lab.b), 0.17)
        let hue = atan2(lab.b, lab.a)
        func colour(_ l: Double, _ c: Double) -> RGB { rgb(l: l, a: cos(hue) * c, b: sin(hue) * c) }

        let canvas = tintsCanvas ? (dark ? colour(0.215, min(chroma, 0.014)) : colour(0.935, min(chroma, 0.012)))
                                 : (dark ? neutralDark : neutralLight)
        let bar = dark ? darkBar : lightBar
        let white = RGB(1, 1, 1), ink = RGB(0.06, 0.07, 0.07)
        var l = dark ? max(lab.l, 0.62) : min(lab.l, 0.62)
        var accent = colour(l, chroma)
        // 一步一步修明度,直到按钮上的字、工具栏上的图标、操作条上的字都够清楚
        for _ in 0..<80 {
            let onIt = dark ? contrast(accent, ink) : contrast(accent, white)
            if min(onIt, contrast(accent, bar), contrast(accent, canvas)) >= minimumContrast { break }
            l += dark ? 0.008 : -0.008
            accent = colour(l, chroma)
        }
        return Palette(accent: accent, onAccent: dark ? ink : white, canvas: canvas)
    }

    // MARK: 对比度与 OKLab

    public static func contrast(_ x: RGB, _ y: RGB) -> Double {
        let a = luminance(x), b = luminance(y)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    static func luminance(_ c: RGB) -> Double {
        0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b)
    }

    private static func linear(_ v: Double) -> Double {
        v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }

    private static func encoded(_ v: Double) -> Double {
        let v = min(1, max(0, v))
        return v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055
    }

    static func oklab(_ c: RGB) -> (l: Double, a: Double, b: Double) {
        let r = linear(c.r), g = linear(c.g), b = linear(c.b)
        let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
        let m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
        let s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
        return (0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
                1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
                0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s)
    }

    static func rgb(l lightness: Double, a: Double, b: Double) -> RGB {
        func cube(_ v: Double) -> Double { v * v * v }
        let l = cube(lightness + 0.3963377774 * a + 0.2158037573 * b)
        let m = cube(lightness - 0.1055613458 * a - 0.0638541728 * b)
        let s = cube(lightness - 0.0894841775 * a - 1.2914855480 * b)
        return RGB(encoded(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s),
                   encoded(-1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s),
                   encoded(-0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s))
    }
}
