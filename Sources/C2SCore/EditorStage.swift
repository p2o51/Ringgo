import CoreGraphics

/// 截图编辑器的舞台几何(纯函数):窗口、图、结果面板三者在「没有结果 / 有结果」时各自该在哪。
///
/// 规则:
/// - 结果从图后面出来,往有地方的一侧:小图旁边(窗口不变)→ 很宽的图下面 → 图右边(窗口跟着变宽)。
/// - 窗口只往右 / 往下长,左上角永远不动;屏幕不够的那部分由画布让出来(图随「适应」缩小)。
///   (边挪边变大系统交不稳,实测会顿 100ms;而且不该把用户手边的东西挪走。)
/// - 底部操作条的宽度 = 没有结果时的窗口宽,所以结果出来、收回,操作条在窗口里都不动。
///
/// 坐标:`window` / `screen` 是 AppKit 全局坐标(左下原点);其余是窗口内容区坐标(左上原点,含工具栏)。
public enum EditorStage {

    public static let sheetWidth: CGFloat = 390
    /// 面板在图下面时用的宽度。
    public static let wideSheetWidth: CGFloat = 520
    public static let margin: CGFloat = 14
    /// 面板与图之间。
    public static let pictureGap: CGFloat = 34
    public static let belowGap: CGFloat = 20
    /// 为面板腾出的宽度(面板 + 右边距)。
    public static let reserve: CGFloat = sheetWidth + margin
    /// 底部操作条占的高度(条 44 + 上下留白)。
    public static let barZone: CGFloat = 74
    /// 画布留白:底部让出操作条。
    public static let canvasTop: CGFloat = 28
    public static let canvasSide: CGFloat = 36
    public static let canvasBottom: CGFloat = 84
    public static let minSheetHeight: CGFloat = 96
    /// 图下面至少要放得下这么高才选「下面」。
    static let minBelowHeight: CGFloat = 200

    public enum Side: Equatable, Sendable { case beside, below, right }

    public enum Sheet: Equatable, Sendable {
        /// 高度随内容(390 宽时 / 520 宽时各自的内容高)。
        case content(height: CGFloat, wideHeight: CGFloat)
        /// 整页网页:占满可用高度。
        case full
    }

    public struct Input: Equatable, Sendable {
        /// 没有结果时的窗口(= 当前窗口减去之前为面板加的那部分)。
        public var window: CGRect
        public var screen: CGRect
        /// 工具栏高度。
        public var chrome: CGFloat
        /// 图的点尺寸。
        public var picture: CGSize
        /// 用户手动缩放(1 = 原大);nil = 适应。
        public var zoom: CGFloat?
        /// 全屏 / 分屏 / 占满屏幕高度时窗口不该自己变。
        public var canGrow: Bool

        public init(window: CGRect, screen: CGRect, chrome: CGFloat, picture: CGSize,
                    zoom: CGFloat? = nil, canGrow: Bool = true) {
            self.window = window
            self.screen = screen
            self.chrome = chrome
            self.picture = picture
            self.zoom = zoom
            self.canGrow = canGrow
        }
    }

    public struct Layout: Equatable, Sendable {
        public var window: CGRect
        /// 操作条所在区域的宽(从窗口左边起)。
        public var barWidth: CGFloat
        /// 画布视口:右边、下边各让出多少。
        public var trailing: CGFloat
        public var bottom: CGFloat
        /// 面板(内容区坐标);nil = 没有结果。
        public var sheet: CGRect?
        public var side: Side
    }

    /// 「适应」比例:放得下就原大,放不下才缩。
    public static func fit(_ picture: CGSize, in viewport: CGSize) -> CGFloat {
        let w = max(100, viewport.width - canvasSide * 2)
        let h = max(100, viewport.height - canvasTop - canvasBottom)
        let scale = min(w / max(picture.width, 1), h / max(picture.height, 1), 1)
        return max(0.1, scale)
    }

    /// 图在视口里露出来的那一块(视口坐标,不含工具栏)。
    static func shown(_ picture: CGSize, zoom: CGFloat?, in viewport: CGSize) -> CGRect {
        let scale = zoom ?? fit(picture, in: viewport)
        let w = picture.width * scale, h = picture.height * scale
        let availableW = viewport.width - canvasSide * 2
        let availableH = viewport.height - canvasTop - canvasBottom
        let x = canvasSide + max(0, (availableW - w) / 2)
        let y = canvasTop + max(0, (availableH - h) / 2)
        return CGRect(x: x, y: y, width: min(w, viewport.width - x), height: min(h, viewport.height - y))
    }

    /// 结果第一次出来时选边;之后保持(流式回答越来越长时不换边)。
    public static func side(for sheet: Sheet, input: Input) -> Side {
        guard case .content(_, let wideHeight) = sheet else { return .right }
        let size = CGSize(width: input.window.width, height: input.window.height - input.chrome)
        let shown = shown(input.picture, zoom: input.zoom, in: size)
        if shown.width + pictureGap + sheetWidth + canvasSide * 2 <= size.width { return .beside }
        let maxHeight = input.window.height + (input.canGrow ? max(0, input.window.minY - input.screen.minY) : 0)
            - input.chrome
        let room = maxHeight - canvasTop - canvasBottom - shown.height - belowGap
        if shown.width / max(shown.height, 1) > 2.6, shown.width >= wideSheetWidth,
           room >= min(wideHeight, minBelowHeight) {
            return .below
        }
        return .right
    }

