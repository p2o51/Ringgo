import AppKit
import WebKit

/// 划词浮窗外壳:非激活 NSPanel(来源 App 保持前台与选区),布局全部手算 frame。
///
/// - Esc / ⌘W 关闭;⌘P 钉住(失焦不关);⌘C 复制结果(焦点在网页或结果里有选区时让给系统复制);
/// - ⌘↩ 用结果替换原文(来源可编辑时);⌘1…⌘9 切换顶部工具;
/// - 未钉住时点别处(其他 App 或自家其他窗口)即关闭;
/// - 出现在鼠标旁,用户拖动过就记住位置;拖边缩放记住尺寸。
@MainActor
final class LookupPanelController: NSObject, NSWindowDelegate {

    enum KeyCommand: Equatable { case close, togglePin, copy, replace, tool(Int) }

    let panel: LookupPanel
    private let background = NSVisualEffectView()
    private let root = LookupRootView()
    let toolStrip = LookupToolStripView()
    private(set) var layout: LookupCardLayout
    private(set) var cardViews: [LookupCardID: LookupCardView] = [:]
    private var mouseMonitors: [Any] = []
    private var activationObserver: NSObjectProtocol?
    private let settings: SelectionTranslateSettings
    private var pinButton: NSButton?
    private var isApplyingLayout = false
    private var showsToolStrip = false

    private var toolStripHeight: CGFloat {
        showsToolStrip ? LookupToolStripView.height : 0
    }

    var isPinned = false {
        didSet { updatePinButton() }
    }
    var isVisible: Bool { panel.isVisible }

    /// 关闭后回调(控制器据此收尾:回收 WebView、取消翻译)。
    var onClose: (() -> Void)?
    /// ⌘C:返回 true = 已处理(复制了结果)。
    var onCopy: (() -> Bool)?
    /// ⌘↩:返回 true = 已处理(用结果替换了原文)。
    var onReplace: (() -> Bool)?
    /// ⌘1…⌘9:切到第 n 个工具(从 0 数);返回 true = 已处理。
    var onSelectToolIndex: ((Int) -> Bool)?
    /// 鼠标点在面板外(未钉住时关闭);测试截图时关掉。
    var closesOnOutsideClick = true

    static let defaultSize = CGSize(width: 420, height: 600)
    static let minSize = CGSize(width: 320, height: 160)

    init(settings: SelectionTranslateSettings) {
        self.settings = settings
        let size = settings.panelSize ?? Self.defaultSize
        layout = LookupCardLayout(cards: [], baseHeight: size.height)
        panel = LookupPanel(contentRect: NSRect(origin: .zero, size: size))
        super.init()
        panel.delegate = self
        panel.onKeyCommand = { [weak self] command in self?.handle(command) ?? false }

        background.material = .popover
        background.blendingMode = .behindWindow
        background.state = .active
        background.autoresizingMask = [.width, .height]
        panel.contentView = background
        root.frame = background.bounds
        root.autoresizingMask = [.width, .height]
        root.controller = self
        background.addSubview(root)
        toolStrip.isHidden = true
        toolStrip.onDragEnded = { [weak self] in self?.rememberPosition() }
        root.addSubview(toolStrip)
    }

    // MARK: - 内容

    /// 配置顶部一次性工具切换条（翻译 / 解释 / 总结 / 润色 / 自定义指令 + 常规搜索开关 + 钉住/关闭）。
    func configureToolStrip(items: [LookupToolStripView.Item],
                            activeToolID: String?,
                            searchVisible: Bool) {
        showsToolStrip = !items.isEmpty
        toolStrip.isHidden = !showsToolStrip
        if showsToolStrip {
            let controls = makeWindowControls()
            toolStrip.configure(items: items,
                                activeToolID: activeToolID,
                                searchVisible: searchVisible,
                                windowControls: controls)
        }
    }

