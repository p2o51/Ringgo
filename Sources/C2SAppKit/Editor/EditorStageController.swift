import AppKit
import QuartzCore
import C2SCore

/// 编辑器舞台的运动:窗口、画布视口、结果面板走同一条弹簧(`EditorSpring`),由显示器刷新驱动。
///
/// - 任何时候都能改主意:重新瞄准保留当前位置和速度(半路再按、Esc、换工具)。
/// - 用户自己拖窗口 / 改大小时,窗口归用户,其余的量继续走完。
/// - 减弱动态效果:位置一步到位,面板只淡入淡出。
@MainActor
final class EditorStageController: NSObject {

    let view: EditorStageView
    let viewport: EditorViewport
    private weak var window: NSWindow?

    var pictureSize: CGSize { didSet { if pictureSize != oldValue { retarget(animated: true) } } }
    /// 用户手动缩放(1 = 原大);nil = 适应。
    var zoom: CGFloat? { didSet { if zoom != oldValue { retarget(animated: true) } } }
    var reduceEffects = false
    /// 面板完全收回以后(可以卸下网页了)。
    var onSheetHidden: (() -> Void)?

    private(set) var sheet: EditorStage.Sheet?
    private(set) var side: EditorStage.Side = .right
    /// 为面板给窗口加了多少(收回时按这个还回去)。
    private var growth = CGSize.zero
    private var savedGrowth: CGSize?
    private var closedSlide = CGVector.zero

    // 窗口右边、下边(全局坐标);左上角不动
    private var right = EditorSpring(0), low = EditorSpring(0)
    private var trailing = EditorSpring(0), bottom = EditorSpring(0)
    private var sheetX = EditorSpring(0), sheetY = EditorSpring(0), sheetH = EditorSpring(0)
    private var slideX = EditorSpring(0), slideY = EditorSpring(0), reveal = EditorSpring(0)

    private var barWidth: CGFloat = 0
    private var link: CADisplayLink?
    private var lastTarget: CFTimeInterval = 0
    private var ticks = 0
    /// 改窗口的那一帧晚多少次刷新再摆(见 `tick`)。
    private static let windowDelay = 0.25
    /// 这次运动里窗口由弹簧带着走;用户一碰窗口就放手。
    private var drivesWindow = false
    private var applying = false
    /// 测量用:每帧(目标显示时间,本帧花费,窗口,面板)。
    var onTick: ((CFTimeInterval, CFTimeInterval, CGRect, CGRect) -> Void)?

    init(window: NSWindow, view: EditorStageView, viewport: EditorViewport, pictureSize: CGSize) {
        self.viewport = viewport
        self.window = window
        self.view = view
        self.pictureSize = pictureSize
        super.init()
        view.onBoundsChange = { [weak self] in self?.boundsChanged() }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(userTookWindow), name: NSWindow.willMoveNotification, object: window)
        center.addObserver(self, selector: #selector(userTookWindow),
                           name: NSWindow.willStartLiveResizeNotification, object: window)
        center.addObserver(self, selector: #selector(willEnterFullScreen),
                           name: NSWindow.willEnterFullScreenNotification, object: window)
        center.addObserver(self, selector: #selector(didExitFullScreen),
                           name: NSWindow.didExitFullScreenNotification, object: window)
        syncWindow()
        solve(animated: false)
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    func invalidate() {
        link?.invalidate()
        link = nil
        NotificationCenter.default.removeObserver(self)
    }

    var isMoving: Bool { link != nil }
    var isSheetShown: Bool { sheet != nil }
    /// 面板内容此刻能用的最大高度(内容自己滚动的上限)。
    var pageHeight: CGFloat { max(200, view.bounds.height - chrome - EditorStage.margin * 2) }

    // MARK: 出来 / 收回

    /// 面板出来,或者内容高度变了。`repick` = 重新选边(换了一个新结果)。
    func show(_ sheet: EditorStage.Sheet, repick: Bool = false) {
        let opening = self.sheet == nil
        self.sheet = sheet
        if opening || repick { side = EditorStage.side(for: sheet, input: input()) }
        view.sheetView.isHidden = false
        solve(animated: true, opening: opening)
    }

