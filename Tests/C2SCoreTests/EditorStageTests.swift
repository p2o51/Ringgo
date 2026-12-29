import XCTest
@testable import C2SCore

/// 截图编辑器的舞台几何:结果面板往哪一侧、窗口长多少、长不了时图让多少;以及共用的那条弹簧。
final class EditorStageTests: XCTestCase {

    private let screen = CGRect(x: 0, y: 0, width: 1920, height: 1050)
    private let window = CGRect(x: 400, y: 200, width: 876, height: 690)
    private let picture = CGSize(width: 780, height: 500)

    private func input(window: CGRect? = nil, picture: CGSize? = nil, zoom: CGFloat? = nil,
                       canGrow: Bool = true) -> EditorStage.Input {
        EditorStage.Input(window: window ?? self.window, screen: screen, chrome: 52,
                          picture: picture ?? self.picture, zoom: zoom, canGrow: canGrow)
    }

    private func place(_ sheet: EditorStage.Sheet?, _ input: EditorStage.Input) -> EditorStage.Layout {
        EditorStage.layout(sheet: sheet, side: sheet.map { EditorStage.side(for: $0, input: input) } ?? .right,
                           input: input)
    }

    func testWindowGrowsToTheRightAndNothingInItMoves() {
        let layout = place(.full, input())
        XCTAssertEqual(layout.side, .right)
        XCTAssertEqual(layout.window, CGRect(x: 400, y: 200, width: 876 + EditorStage.reserve, height: 690))
        XCTAssertEqual(layout.barWidth, 876)
        // 图的视口 = 原来那么宽
        XCTAssertEqual(layout.window.width - layout.trailing, 876)
        // 整页:占满新长出来的那一条
        XCTAssertEqual(layout.sheet, CGRect(x: 876, y: 66, width: 390, height: 610))
    }

    func testClosedIsTheWindowItself() {
        let layout = place(nil, input())
        XCTAssertEqual(layout.window, window)
        XCTAssertNil(layout.sheet)
        XCTAssertEqual(layout.trailing, 0)
        XCTAssertEqual(layout.bottom, 0)
    }

    func testAtTheScreenEdgeThePictureMakesRoomAndTheBarStaysFree() throws {
        let edge = CGRect(x: 1920 - 976, y: 200, width: 876, height: 690) // 右边只剩 100
        let layout = place(.full, input(window: edge))
        XCTAssertEqual(layout.window.minX, edge.minX)
        XCTAssertEqual(layout.window.maxX, screen.maxX)
        XCTAssertEqual(layout.trailing, EditorStage.reserve)
        let sheet = try XCTUnwrap(layout.sheet)
        XCTAssertLessThan(sheet.minX, layout.barWidth)
        XCTAssertLessThanOrEqual(sheet.maxY, 690 - EditorStage.barZone)
    }

    func testWindowThatMayNotGrowKeepsItsSize() throws {
        let layout = place(.content(height: 2000, wideHeight: 1500), input(canGrow: false))
        XCTAssertEqual(layout.window, window)
        XCTAssertEqual(layout.trailing, EditorStage.reserve)
        let sheet = try XCTUnwrap(layout.sheet)
        XCTAssertEqual(sheet.maxX, 876 - EditorStage.margin)
        XCTAssertLessThanOrEqual(sheet.maxY, 690 - EditorStage.barZone)
        XCTAssertGreaterThanOrEqual(sheet.minY, 52)
    }

    func testSmallPictureGetsTheAnswerBesideItAsOneCentredGroup() throws {
        let small = CGSize(width: 250, height: 150)
        let layout = place(.content(height: 180, wideHeight: 160), input(picture: small))
        XCTAssertEqual(layout.side, .beside)
        XCTAssertEqual(layout.window, window)
        let sheet = try XCTUnwrap(layout.sheet)
        let pictureX = sheet.minX - EditorStage.pictureGap - small.width
        XCTAssertEqual(pictureX, 876 - sheet.maxX, accuracy: 0.5)
        // 图自己的视口正好把它放到 pictureX
        XCTAssertEqual((876 - layout.trailing - small.width) / 2, pictureX, accuracy: 0.5)
    }

    func testSmallPictureStillShowsAGooglePageOnTheRight() {
        XCTAssertEqual(place(.full, input(picture: CGSize(width: 250, height: 150))).side, .right)
    }

    func testVeryWidePictureGetsTheAnswerBelow() throws {
        let wide = CGRect(x: 300, y: 300, width: 1276, height: 620)
        let layout = place(.content(height: 300, wideHeight: 240),
                           input(window: wide, picture: CGSize(width: 1180, height: 250)))
        XCTAssertEqual(layout.side, .below)
        XCTAssertEqual(layout.window.maxY, wide.maxY) // 上边不动
        XCTAssertEqual(layout.window.width, wide.width)
        let sheet = try XCTUnwrap(layout.sheet)
        XCTAssertEqual(sheet.width, EditorStage.wideSheetWidth)
        XCTAssertGreaterThanOrEqual(sheet.minY, 52 + EditorStage.canvasTop + 250)
        XCTAssertLessThanOrEqual(sheet.maxY, layout.window.height - EditorStage.canvasBottom + 0.5)
    }

    func testAnswerGrowingLongerOnlyGetsTaller() throws {
        var last: CGFloat = 0
        for height in stride(from: CGFloat(60), through: 1400, by: 40) {
            let layout = EditorStage.layout(sheet: .content(height: height, wideHeight: height), side: .right,
                                            input: input())
            let sheet = try XCTUnwrap(layout.sheet)
            XCTAssertGreaterThanOrEqual(sheet.height, last)
            XCTAssertGreaterThanOrEqual(sheet.minY, 52 + EditorStage.margin)
            XCTAssertLessThanOrEqual(sheet.maxY, layout.window.height - EditorStage.margin)
            last = sheet.height
        }
    }

    func testFitNeverEnlarges() {
        XCTAssertEqual(EditorStage.fit(CGSize(width: 100, height: 60), in: CGSize(width: 876, height: 638)), 1)
        XCTAssertLessThan(EditorStage.fit(CGSize(width: 3000, height: 500), in: CGSize(width: 876, height: 638)), 1)
    }

    // MARK: 弹簧

    func testSpringArrivesAndBarelyOvershoots() {
        var spring = EditorSpring(0)
        spring.target = 404
        var highest: CGFloat = 0
        for _ in 0..<60 {
            spring.advance(1 / 60)
            highest = max(highest, spring.value)
        }
        XCTAssertTrue(spring.isSettled(0.2))
        XCTAssertLessThan(highest, 404 * 1.01)
    }

    func testSpringDoesNotDependOnTheFrameRate() {
        var slow = EditorSpring(0), fast = EditorSpring(0)
        slow.target = 100
        fast.target = 100
        for _ in 0..<12 { slow.advance(1 / 60) }
        for _ in 0..<24 { fast.advance(1 / 120) }
        XCTAssertEqual(slow.value, fast.value, accuracy: 0.001)
        XCTAssertEqual(slow.velocity, fast.velocity, accuracy: 0.01)
    }

    func testTurningRoundHalfwayKeepsPlaceAndSpeed() {
        var spring = EditorSpring(0)
        spring.target = 404
        for _ in 0..<8 { spring.advance(1 / 60) }
        let value = spring.value, velocity = spring.velocity
        spring.target = 0
        spring.advance(1 / 600)
        XCTAssertEqual(spring.value, value + velocity / 600, accuracy: 1.5)
        for _ in 0..<80 { spring.advance(1 / 60) }
        XCTAssertTrue(spring.isSettled(0.2))
    }
}
