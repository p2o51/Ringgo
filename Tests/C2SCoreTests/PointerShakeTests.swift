import XCTest
@testable import C2SCore

/// F1 晃动指针唤起:折返判定、慢速来回不触发、预热一拍、冷却、触发点取晃动中心。
final class PointerShakeTests: XCTestCase {

    /// 以 120Hz 采样一段折线轨迹:依次经过 `waypoints`,每段用时 `segment` 秒。
    private func samples(_ waypoints: [CGPoint], segment: TimeInterval,
                         start: TimeInterval = 0) -> [(CGPoint, TimeInterval)] {
        var out: [(CGPoint, TimeInterval)] = []
        let steps = max(1, Int(segment * 120))
        var t = start
        out.append((waypoints[0], t))
        for (a, b) in zip(waypoints, waypoints.dropFirst()) {
            for i in 1...steps {
                let f = CGFloat(i) / CGFloat(steps)
                t += segment / Double(steps)
                out.append((CGPoint(x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f), t))
            }
        }
        return out
    }

    private func run(_ detector: inout PointerShakeDetector,
                     _ track: [(CGPoint, TimeInterval)]) -> [PointerShakeDetector.Event] {
        track.compactMap { detector.process($0.0, at: $0.1) }
    }

    /// 以 (cx, cy) 为中心、振幅 a 的水平晃动 n 笔。
    private func horizontalShake(cx: CGFloat, cy: CGFloat, a: CGFloat, strokes: Int) -> [CGPoint] {
        (0...strokes).map { CGPoint(x: cx + ($0.isMultiple(of: 2) ? -a : a), y: cy) }
    }

    func testQuickHorizontalShakeFiresAtCenter() {
        var d = PointerShakeDetector()
        let events = run(&d, samples(horizontalShake(cx: 500, cy: 300, a: 60, strokes: 5), segment: 0.09))
        XCTAssertEqual(events.first, .primed)
        guard case .shake(let c)? = events.last else { return XCTFail("没有触发: \(events)") }
        XCTAssertEqual(c.x, 500, accuracy: 1)
        XCTAssertEqual(c.y, 300, accuracy: 1)
    }

    func testVerticalShakeAlsoFires() {
        var d = PointerShakeDetector()
        let pts = (0...5).map { CGPoint(x: 200, y: 400 + ($0.isMultiple(of: 2) ? -50 : 50)) }
        let events = run(&d, samples(pts, segment: 0.08))
        XCTAssertTrue(events.contains { if case .shake = $0 { return true } else { return false } })
    }

    func testSlowBackAndForthDoesNotFire() {
        // 同样的来回,但每笔 0.45s(正常移动/对齐目标的速度)
        var d = PointerShakeDetector()
        let events = run(&d, samples(horizontalShake(cx: 500, cy: 300, a: 80, strokes: 6), segment: 0.45))
        XCTAssertFalse(events.contains { if case .shake = $0 { return true } else { return false } })
    }

    func testSmallJitterDoesNotFire() {
        // 振幅 ±10pt(手抖 / 小幅修正):低于滞回阈值,一次折返都不算
        var d = PointerShakeDetector()
        let events = run(&d, samples(horizontalShake(cx: 500, cy: 300, a: 10, strokes: 10), segment: 0.05))
        XCTAssertTrue(events.isEmpty, "\(events)")
    }

    func testOvershootAndCorrectDoesNotFire() {
        // 冲过目标再拉回一次(常见的定位动作):只有 1 次折返
        var d = PointerShakeDetector()
        let pts = [CGPoint(x: 0, y: 0), CGPoint(x: 600, y: 120), CGPoint(x: 540, y: 110)]
        let events = run(&d, samples(pts, segment: 0.15))
        XCTAssertTrue(events.isEmpty, "\(events)")
    }

    func testPauseMidShakeRestartsSequence() {
        // 两个来回 → 停 0.6s → 再一个来回:不连续,不该凑成一次晃动
        var d = PointerShakeDetector()
        var track = samples(horizontalShake(cx: 500, cy: 300, a: 60, strokes: 2), segment: 0.09)
        let resume = track.last!.1 + 0.6
        track += samples([CGPoint(x: 440, y: 300), CGPoint(x: 560, y: 300)], segment: 0.09, start: resume)
        let events = run(&d, track)
        XCTAssertFalse(events.contains { if case .shake = $0 { return true } else { return false } }, "\(events)")
    }

    func testCooldownSwallowsTrailingWiggle() {
        // 一口气晃 12 笔:只触发一次(余晃落在冷却里)
        var d = PointerShakeDetector()
        let events = run(&d, samples(horizontalShake(cx: 500, cy: 300, a: 60, strokes: 12), segment: 0.06))
        let shakes = events.filter { if case .shake = $0 { return true } else { return false } }
        XCTAssertEqual(shakes.count, 1, "\(events)")
    }

    func testFiresAgainAfterCooldown() {
        var d = PointerShakeDetector()
        var track = samples(horizontalShake(cx: 500, cy: 300, a: 60, strokes: 4), segment: 0.09)
        let again = track.last!.1 + 1.5
        track += samples(horizontalShake(cx: 900, cy: 700, a: 60, strokes: 4), segment: 0.09, start: again)
        let shakes = run(&d, track).compactMap { e -> CGPoint? in
            if case .shake(let c) = e { return c } else { return nil }
        }
        XCTAssertEqual(shakes.count, 2)
        XCTAssertEqual(shakes.last?.x ?? 0, 900, accuracy: 1)
    }