    func hide() {
        guard sheet != nil else { return }
        sheet = nil
        solve(animated: true)
    }

    /// 结果还在路上:面板已经在图后面(完全透明),网页照常排版、照常报告首帧。
    func prepareSheet() {
        guard sheet == nil, link == nil, view.sheetView.isHidden else { return }
        let x = view.bounds.width - EditorStage.reserve
        view.sheetView.contentHeight = pageHeight
        view.sheetFrame = CGRect(x: max(0, x), y: chrome + EditorStage.margin,
                                 width: EditorStage.sheetWidth, height: pageHeight)
        view.sheetView.alphaValue = 0
        view.sheetView.isHidden = false
        view.place()
    }

    func cancelPreparedSheet() {
        guard sheet == nil, link == nil else { return }
        view.sheetView.isHidden = true
    }

    // MARK: 求解

    private var chrome: CGFloat {
        guard let window else { return 0 }
        return max(0, view.bounds.height - window.contentLayoutRect.height)
    }

    /// 全屏、分屏、放大到占满屏幕高度(含系统的贴边排列):窗口大小不归我们改。
    private var canGrow: Bool {
        guard let window else { return false }
        if window.styleMask.contains(.fullScreen) { return false }
        guard let screen = window.screen?.visibleFrame else { return false }
        return window.frame.height - growth.height < screen.height - 24
    }

    private func home() -> CGRect {
        guard var frame = window?.frame else { return .zero }
        if link != nil, drivesWindow { // 正在动的时候以目标为准:中途的窗口只是路过
            frame = CGRect(x: frame.minX, y: low.target, width: right.target - frame.minX,
                           height: frame.maxY - low.target)
        }
        return CGRect(x: frame.minX, y: frame.minY + growth.height,
                      width: frame.width - growth.width, height: frame.height - growth.height)
    }

    private func input() -> EditorStage.Input {
        EditorStage.Input(window: home(), screen: window?.screen?.visibleFrame ?? home(),
                          chrome: chrome, picture: pictureSize, zoom: zoom, canGrow: canGrow)
    }