    /// 换上一组卡片(旧卡片先 tearDown)。cards 自上而下。
    /// 已在窗口里的卡片视图(同一个对象)原样保留:切工具时搜索卡不重载、不闪。
    func setCards(_ cards: [(view: LookupCardView, sizing: LookupCardLayout.Sizing)]) {
        removeAllCards(keeping: Set(cards.map { ObjectIdentifier($0.view) }))
        layout = LookupCardLayout(cards: cards.map { .init(id: $0.view.id, sizing: $0.sizing) },
                                  baseHeight: layout.baseHeight)
        let single = cards.count == 1
        for (index, item) in cards.enumerated() {
            let view = item.view
            if view.superview !== root {
                // 先给个非零 frame:零宽时标题栏的 stack 约束会报冲突
                view.frame = NSRect(x: layout.metrics.padding, y: toolStripHeight,
                                    width: max(1, panel.frame.width - layout.metrics.padding * 2),
                                    height: layout.metrics.titleHeight)
                root.addSubview(view)
            }
            view.isCollapsed = false
            cardViews[view.id] = view
            let id = view.id
            // 只有一张卡时折叠 / 填满没有意义:不给箭头,单击不折叠(拖动照常)
            view.titleBar.isCollapsible = !single
            view.titleBar.onClick = single ? nil : { [weak self] in self?.toggleCollapse(id) }
            view.titleBar.onDoubleClick = single ? nil : { [weak self] in self?.toggleFill(id) }
            view.titleBar.onDragEnded = { [weak self] in self?.rememberPosition() }
            if index == 0, !showsToolStrip {
                installWindowControls(on: view)
            } else {
                view.windowControls = []
            }
        }
    }

    func removeAllCards(keeping kept: Set<ObjectIdentifier> = []) {
        for view in cardViews.values where !kept.contains(ObjectIdentifier(view)) {
            (view.body as? LookupWebBody)?.tearDown()
            view.removeFromSuperview()
        }
        cardViews.removeAll()
        if !showsToolStrip { pinButton = nil }
    }

    /// 卡片正文自然高度变化(译文到达 / 出错)。
    func setContentHeight(_ height: CGFloat, for id: LookupCardID) {
        layout.setContentHeight(height, for: id)
        applyLayout(animated: false)
    }

    func toggleCollapse(_ id: LookupCardID) {
        layout.toggleCollapse(id)
        applyLayout(animated: true)
    }

    func toggleFill(_ id: LookupCardID) {
        layout.toggleFill(id)
        applyLayout(animated: true)
    }

    // MARK: - 显示 / 关闭

    /// 出现在鼠标旁(或用户上次拖到的位置)。不激活 App:来源 App 继续在前台。
    func show(near mouse: CGPoint = NSEvent.mouseLocation) {
        let size = CGSize(width: panel.frame.width, height: layout.windowHeight + toolStripHeight)
        let topLeft = resolvedTopLeft(size: size, mouse: mouse)
        panel.setFrame(NSRect(x: topLeft.x, y: topLeft.y - size.height, width: size.width, height: size.height),
                       display: false)
        applyLayout(animated: false)
        panel.orderFrontRegardless()
        panel.makeKey() // 非激活面板可成为 key:Esc/⌘C/⌘P 有效,来源 App 不失去前台
        installMonitors()
    }

    func close() {
        guard panel.isVisible || !cardViews.isEmpty else { return }
        removeMonitors()
        panel.orderOut(nil)
        removeAllCards()
        isPinned = false
        onClose?()
    }

    private func resolvedTopLeft(size: CGSize, mouse: CGPoint) -> CGPoint {
        if panel.isVisible {
            return CGPoint(x: panel.frame.minX, y: panel.frame.maxY) // 已开着:原地换内容,不跳
        }
        if let saved = settings.panelTopLeft,
           let screen = NSScreen.screens.first(where: { $0.visibleFrame.insetBy(dx: -1, dy: -1).contains(saved) }) {
            return Self.clamp(topLeft: saved, size: size, into: screen.visibleFrame)
        }
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return Self.placement(mouse: mouse, size: size, visibleFrame: visible)
    }

    /// 鼠标右下方 16pt;放不下就翻到左侧 / 上方,最后夹进屏幕可见区。
    static func placement(mouse: CGPoint, size: CGSize, visibleFrame: NSRect) -> CGPoint {
        let offset: CGFloat = 16
        var x = mouse.x + offset
        if x + size.width > visibleFrame.maxX { x = mouse.x - offset - size.width }
        var top = mouse.y - offset
        if top - size.height < visibleFrame.minY { top = mouse.y + offset + size.height }
        return clamp(topLeft: CGPoint(x: x, y: top), size: size, into: visibleFrame)
    }

