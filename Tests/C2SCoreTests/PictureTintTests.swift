import XCTest
@testable import C2SCore

/// 编辑器窗口从截图取色:取得到主色、灰图取不到、修完一定看得清。
final class PictureTintTests: XCTestCase {
    private typealias RGB = PictureTint.RGB

    private func picture(_ parts: [(RGB, Int)]) -> [RGB] {
        parts.flatMap { Array(repeating: $0.0, count: $0.1) }
    }

    func testTakesTheVividPartNotTheLargePaleGround() throws {
        let key = try XCTUnwrap(PictureTint.key(of: picture([
            (RGB(1, 1, 1), 500), (RGB(0.72, 0.77, 0.74), 350), (RGB(0.05, 0.42, 0.30), 150),
        ])))
        XCTAssertGreaterThan(key.g, key.r + 0.1)
        XCTAssertGreaterThan(key.g, key.b)
    }

    func testGreyPicturesHaveNoColour() {
        XCTAssertNil(PictureTint.key(of: picture([(RGB(0.9, 0.9, 0.9), 600), (RGB(0.2, 0.2, 0.21), 400)])))
        XCTAssertNil(PictureTint.key(of: picture([(RGB(0.95, 0.95, 0.95), 990), (RGB(0.9, 0.1, 0.1), 10)])),
                     "一个小红点不算这张图的颜色")
        XCTAssertNil(PictureTint.key(of: []))
    }

    func testEveryHueIsReadableInLightAndDark() {
        for step in 0..<72 {
            let hue = Double(step) / 72 * 2 * .pi
            for (l, c) in [(0.3, 0.12), (0.6, 0.2), (0.9, 0.18)] {
                let key = PictureTint.rgb(l: l, a: cos(hue) * c, b: sin(hue) * c)
                for dark in [false, true] {
                    for tints in [false, true] {
                        let p = PictureTint.palette(for: key, dark: dark, tintsCanvas: tints)
                        let bar = dark ? PictureTint.darkBar : PictureTint.lightBar
                        XCTAssertGreaterThanOrEqual(PictureTint.contrast(p.accent, p.onAccent), 4.5)
                        XCTAssertGreaterThanOrEqual(PictureTint.contrast(p.accent, bar), 4.5)
                        XCTAssertGreaterThanOrEqual(PictureTint.contrast(p.accent, p.canvas), 4.5)
                    }
                }
            }
        }
    }

    func testColourRoundTrip() {
        let c = RGB(0.2, 0.55, 0.7), lab = PictureTint.oklab(c), back = PictureTint.rgb(l: lab.l, a: lab.a, b: lab.b)
        XCTAssertEqual(back.r, c.r, accuracy: 0.001)
        XCTAssertEqual(back.g, c.g, accuracy: 0.001)
        XCTAssertEqual(back.b, c.b, accuracy: 0.001)
    }
}