    public static func layout(sheet: Sheet?, side: Side, input: Input) -> Layout {
        let home = input.window
        let content = CGSize(width: home.width, height: home.height - input.chrome)
        guard let sheet else {
            return Layout(window: home, barWidth: home.width, trailing: 0, bottom: 0, sheet: nil, side: side)
        }
        switch side {
        case .beside:
            guard case .content(let height, _) = sheet else { break }
            let picture = shown(input.picture, zoom: input.zoom, in: content)
            // 图和面板作为一组居中
            let x = (content.width - picture.width - pictureGap - sheetWidth) / 2
            guard x >= canvasSide - 0.5 else { break } // 用户放大后放不下 → 退到右边
            let h = clampHeight(height, content.height - margin - barZone)
            let y = max(margin, min(picture.midY - h / 2, content.height - barZone - h))
            return Layout(window: home, barWidth: home.width,
                          trailing: pictureGap + sheetWidth, bottom: 0,
                          sheet: CGRect(x: x + picture.width + pictureGap, y: input.chrome + y,
                                        width: sheetWidth, height: h),
                          side: side)
        case .below:
            guard case .content(_, let wideHeight) = sheet else { break }
            let picture = shown(input.picture, zoom: input.zoom, in: content)
            let used = canvasTop + picture.height + belowGap + canvasBottom
            var window = home
            if input.canGrow, wideHeight > content.height - used {
                let grow = min(wideHeight - (content.height - used), max(0, home.minY - input.screen.minY))
                window.origin.y -= grow
                window.size.height += grow
            }
            let room = window.height - input.chrome - used
            let h = clampHeight(wideHeight, room)
            let viewport = CGSize(width: content.width, height: window.height - input.chrome - h - belowGap)
            let placed = shown(input.picture, zoom: input.zoom, in: viewport)
            return Layout(window: window, barWidth: home.width, trailing: 0, bottom: h + belowGap,
                          sheet: CGRect(x: placed.minX, y: input.chrome + placed.maxY + belowGap,
                                        width: wideSheetWidth, height: h),
                          side: side)
        case .right:
            break
        }
        var window = home
        if input.canGrow {
            window.size.width += min(reserve, max(0, input.screen.maxX - home.maxX))
        }
        let x = window.width - reserve
        // 面板整个落在新长出来的地方才能一直伸到底;否则停在操作条上面
        let clear = x >= home.width - 0.5
        let maxHeight = content.height - margin - (clear ? margin : barZone)
        let picture = shown(input.picture, zoom: input.zoom, in: CGSize(width: x, height: content.height))
        let height: CGFloat, y: CGFloat
        switch sheet {
        case .full:
            height = maxHeight
            y = margin
        case .content(let wanted, _):
            height = clampHeight(wanted, maxHeight)
            // 比图矮:和图的上沿对齐;比图高:以图为中心
            let ideal = height <= picture.height ? picture.minY : picture.midY - height / 2
            y = max(margin, min(ideal, margin + maxHeight - height))
        }
        return Layout(window: window, barWidth: home.width, trailing: reserve, bottom: 0,
                      sheet: CGRect(x: x, y: input.chrome + y, width: sheetWidth, height: height),
                      side: .right)
    }

    private static func clampHeight(_ height: CGFloat, _ limit: CGFloat) -> CGFloat {
        max(min(minSheetHeight, limit), min(height, limit))
    }
}

/// 一维弹簧(解析解):任意时刻可以换目标、保留速度;所有量共用同一条弹簧,
/// 弹簧是线性的,所以窗口边和面板边在每一帧都同步。
public struct EditorSpring: Equatable, Sendable {
    public var value: CGFloat
    public var velocity: CGFloat = 0
    public var target: CGFloat

    /// 与圈选面板同一条弹簧。
    public static let response: CGFloat = 0.4
    public static let damping: CGFloat = 0.85

    public init(_ value: CGFloat) {
        self.value = value
        self.target = value
    }

    public mutating func advance(_ dt: CGFloat) {
        guard dt > 0 else { return }
        let omega = 2 * CGFloat.pi / Self.response
        let decay = Self.damping * omega
        let damped = omega * (1 - Self.damping * Self.damping).squareRoot()
        let x = value - target
        let b = (velocity + decay * x) / damped
        let e = exp(-decay * dt), c = cos(damped * dt), s = sin(damped * dt)
        value = target + e * (x * c + b * s)
        velocity = e * (velocity * c - (decay * b + damped * x) * s)
    }

    public mutating func snap() {
        value = target
        velocity = 0
    }

    public func isSettled(_ tolerance: CGFloat) -> Bool {
        abs(value - target) < tolerance && abs(velocity) < tolerance * 20
    }
}
