import XCTest
import Combine
import CoreGraphics
@testable import C2SAppKit
@testable import C2SCore

@MainActor
final class SelectionViewModelTests: XCTestCase {

    private let viewport = CGSize(width: 300, height: 300)

    private var word: OCRWord {
        OCRWord(id: 0,
                text: "alpha",
                rect: CGRect(x: 80, y: 90, width: 40, height: 20),
                block: 0)
    }

    func testDragPastThresholdFinishesAsBrushInsteadOfTap() {
        let model = SelectionViewModel()
        model.prepare(viewport: viewport)
        model.updateWords([word])

        let start = CGPoint(x: 10, y: 100)
        let end = CGPoint(x: 100, y: 100)
        model.dragChanged(location: end, start: start)
        model.dragEnded(location: end, start: start)

        XCTAssertEqual(model.selectedText, "alpha")
    }

    /// v3:OCR 完成前的轻点先挂起;词框到达后**点在词上才选词**,
    /// 点在空白(即使矩形里有词)→ 矩形 → 图搜(框 = 图,2026-07-03 拍板)。
    func testPendingTapOnEmptyAreaRoutesToImageAfterOCR() {
        let model = SelectionViewModel()
        model.prepare(viewport: viewport)

        var textQueries: [String] = []
        var imageRects: [CGRect] = []
        model.onTextSearch = { textQueries.append($0) }
        model.onImageSearch = { imageRects.append($0) }

        let tap = CGPoint(x: 150, y: 150) // 不在 alpha(80,90,40,20)上,但默认矩形会罩住它
        model.dragEnded(location: tap, start: tap)

        XCTAssertTrue(textQueries.isEmpty)
        XCTAssertTrue(imageRects.isEmpty, "OCR 未完成不得抢跑路由")
        XCTAssertEqual(model.pendingRecognitionTip, tap, "等待 OCR 时光球应停在原手势锚点")

        model.updateWords([word])

        XCTAssertNil(model.pendingRecognitionTip, "OCR 到达后光球应散开")
        XCTAssertTrue(textQueries.isEmpty, "矩形含词也不得翻转成文字搜索(框=图)")
        XCTAssertEqual(imageRects.count, 1)
    }

    func testPendingTapOnWordResolvesToTextAfterOCR() {
        let model = SelectionViewModel()
        model.prepare(viewport: viewport)

        var textQueries: [String] = []
        var imageRects: [CGRect] = []
        model.onTextSearch = { textQueries.append($0) }
        model.onImageSearch = { imageRects.append($0) }

        let tap = CGPoint(x: 100, y: 100) // 正落在 alpha 词框内
        model.dragEnded(location: tap, start: tap)
        XCTAssertEqual(model.pendingRecognitionTip, tap)
        model.updateWords([word])

        XCTAssertNil(model.pendingRecognitionTip)
        XCTAssertEqual(textQueries, ["alpha"], "OCR 后应按原始意图选词")
        XCTAssertTrue(imageRects.isEmpty)
        XCTAssertEqual(model.selectedText, "alpha")
    }

    func testRectSelectionRoutesToImageAfterEmptyOCRResult() {
        let model = SelectionViewModel()
        model.prepare(viewport: viewport)

        var imageRects: [CGRect] = []
        model.onImageSearch = { imageRects.append($0) }

        let tap = CGPoint(x: 150, y: 150)
        model.dragEnded(location: tap, start: tap)
        XCTAssertTrue(imageRects.isEmpty)

        model.updateWords([])
        XCTAssertEqual(imageRects.count, 1)
    }