    static func clamp(topLeft: CGPoint, size: CGSize, into visible: NSRect) -> CGPoint {
        let x = min(max(topLeft.x, visible.minX), max(visible.minX, visible.maxX - size.width))
        let top = max(min(topLeft.y, visible.maxY), min(visible.maxY, visible.minY + size.height))
        return CGPoint(x: x, y: top)
    }

    private func rememberPosition() {
        settings.panelTopLeft = CGPoint(x: panel.frame.minX, y: panel.frame.maxY)
    }

    // MARK: - 布局(手算 frame;窗口高度变化时顶边不动)

    func applyLayout(animated: Bool) {
        guard !isApplyingLayout else { return }
        isApplyingLayout = true
        defer { isApplyingLayout = false }
        for card in layout.cards {
            cardViews[card.id]?.isCollapsed = card.isCollapsed
        }
        // 先按当前宽度量好短卡的自然高度再定窗口高度:否则第一次出窗用的是 0,
        // 加载态被压扁、结果一到窗口再跳一次
        measureFitContent(width: panel.frame.width - layout.metrics.padding * 2)
        let targetHeight = layout.windowHeight + toolStripHeight
        var frame = panel.frame
        let animate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && panel.isVisible
        if abs(frame.height - targetHeight) > 0.5 {
            let top = frame.maxY
            frame.size.height = targetHeight
            frame.origin.y = top - targetHeight
            panel.setFrame(frame, display: true, animate: animate)
        }
        root.frame = background.bounds
        layoutCards(animated: animate)
    }

    fileprivate func layoutCards(animated: Bool) {
        if showsToolStrip {
            toolStrip.frame = NSRect(x: 0, y: 0, width: root.bounds.width, height: toolStripHeight)
        }
        let width = root.bounds.width - layout.metrics.padding * 2
        // 短卡自然高度依赖宽度:宽度变了(拖边缩放)重新量
        measureFitContent(width: width)
        for slot in layout.slots {
            guard let view = cardViews[slot.id] else { continue }
            let frame = NSRect(x: layout.metrics.padding, y: slot.minY + toolStripHeight, width: width, height: slot.height)
            if animated {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.18
                    context.allowsImplicitAnimation = true
                    view.animator().frame = frame
                }
            } else {
                view.frame = frame
            }
        }
    }

    private func measureFitContent(width: CGFloat) {
        guard width > 0 else { return }
        for card in layout.cards where card.sizing == .fitContent {
            if let body = cardViews[card.id]?.body as? LookupTextBody {
                let natural = body.naturalHeight(forWidth: width)
                if abs(natural - card.contentHeight) > 0.5 { layout.setContentHeight(natural, for: card.id) }
            }
        }
    }

    // MARK: - 窗口控件(钉住 / 关闭,优先放顶部工具条,无工具条时放首卡标题栏)

    private func makeWindowControls() -> [NSView] {
        let pin = LookupCardTitleBar.iconButton(symbol: "pin", help: L10n.t("lookup.pin_help", "固定窗口（⌘P）")) { [weak self] in
            self?.isPinned.toggle()
        }
        let close = LookupCardTitleBar.iconButton(symbol: "xmark", help: L10n.t("lookup.close_help", "关闭（Esc）")) { [weak self] in
            self?.close()
        }
        pinButton = pin
        updatePinButton()
        return [pin, close]
    }

    private func installWindowControls(on card: LookupCardView) {
        card.windowControls = makeWindowControls()
    }

    private func updatePinButton() {
        pinButton?.image = NSImage(systemSymbolName: isPinned ? "pin.fill" : "pin", accessibilityDescription: nil)
        pinButton?.contentTintColor = isPinned ? .controlAccentColor : .secondaryLabelColor
    }

    // MARK: - 键盘

    private func handle(_ command: KeyCommand) -> Bool {
        switch command {
        case .close:
            close()
            return true
        case .togglePin:
            isPinned.toggle()
            return true
        case .copy:
            let responder = panel.firstResponder
            if OverlayWindowController.responderIsInWebView(responder) { return false }
            if let textView = responder as? NSTextView, textView.selectedRange().length > 0 {
                textView.copy(nil)
                return true
            }
            return onCopy?() ?? false
        case .replace:
            return onReplace?() ?? false
        case .tool(let index):
            return onSelectToolIndex?(index) ?? false
        }
    }

    // MARK: - 点别处关闭

    private func installMonitors() {
        guard mouseMonitors.isEmpty else { return }
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.outsideInteraction() }
        }) {
            mouseMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated {
                if let self, event.window !== self.panel { self.outsideInteraction() }
            }
            return event
        }) {
            mouseMonitors.append(local)
        }
        // ⌘Tab 切走等非点击的失焦:来源 App 之外的 App 被激活也算「去了别处」
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                guard let self, app?.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
                self.outsideInteraction()
            }
        }
    }

    private func removeMonitors() {
        mouseMonitors.forEach(NSEvent.removeMonitor)
        mouseMonitors.removeAll()
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
        }
        activationObserver = nil
    }

    private func outsideInteraction() {
        guard closesOnOutsideClick, !isPinned, panel.isVisible else { return }
        close()
    }

    // MARK: - NSWindowDelegate

    func windowDidEndLiveResize(_ notification: Notification) {
        // 只有「窗口处于基准高度」(有展开的长卡 / 填满模式)时拖出的高度才是新基准;
        // 收缩态拖高度不算,applyLayout 会把窗口收回内容高度
        let cardsHeight = max(Self.minSize.height, panel.frame.height - toolStripHeight)
        if abs(layout.windowHeight - layout.baseHeight) < 0.5 {
            layout.baseHeight = cardsHeight
        }
        settings.panelSize = CGSize(width: panel.frame.width, height: layout.baseHeight)
        rememberPosition()
        applyLayout(animated: false)
    }

    func windowDidResize(_ notification: Notification) {
        guard !isApplyingLayout else { return }
        root.frame = background.bounds
        if showsToolStrip {
            toolStrip.frame = NSRect(x: 0, y: 0, width: root.bounds.width, height: toolStripHeight)
        }
        if panel.inLiveResize {
            // 实时缩放:按当前窗口高度临时重算(拖动结束再落为基准)
            var live = layout
            live.baseHeight = max(Self.minSize.height, panel.frame.height - toolStripHeight)
            let width = root.bounds.width - layout.metrics.padding * 2
            var y = live.metrics.padding + toolStripHeight
            for (card, height) in zip(live.cards, live.heights) {
                cardViews[card.id]?.frame = NSRect(x: live.metrics.padding, y: y, width: width, height: height)
                y += height + live.metrics.gap
            }
        }
    }
}