    private var motionReduced: Bool {
        reduceEffects || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private func retarget(animated: Bool) { solve(animated: animated) }

    private func solve(animated: Bool, opening: Bool = false) {
        guard let window else { return }
        let input = input()
        let layout = EditorStage.layout(sheet: sheet, side: side, input: input)
        let home = input.window
        if !(link != nil && drivesWindow) { syncWindow() }
        growth = CGSize(width: layout.window.width - home.width, height: layout.window.height - home.height)
        right.target = layout.window.maxX
        low.target = layout.window.minY
        trailing.target = max(0, layout.trailing - growth.width)
        bottom.target = layout.bottom
        barWidth = layout.barWidth

        if let rect = layout.sheet {
            switch layout.side {
            case .right: closedSlide = CGVector(dx: -max(0, 130 - growth.width), dy: 0)
            case .beside: closedSlide = CGVector(dx: -130, dy: 0)
            case .below: closedSlide = CGVector(dx: 0, dy: -90)
            }
            // 面板的 x 相对窗口右边量:窗口变宽时它贴着边走,取整也一起取
            sheetX.target = layout.window.width - rect.minX
            sheetY.target = rect.minY
            sheetH.target = rect.height
            sheetWidth = rect.width
            if opening, reveal.value < 0.02 {
                [\EditorStageController.sheetX, \.sheetY, \.sheetH].forEach { self[keyPath: $0].snap() }
                slideX.value = closedSlide.dx
                slideX.velocity = 0
                slideY.value = closedSlide.dy
                slideY.velocity = 0
                reveal.value = 0
                reveal.velocity = 0
            }
            slideX.target = 0
            slideY.target = 0
            reveal.target = 1
        } else {
            slideX.target = closedSlide.dx
            slideY.target = closedSlide.dy
            reveal.target = 0
        }
        view.sheetView.contentHeight = max(sheetH.target, sheetH.value)
        view.sheetView.acceptsClicks = sheet != nil

        let windowMoves = layout.window != window.frame
        if !animated {
            settle(windowMoves: windowMoves)
        } else if motionReduced {
            // 位置一步到位,只留面板的淡入淡出
            let fade = reveal.value
            settle(windowMoves: windowMoves, keepReveal: true)
            reveal.value = fade
            drivesWindow = false
            start()
        } else {
            drivesWindow = windowMoves || (link != nil && drivesWindow)
            start()
        }
    }

    private var sheetWidth = EditorStage.sheetWidth

    private static let geometry: [ReferenceWritableKeyPath<EditorStageController, EditorSpring>] = [
        \.right, \.low, \.trailing, \.bottom, \.sheetX, \.sheetY, \.sheetH, \.slideX, \.slideY,
    ]

    private func settle(windowMoves: Bool, keepReveal: Bool = false) {
        Self.geometry.forEach { self[keyPath: $0].snap() }
        if !keepReveal { reveal.snap() }
        apply(moveWindow: windowMoves)
        if !keepReveal { finish() }
    }

    private func syncWindow() {
        guard let frame = window?.frame else { return }
        right = EditorSpring(frame.maxX)
        low = EditorSpring(frame.minY)
    }

    // MARK: 每帧

    private func start() {
        guard link == nil else { return }
        let link = view.displayLink(target: self, selector: #selector(tick(_:)))
        // 改窗口大小时系统工具栏每帧要重排(6ms 上下),120Hz 屏上不稳:那时稳稳走 60
        let top: Float = drivesWindow ? 60 : 120
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: top, preferred: top)
        link.add(to: .main, forMode: .common)
        self.link = link
        lastTarget = 0
        ticks = 0
        // 工具栏每次重排都会重算 Tab 次序,动的时候不必
        window?.autorecalculatesKeyViewLoop = false
    }

    @objc private func tick(_ link: CADisplayLink) {
        let target = link.targetTimestamp
        // 按「这一帧什么时候上屏」推进:漏一帧也只是跳过,不会变慢
        var dt = lastTarget > 0 ? target - lastTarget : link.duration
        lastTarget = target
        // 起步两帧轻一点:第一次改窗口大小最慢,那一帧偶尔赶不上,别让下一帧一步跨过去
        ticks += 1
        if ticks == 1 { dt *= 0.25 } else if ticks == 2 { dt *= 0.75 }
        for path in Self.geometry { self[keyPath: path].advance(CGFloat(dt)) }
        reveal.advance(CGFloat(dt))
        let still = Self.geometry.allSatisfy { self[keyPath: $0].isSettled(0.2) } && reveal.isSettled(0.002)
        if still {
            Self.geometry.forEach { self[keyPath: $0].snap() }
            reveal.snap()
        }
        if drivesWindow, !still {
            // 改窗口的一帧要 6–12ms,有时赶得上这次刷新、有时赶不上,快慢混着就会顿一下。
            // 统一晚一点再摆,每一帧都落在同一次刷新(实测 0.25 次最稳)
            DispatchQueue.main.asyncAfter(deadline: .now() + link.duration * Self.windowDelay) { [weak self, weak link] in
                MainActor.assumeIsolated {
                    guard let self, let link, self.link === link, self.drivesWindow else { return }
                    self.present(target)
                }
            }
        } else {
            present(target)
            if still { finish() }
        }
    }

    private func present(_ target: CFTimeInterval) {
        let began = CACurrentMediaTime()
        apply(moveWindow: drivesWindow)
        onTick?(target, CACurrentMediaTime() - began, window?.frame ?? .zero, view.sheetFrame)
    }

    private func apply(moveWindow: Bool) {
        guard let window else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if moveWindow {
            var frame = window.frame
            let edge = right.value.rounded(), floor = low.value.rounded()
            frame = CGRect(x: frame.minX, y: floor, width: edge - frame.minX, height: frame.maxY - floor)
            if let screen = window.screen?.visibleFrame, right.target <= screen.maxX, frame.maxX > screen.maxX {
                frame.size.width = screen.maxX - frame.minX // 过冲不越出屏幕
            }
            if frame != window.frame {
                applying = true
                window.setFrame(frame, display: false)
                applying = false
            }
        }
        if viewport.trailing != trailing.value { viewport.trailing = trailing.value }
        if viewport.bottom != bottom.value { viewport.bottom = bottom.value }
        view.barWidth = barWidth
        let height = max(1, sheetH.value)
        let x = view.bounds.width - sheetX.value + slideX.value
        view.sheetFrame = CGRect(x: (x * 2).rounded() / 2, y: ((sheetY.value + slideY.value) * 2).rounded() / 2,
                                 width: sheetWidth, height: (height * 2).rounded() / 2)
        let alpha = min(1, max(0, reveal.value * 2.2))
        if view.sheetView.alphaValue != alpha { view.sheetView.alphaValue = alpha }
        view.place()
        CATransaction.commit()
    }

    private func finish() {
        link?.invalidate()
        link = nil
        drivesWindow = false
        window?.autorecalculatesKeyViewLoop = true
        if sheet == nil {
            if !view.sheetView.isHidden {
                view.sheetView.isHidden = true
                onSheetHidden?()
            }
        } else {
            view.sheetView.contentHeight = sheetH.target
        }
    }

    // MARK: 用户动了窗口

    @objc private func userTookWindow() {
        guard link != nil, drivesWindow, let frame = window?.frame else { return }
        // 停在当前大小,没长完的部分改由画布让
        let base = home()
        growth = CGSize(width: max(0, frame.width - base.width), height: max(0, frame.height - base.height))
        drivesWindow = false
        syncWindow()
        solveInPlace()
    }

    private func boundsChanged() {
        guard !applying, !drivesWindow else { return }
        syncWindow()
        solveInPlace()
    }

    /// 窗口大小是给定的(用户拖的、系统排的、全屏):只在里面重新摆,不再改窗口。
    private func solveInPlace() {
        guard let window else { return }
        let frame = window.frame
        // 拖窄到不够原来那份画布时,先还掉为面板加的宽度
        growth.width = min(growth.width, max(0, frame.width - max(window.minSize.width, 1)))
        growth.height = min(growth.height, max(0, frame.height - window.minSize.height))
        var input = EditorStage.Input(
            window: CGRect(x: frame.minX, y: frame.minY + growth.height, width: frame.width - growth.width,
                           height: frame.height - growth.height),
            screen: CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height),
            chrome: chrome, picture: pictureSize, zoom: zoom, canGrow: true)
        if window.styleMask.contains(.fullScreen) { input.canGrow = false; input.window = frame }
        let layout = EditorStage.layout(sheet: sheet, side: side, input: input)
        trailing.target = max(0, layout.trailing - (layout.window.width - input.window.width))
        bottom.target = layout.bottom
        barWidth = layout.barWidth
        if let rect = layout.sheet {
            sheetX.target = frame.width - rect.minX
            sheetY.target = rect.minY
            sheetH.target = rect.height
            sheetWidth = rect.width
            view.sheetView.contentHeight = max(rect.height, link == nil ? 0 : sheetH.value)
        }
        if link == nil {
            [\EditorStageController.trailing, \.bottom, \.sheetX, \.sheetY, \.sheetH].forEach {
                self[keyPath: $0].snap()
            }
            apply(moveWindow: false)
        }
    }

    // MARK: 全屏

    @objc private func willEnterFullScreen() {
        userTookWindow()
        savedGrowth = growth
        growth = .zero
    }

    @objc private func didExitFullScreen() {
        if let savedGrowth { growth = savedGrowth }
        savedGrowth = nil
        syncWindow()
        solve(animated: true)
    }
}
