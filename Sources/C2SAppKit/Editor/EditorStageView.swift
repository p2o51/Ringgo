import AppKit
import QuartzCore
import SwiftUI
import C2SCore

/// 画布视口(图要给面板让出多少):只有画布那一小块观察它,动画每帧更新时操作条和工具栏不重算。
@MainActor
final class EditorViewport: ObservableObject {
    @Published var trailing: CGFloat = 0
    @Published var bottom: CGFloat = 0
}

/// 编辑器窗口的内容视图:底色 → 结果面板 → 画布与操作条。
/// 面板垫在画布下面,所以是从图后面滑出来的;停下以后落在它身上的点击归它。
@MainActor
final class EditorStageView: NSView {
    let canvasHost: NSView
    let sheetView: EditorSheetView
    private let backdrop = EditorBackdropView()

    var barWidth: CGFloat = 0
    var sheetFrame: CGRect = .zero
    var onBoundsChange: (() -> Void)?
    var onAppearanceChange: (() -> Void)?

    init(canvasHost: NSView, sheetView: EditorSheetView) {
        self.canvasHost = canvasHost
        self.sheetView = sheetView
        super.init(frame: .zero)
        wantsLayer = true
        addSubview(backdrop)
        addSubview(sheetView)
        addSubview(canvasHost)
        sheetView.isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    var backdropColor: NSColor {
        get { backdrop.color }
        set { backdrop.color = newValue }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { onBoundsChange?() }
    }

    override func layout() {
        super.layout()
        place()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }

    func place() {
        if backdrop.frame != bounds { backdrop.frame = bounds }
        backdrop.chrome = window.map { bounds.height - $0.contentLayoutRect.height } ?? 0
        let canvas = CGRect(x: 0, y: 0, width: barWidth > 0 ? barWidth : bounds.width, height: bounds.height)
        if canvasHost.frame != canvas { canvasHost.frame = canvas }
        if sheetView.frame != sheetFrame { sheetView.frame = sheetFrame }
    }

    /// 念的顺序:图与操作条在前,结果在后(视图里面板垫在画布下面)。
    override func accessibilityChildren() -> [Any]? {
        NSAccessibility.unignoredChildren(from: sheetView.isHidden ? [canvasHost] : [canvasHost, sheetView])
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if !sheetView.isHidden, sheetView.acceptsClicks {
            let local = convert(point, from: superview)
            if sheetView.frame.contains(local), let hit = sheetView.hitTest(local) { return hit }
        }
        return super.hitTest(point)
    }
}

/// 窗口底:工具栏一条 + 画布底色(随图取色;不画点阵)。
@MainActor
final class EditorBackdropView: NSView {
    var color: NSColor = .windowBackgroundColor { didSet { needsDisplay = true } }
    var chrome: CGFloat = 0 { didSet { if chrome != oldValue { needsLayout = true } } }
    private let strip = CALayer()

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(strip)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        strip.frame = CGRect(x: 0, y: 0, width: bounds.width, height: chrome)
        CATransaction.commit()
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = color.cgColor
            strip.backgroundColor = NSColor(name: nil) { appearance in
                appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                    ? NSColor(white: 0.17, alpha: 1) : NSColor(white: 0.97, alpha: 1)
            }.cgColor
        }
    }
}

/// 结果面板的外壳:与圈选面板同一件东西(390 宽、圆角 20、玻璃底、柔影)。
/// 高度变化只动外壳,里面的内容一直按目标高度排好,网页不会跟着每帧重排。
@MainActor
final class EditorSheetView: NSView {
    static let radius: CGFloat = 20
    private let glass: NSView
    /// 从顶上往下排:外壳还没长到位时,内容露出的是上面一截。
    private let clip = EditorFlippedView()
    private(set) var contentView: NSView
    /// 停稳后才收点击;还在图后面时点到的是图。
    var acceptsClicks = false
    /// 内容排版用的高度(目标高度与当前高度取大)。
    var contentHeight: CGFloat = 0 { didSet { if contentHeight != oldValue { needsLayout = true } } }

    init(content: NSView) {
        contentView = content
        if #available(macOS 26.0, *) {
            let view = NSGlassEffectView()
            view.cornerRadius = Self.radius
            glass = view
        } else {
            let view = NSVisualEffectView()
            view.material = .popover
            view.blendingMode = .withinWindow
            view.state = .active
            view.wantsLayer = true
            view.layer?.cornerRadius = Self.radius
            view.layer?.cornerCurve = .continuous
            view.layer?.masksToBounds = true
            glass = view
        }
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        shadow = NSShadow()
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.22
        layer?.shadowRadius = 20
        layer?.shadowOffset = CGSize(width: 0, height: -8)
        addSubview(glass)
        clip.wantsLayer = true
        clip.layer?.cornerRadius = Self.radius
        clip.layer?.cornerCurve = .continuous
        clip.layer?.masksToBounds = true
        clip.layer?.borderWidth = 0.5
        addSubview(clip)
        clip.addSubview(content)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        colour()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        colour()
    }

    /// 玻璃上再垫一层几乎不透的底:字的底干净,自己的投影也不会从玻璃里透出来发灰。
    private func colour() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        clip.layer?.backgroundColor = (dark ? NSColor(srgbRed: 0.157, green: 0.165, blue: 0.169, alpha: 0.92)
                                            : NSColor(srgbRed: 0.99, green: 0.993, blue: 0.993, alpha: 0.9)).cgColor
        clip.layer?.borderColor = NSColor(white: dark ? 1 : 0, alpha: 0.12).cgColor
        layer?.shadowOpacity = dark ? 0.5 : 0.2
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        place()
    }

    override func layout() {
        super.layout()
        place()
    }

    private func place() {
        glass.frame = bounds
        clip.frame = bounds
        let content = CGRect(x: 0, y: 0, width: bounds.width, height: max(contentHeight, 1))
        if contentView.frame != content { contentView.frame = content }
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: Self.radius,
                                   cornerHeight: Self.radius, transform: nil)
    }
}