/// 卡片容器(翻转坐标,自上而下排)。
@MainActor
final class LookupRootView: NSView {
    weak var controller: LookupPanelController?
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
}

/// 非激活浮窗:能成为 key(收键盘)但不激活 App,来源 App 的前台与选区都保留。
@MainActor
final class LookupPanel: NSPanel {
    var onKeyCommand: ((LookupPanelController.KeyCommand) -> Bool)?

    init(contentRect: NSRect) {
        super.init(contentRect: contentRect,
                   styleMask: [.nonactivatingPanel, .titled, .resizable, .fullSizeContentView],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        isReleasedWhenClosed = false
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = false
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        animationBehavior = .utilityWindow
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        minSize = LookupPanelController.minSize
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            standardWindowButton(button)?.isHidden = true
        }
        setAccessibilityLabel(L10n.t("lookup.a11y.panel", "划词结果"))
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, let command = Self.command(for: event),
           onKeyCommand?(command) == true {
            return
        }
        super.sendEvent(event)
    }

    static func command(for event: NSEvent) -> LookupPanelController.KeyCommand? {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.keyCode == 53, flags.isEmpty { return .close } // Esc
        guard flags == .command else { return nil }
        if event.keyCode == 36 || event.keyCode == 76 { return .replace } // ⌘↩ / ⌘ 小键盘 Enter
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        switch chars {
        case "p": return .togglePin
        case "w": return .close
        case "c": return .copy
        default:
            // ⌘1…⌘9(按键位,不受输入法 / 键盘布局影响)
            let digitKeyCodes: [UInt16] = [18, 19, 20, 21, 23, 22, 26, 28, 25]
            if let index = digitKeyCodes.firstIndex(of: event.keyCode) { return .tool(index) }
            return nil
        }
    }
}