    /// 渐进回填阶段（isFinal == false）：未命中时必须继续等完整 OCR，不能抢跑回退图搜；
    /// 一旦某个中间波次命中目标词，立即切到文字搜索，不等剩余瓦片。
    func testPartialOCRUnlocksMatchingTapWithoutPrematureImageFallback() {
        let model = SelectionViewModel()
        model.prepare(viewport: viewport)

        var textQueries: [String] = []
        var imageRects: [CGRect] = []
        model.onTextSearch = { textQueries.append($0) }
        model.onImageSearch = { imageRects.append($0) }

        let tap = CGPoint(x: 100, y: 100) // 将落在 word (80,90,40,20) 上
        model.dragEnded(location: tap, start: tap)

        // 第一波只返回远处词：不得误判为空白回退图搜
        let other = OCRWord(id: 0, text: "other", rect: CGRect(x: 10, y: 10, width: 30, height: 16), block: 0)
        model.updateWords([other], isFinal: false)
        XCTAssertTrue(textQueries.isEmpty)
        XCTAssertTrue(imageRects.isEmpty, "中间波次未命中时不得过早回退图搜")
        XCTAssertEqual(model.pendingRecognitionTip, tap)

        // 第二波包含目标词（id 保持连续）：立即结算为文字搜索
        let secondWord = OCRWord(id: 1, text: word.text, rect: word.rect, block: word.block)
        model.updateWords([other, secondWord], isFinal: false)
        XCTAssertEqual(textQueries, ["alpha"])
        XCTAssertTrue(imageRects.isEmpty)
        XCTAssertNil(model.pendingRecognitionTip)
    }

    /// 整屏 OCR 未完成时，onQuickPendingOCR 应直接对落点局部 ROI 结算，不等全屏完成。
    func testQuickPendingOCRResolvesBeforeFullOCRArrives() async {
        let model = SelectionViewModel()
        model.prepare(viewport: viewport)

        let exp = expectation(description: "quick pending OCR resolves text")
        var textQueries: [String] = []
        model.onTextSearch = {
            textQueries.append($0)
            exp.fulfill()
        }
        model.onQuickPendingOCR = { [word] _ in [word] }

        let tap = CGPoint(x: 100, y: 100)
        model.dragEnded(location: tap, start: tap)

        await fulfillment(of: [exp], timeout: 1.0)
        XCTAssertEqual(textQueries, ["alpha"])
        XCTAssertNil(model.pendingRecognitionTip)
    }

    /// 鼠标在空白处或同一词内移动时，根节点与 hoverState 均不得触发多余的 SwiftUI 发布。
    func testHoverMovementAvoidsRedundantPublishes() {
        let model = SelectionViewModel()
        model.prepare(viewport: viewport)
        model.updateWords([word])

        var rootPublishes = 0
        var hoverPublishes = 0
        let rootSink = model.objectWillChange.sink { _ in rootPublishes += 1 }
        let hoverSink = model.hoverState.objectWillChange.sink { _ in hoverPublishes += 1 }
        defer {
            rootSink.cancel()
            hoverSink.cancel()
        }

        // 空白处连续移动：0 次发布
        model.hoverLocation = CGPoint(x: 10, y: 10)
        model.hoverLocation = CGPoint(x: 20, y: 20)
        XCTAssertEqual(rootPublishes, 0)
        XCTAssertEqual(hoverPublishes, 0)

        // 移入 alpha：仅 hoverState 发布 1 次；词内再移动：0 次新增发布
        model.hoverLocation = CGPoint(x: 90, y: 100)
        XCTAssertEqual(rootPublishes, 0)
        XCTAssertEqual(hoverPublishes, 1)
        model.hoverLocation = CGPoint(x: 105, y: 100)
        XCTAssertEqual(rootPublishes, 0)
        XCTAssertEqual(hoverPublishes, 1)

        // 离开词：仅 hoverState 发布 1 次；空白处再移：0 次新增发布
        model.hoverLocation = CGPoint(x: 250, y: 250)
        XCTAssertEqual(rootPublishes, 0)
        XCTAssertEqual(hoverPublishes, 2)
        model.hoverLocation = CGPoint(x: 260, y: 260)
        XCTAssertEqual(rootPublishes, 0)
        XCTAssertEqual(hoverPublishes, 2)
    }
}