    func testCenterIgnoresApproachPath() {
        // 从远处一路滑到目标(800,500)再晃:中心应落在目标附近,而不是被起点拉偏
        var d = PointerShakeDetector()
        var pts = [CGPoint(x: 100, y: 100)]
        pts += horizontalShake(cx: 800, cy: 500, a: 50, strokes: 5)
        let events = run(&d, samples(pts, segment: 0.08))
        guard case .shake(let c)? = events.last else { return XCTFail("没有触发: \(events)") }
        XCTAssertEqual(c.x, 800, accuracy: 2)
        XCTAssertEqual(c.y, 500, accuracy: 2)
    }

    // MARK: - 单向快甩的误触(2026-10-07 用户实测:拿起鼠标往一个方向快甩一下也会触发)

    private func fires(_ events: [PointerShakeDetector.Event]) -> Bool {
        events.contains { if case .shake = $0 { return true } else { return false } }
    }

    func testFlickWithWindupAndReboundDoesNotFire() {
        // 快甩的手部动作:先往反方向「蓄」一下 → 大幅甩出 → 末端回弹 → 再落定。
        // 指针加速把蓄力/回弹这种短促动作放大到 ≥36pt,凑够了 3 次折返。
        var d = PointerShakeDetector()
        var track = samples([CGPoint(x: 500, y: 300), CGPoint(x: 450, y: 302)], segment: 0.06)
        track += samples([CGPoint(x: 450, y: 302), CGPoint(x: 1150, y: 330)], segment: 0.12, start: track.last!.1)
        track += samples([CGPoint(x: 1150, y: 330), CGPoint(x: 1100, y: 331),
                          CGPoint(x: 1145, y: 331), CGPoint(x: 1130, y: 331)], segment: 0.06, start: track.last!.1)
        XCTAssertFalse(fires(run(&d, track)))
    }

    func testArcingFlickDoesNotFireOnPerpendicularAxis() {
        // 横向甩出时手腕画弧:y 轴上下各走 50-70pt、凑出 3 次折返,但 x 一路走了 750pt。
        var d = PointerShakeDetector()
        let pts = [CGPoint(x: 100, y: 500), CGPoint(x: 150, y: 450), CGPoint(x: 500, y: 520),
                   CGPoint(x: 850, y: 470), CGPoint(x: 900, y: 520)]
        XCTAssertFalse(fires(run(&d, samples(pts, segment: 0.08))))
    }

    func testSloppyRealWiggleStillFires() {
        // 真人晃动不规整:振幅 60~110、中心每笔漂 12pt、y 带 ±10 的晃
        var d = PointerShakeDetector()
        let xs: [CGFloat] = [440, 560, 470, 590, 500, 600]
        let pts = xs.enumerated().map { i, x in CGPoint(x: x, y: 300 + (i.isMultiple(of: 2) ? -10 : 10)) }
        XCTAssertTrue(fires(run(&d, samples(pts, segment: 0.1))))
    }

    func testFlickThenRealWiggleStillFires() {
        // 先快甩到目标(误触形态),紧接着真的晃:不能因为前面的快甩把真晃动也吞掉
        var d = PointerShakeDetector()
        var track = samples([CGPoint(x: 100, y: 300), CGPoint(x: 70, y: 300), CGPoint(x: 800, y: 300),
                             CGPoint(x: 760, y: 300)], segment: 0.08)
        track += samples(horizontalShake(cx: 800, cy: 300, a: 60, strokes: 5), segment: 0.09, start: track.last!.1)
        let events = run(&d, track)
        guard case .shake(let c)? = events.last else { return XCTFail("没有触发: \(events)") }
        XCTAssertEqual(c.x, 800, accuracy: 15)
    }

    // MARK: - 真机日志回归(2026-10-08:往返 / 挪位 / 慢速修正仍误触)

    func testRealLogFalseTriggersNoLongerFire() {
        for track in PointerShakeFixtures.falseTriggers {
            var d = PointerShakeDetector()
            XCTAssertFalse(fires(run(&d, track.samples)), track.name)
        }
    }

    func testRealLogWigglesStillFire() {
        for track in PointerShakeFixtures.realWiggles {
            var d = PointerShakeDetector()
            XCTAssertTrue(fires(run(&d, track.samples)), track.name)
        }
    }

    func testThereAndBackDoesNotFire() {
        // 往右 360 再往回 360(去点个东西又回来),两头各带一下 ≥36pt 的小反向
        var d = PointerShakeDetector()
        let pts = [CGPoint(x: 1160, y: 800), CGPoint(x: 1120, y: 800), CGPoint(x: 1480, y: 810),
                   CGPoint(x: 1120, y: 805), CGPoint(x: 1170, y: 805)]
        XCTAssertFalse(fires(run(&d, samples(pts, segment: 0.08))))
    }

    func testLeisurelyWiggleDoesNotFire() {
        // 每笔 0.2s 的「晃」:真机日志里有意晃动每笔 ≤0.10s,0.13s 以上的全是往返/修正
        var d = PointerShakeDetector()
        XCTAssertFalse(fires(run(&d, samples(horizontalShake(cx: 500, cy: 300, a: 80, strokes: 6), segment: 0.2))))
    }

    func testWiggleFromRestFiresOnFourthStroke() {
        // 从目标点原地起晃(首笔只有半幅):左右左右四笔内触发,不必多晃
        var d = PointerShakeDetector()
        var pts = [CGPoint(x: 600, y: 400)]
        pts += (0..<4).map { CGPoint(x: 600 + ($0.isMultiple(of: 2) ? 70 : -70), y: 400) }
        pts.append(CGPoint(x: 600, y: 400))
        let events = run(&d, samples(pts, segment: 0.08))
        guard case .shake(let c)? = events.last else { return XCTFail("没有触发: \(events)") }
        XCTAssertEqual(c.x, 600, accuracy: 2)
    }
}
