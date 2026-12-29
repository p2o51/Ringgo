import AppKit
import WebKit

// MARK: - 顶部一次性工具条（翻译 / 解释 / 总结 / 润色 / 自定义指令 + 常规搜索开关 + 钉住/关闭）

/// 划词浮窗顶部紧凑工具条：支持切换一次性结果工具、按需展开常规 Google 搜索（无 AI Mode），
/// 空白区拖动可移动浮窗。
@MainActor
final class LookupToolStripView: NSView {
    struct Item: Equatable {
        let id: String
        let title: String
        let symbol: String
    }

    var onSelectTool: ((String) -> Void)?
    var onToggleSearch: (() -> Void)?
    var onDragEnded: (() -> Void)?

    private let scrollView = NSScrollView()
    private let pillStack = NSStackView()
    private let rightStack = NSStackView()
    private let separator = NSBox()
    private var pillButtons: [String: NSButton] = [:]
    private var searchButton: NSButton?
    private var activeToolID: String?
    private var searchVisible = false
    private var mouseDownEvent: NSEvent?
    private var didDrag = false

    static let height: CGFloat = 34

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true

        pillStack.orientation = .horizontal
        pillStack.alignment = .centerY
        pillStack.spacing = 4

        let clip = NSClipView()
        clip.drawsBackground = false
        scrollView.contentView = clip
        scrollView.documentView = pillStack
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        addSubview(scrollView)

        rightStack.orientation = .horizontal
        rightStack.alignment = .centerY
        rightStack.spacing = 2
        addSubview(rightStack)

        separator.boxType = .separator
        addSubview(separator)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    func configure(items: [Item],
                   activeToolID: String?,
                   searchVisible: Bool,
                   windowControls: [NSView]) {
        self.activeToolID = activeToolID
        self.searchVisible = searchVisible

        pillButtons.removeAll()
        var views: [NSView] = []
        for (index, item) in items.enumerated() {
            let btn = makePillButton(item: item, active: item.id == activeToolID)
            btn.toolTip = index < 9 ? "\(item.title)（⌘\(index + 1)）" : item.title
            pillButtons[item.id] = btn
            views.append(btn)
        }
        pillStack.setViews(views, in: .leading)
        pillStack.layoutSubtreeIfNeeded()
        pillStack.frame = NSRect(origin: .zero,
                                 size: NSSize(width: pillStack.fittingSize.width, height: Self.height - 6))

        let search = LookupCardTitleBar.iconButton(
            symbol: "magnifyingglass",
            help: L10n.t("lookup.toggle_search_help", "显示或隐藏 Google 搜索")
        ) { [weak self] in
            self?.onToggleSearch?()
        }
        searchButton = search
        updateSearchButtonAppearance()
        rightStack.setViews([search] + windowControls, in: .leading)
        needsLayout = true
    }

    func setActiveTool(_ id: String?, searchVisible: Bool) {
        self.activeToolID = id
        self.searchVisible = searchVisible
        for (toolID, btn) in pillButtons {
            stylePillButton(btn, active: toolID == id)
        }
        updateSearchButtonAppearance()
    }

    private func updateSearchButtonAppearance() {
        searchButton?.contentTintColor = searchVisible ? .controlAccentColor : .secondaryLabelColor
    }

    private func makePillButton(item: Item, active: Bool) -> NSButton {
        let id = item.id
        let btn = ClosureButton { [weak self] in self?.onSelectTool?(id) }
        btn.title = item.title
        btn.image = NSImage(systemSymbolName: item.symbol, accessibilityDescription: item.title)
        btn.imagePosition = .imageLeading
        btn.symbolConfiguration = .init(pointSize: 10.5, weight: .medium)
        btn.font = .systemFont(ofSize: 11.5, weight: .medium)
        btn.isBordered = false
        btn.bezelStyle = .regularSquare
        btn.wantsLayer = true
        btn.layer?.cornerRadius = 6
        btn.layer?.cornerCurve = .continuous
        stylePillButton(btn, active: active)
        btn.sizeToFit()
        let size = NSSize(width: btn.frame.width + 12, height: 22)
        btn.widthAnchor.constraint(equalToConstant: size.width).isActive = true
        btn.heightAnchor.constraint(equalToConstant: size.height).isActive = true
        return btn
    }

    private func stylePillButton(_ btn: NSButton, active: Bool) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if active {
                btn.contentTintColor = .controlAccentColor
                btn.attributedTitle = NSAttributedString(
                    string: btn.title,
                    attributes: [.font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
                                 .foregroundColor: NSColor.controlAccentColor]
                )
                btn.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.14).cgColor
            } else {
                btn.contentTintColor = .secondaryLabelColor
                btn.attributedTitle = NSAttributedString(
                    string: btn.title,
                    attributes: [.font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
                                 .foregroundColor: NSColor.secondaryLabelColor]
                )
                btn.layer?.backgroundColor = NSColor.clear.cgColor
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        for (toolID, btn) in pillButtons {
            stylePillButton(btn, active: toolID == activeToolID)
        }
    }

    override func layout() {
        super.layout()
        let rightSize = rightStack.fittingSize
        let rightWidth = max(76, rightSize.width)
        let padH: CGFloat = 8
        rightStack.frame = NSRect(x: bounds.width - padH - rightWidth,
                                  y: (bounds.height - 24) / 2,
                                  width: rightWidth,
                                  height: 24)
        let scrollWidth = max(20, rightStack.frame.minX - padH - 6)
        scrollView.frame = NSRect(x: padH, y: 3, width: scrollWidth, height: bounds.height - 6)
        pillStack.frame = NSRect(x: 0, y: 0,
                                 width: max(scrollWidth, pillStack.fittingSize.width),
                                 height: scrollView.bounds.height)
        separator.frame = NSRect(x: 8, y: bounds.height - 1, width: max(0, bounds.width - 16), height: 1)
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownEvent = event
        didDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = mouseDownEvent, !didDrag else { return }
        let dx = event.locationInWindow.x - start.locationInWindow.x
        let dy = event.locationInWindow.y - start.locationInWindow.y
        guard dx * dx + dy * dy > 9 else { return }
        didDrag = true
        window?.performDrag(with: start)
        onDragEnded?()
    }

    override func mouseUp(with event: NSEvent) {
        mouseDownEvent = nil
        didDrag = false
    }
}

// MARK: - 卡片外壳(纯 AppKit:标题栏 + 正文容器)

/// 一张结果卡:标题栏(单击折叠 / 双击填满 / 拖动移窗)+ 正文。
@MainActor
final class LookupCardView: NSView {
    let id: LookupCardID
    let titleBar: LookupCardTitleBar
    let body: NSView

    var isCollapsed = false {
        didSet {
            guard oldValue != isCollapsed else { return }
            body.isHidden = isCollapsed
            titleBar.setCollapsed(isCollapsed)
            needsLayout = true
        }
    }

    /// 卡片自己的动作按钮(复制、替换、在浏览器打开)。
    var accessories: [NSView] = [] { didSet { refreshAccessories() } }
    /// 浮窗级控件(钉住、关闭),只放在最上面那张卡。
    var windowControls: [NSView] = [] { didSet { refreshAccessories() } }

    /// 结果还没到(加载中 / 出错)时收起复制、替换等按钮:没有东西可复制,不摆空按钮。
    var accessoriesHidden = false { didSet { if oldValue != accessoriesHidden { refreshAccessories() } } }

    /// 结果还在往外写:按钮的位置先放一个小转圈,写完换成按钮。
    var isBusy = false { didSet { if oldValue != isBusy { refreshAccessories() } } }
    private lazy var busyIndicator: NSProgressIndicator = {
        let indicator = NSProgressIndicator()
        indicator.style = .spinning
        indicator.controlSize = .mini
        indicator.setAccessibilityLabel(L10n.t("lookup.translating_plain", "正在翻译…"))
        return indicator
    }()

    private func refreshAccessories() {
        if isBusy { busyIndicator.startAnimation(nil) }
        titleBar.setAccessories((isBusy ? [busyIndicator] : []) + (accessoriesHidden ? [] : accessories) + windowControls)
    }

    init(id: LookupCardID, title: String, symbol: String, body: NSView) {
        self.id = id
        self.titleBar = LookupCardTitleBar(title: title, symbol: symbol)
        self.body = body
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5
        addSubview(body)
        addSubview(titleBar)
        updateColors()
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(title)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func layout() {
        super.layout()
        let titleHeight = LookupCardLayout.Metrics().titleHeight
        titleBar.frame = NSRect(x: 0, y: 0, width: bounds.width, height: titleHeight)
        body.frame = NSRect(x: 0, y: titleHeight, width: bounds.width,
                            height: max(0, bounds.height - titleHeight))
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.72).cgColor
            layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }
}

/// 卡片标题栏:图标 + 标题 +(折叠时)一行预览 + 右侧动作按钮 + 折叠箭头。
/// 鼠标:按下后拖动 > 3pt = 拖动整个浮窗;否则单击 = 折叠/展开,双击 = 填满。
@MainActor
final class LookupCardTitleBar: NSView {
    var onClick: (() -> Void)?
    var onDoubleClick: (() -> Void)?
    /// 用户拖动浮窗结束(记住位置)。
    var onDragEnded: (() -> Void)?

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let previewLabel = NSTextField(labelWithString: "")
    private let chevron = NSImageView()
    private let accessoryStack = NSStackView()
    private let stack = NSStackView()
    private var title: String
    private var mouseDownEvent: NSEvent?
    private var didDrag = false

    /// 只有一张卡时为 false:不显示折叠箭头,单击 / 双击不折叠(拖动照常)。
    var isCollapsible = true {
        didSet {
            chevron.isHidden = !isCollapsible
            setAccessibilityRole(isCollapsible ? .button : .group)
        }
    }

    init(title: String, symbol: String) {
        self.title = title
        super.init(frame: NSRect(x: 0, y: 0, width: 400, height: LookupCardLayout.Metrics().titleHeight))
        iconView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        iconView.symbolConfiguration = .init(pointSize: 12, weight: .medium)
        iconView.contentTintColor = .secondaryLabelColor
        iconView.setContentHuggingPriority(.required, for: .horizontal)

        titleLabel.stringValue = title
        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        previewLabel.font = .systemFont(ofSize: 12)
        previewLabel.textColor = .secondaryLabelColor
        previewLabel.lineBreakMode = .byTruncatingTail
        previewLabel.maximumNumberOfLines = 1
        previewLabel.isHidden = true
        previewLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        previewLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        chevron.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)
        chevron.symbolConfiguration = .init(pointSize: 10, weight: .semibold)
        chevron.contentTintColor = .tertiaryLabelColor
        chevron.setContentHuggingPriority(.required, for: .horizontal)

        accessoryStack.orientation = .horizontal
        accessoryStack.spacing = 2
        accessoryStack.setContentHuggingPriority(.required, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 8)
        stack.setViews([iconView, titleLabel, previewLabel, spacer, accessoryStack, chevron], in: .leading)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        // 尾部约束非必需:卡片刚创建 / 动画途中宽度可能是 0,必需约束会报冲突;窄了就截断标题
        let trailing = stack.trailingAnchor.constraint(equalTo: trailingAnchor)
        trailing.priority = .defaultHigh
        let bottom = stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        bottom.priority = .defaultHigh
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            trailing,
            stack.topAnchor.constraint(equalTo: topAnchor),
            bottom,
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
        setAccessibilityHelp(L10n.t("lookup.a11y.title_help", "单击折叠或展开,双击让这张卡填满窗口"))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    func setTitle(_ title: String) {
        self.title = title
        titleLabel.stringValue = title
        setAccessibilityLabel(title)
    }

    /// 折叠时标题后面显示的一行预览(译文 / 查询词)。
    func setPreview(_ text: String) {
        previewLabel.stringValue = text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func setCollapsed(_ collapsed: Bool) {
        previewLabel.isHidden = !collapsed || previewLabel.stringValue.isEmpty
        chevron.image = NSImage(systemSymbolName: collapsed ? "chevron.right" : "chevron.down",
                                accessibilityDescription: nil)
    }

    func setAccessories(_ views: [NSView]) {
        accessoryStack.setViews(views, in: .leading)
    }

    /// 短暂替换标题(如「已复制」)。
    func flash(_ text: String) {
        let original = title
        titleLabel.stringValue = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, self.titleLabel.stringValue == text else { return }
            self.titleLabel.stringValue = original
        }
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownEvent = event
        didDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = mouseDownEvent, !didDrag else { return }
        let dx = event.locationInWindow.x - start.locationInWindow.x
        let dy = event.locationInWindow.y - start.locationInWindow.y
        guard dx * dx + dy * dy > 9 else { return }
        didDrag = true
        // performDrag 自带跟踪循环,鼠标抬起才返回
        window?.performDrag(with: start)
        onDragEnded?()
    }

    override func mouseUp(with event: NSEvent) {
        defer { mouseDownEvent = nil }
        guard !didDrag, isCollapsible else { return }
        // 单击立刻折叠/展开;双击的第二下再「填满」(结果与第一下无关,无需延迟判定)
        if event.clickCount >= 2 {
            onDoubleClick?()
        } else {
            onClick?()
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard isCollapsible else { return false }
        onClick?()
        return true
    }

    static func iconButton(symbol: String, help: String, action: @escaping () -> Void) -> NSButton {
        let button = ClosureButton(action: action)
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: help)
        button.symbolConfiguration = .init(pointSize: 11, weight: .medium)
        button.isBordered = false
        button.bezelStyle = .regularSquare
        button.contentTintColor = .secondaryLabelColor
        button.toolTip = help
        button.setAccessibilityLabel(help)
        button.widthAnchor.constraint(equalToConstant: 24).isActive = true
        button.heightAnchor.constraint(equalToConstant: 22).isActive = true
        return button
    }
}

/// 带闭包的按钮(避免 target/selector 样板)。
@MainActor
final class ClosureButton: NSButton {
    private let handler: () -> Void

    init(action: @escaping () -> Void) {
        self.handler = action
        super.init(frame: .zero)
        target = self
        self.action = #selector(fire)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func fire() { handler() }
}

// MARK: - 文本卡正文(译文;NSTextView,可选中复制)

@MainActor
final class LookupTextBody: NSView {
    /// 提示下面的按钮;第一个是主要动作。
    struct Action: Equatable {
        let title: String
        let handler: () -> Void
        static func == (lhs: Action, rhs: Action) -> Bool { lhs.title == rhs.title }
    }

    enum State: Equatable {
        case loading(String)
        /// 还在写:只显示,不能复制 / 替换(半截译文)。
        case partial(String)
        /// 完整结果;`note` 是正文下面的一行小字(如「只翻译了前 5000 个字」),不会被复制。
        case text(String, note: String? = nil)
        case message(String, actions: [Action])
        /// 要用户处理的网页(人机验证)。
        case page(NSView, actions: [Action])
    }

    /// 内容自然高度变化(浮窗据此重排)。
    var onNaturalHeightChange: (() -> Void)?
    private(set) var state: State = .loading("")

    private let scrollView = NSScrollView()
    private let textView = NSTextView()
    private let spinner = NSProgressIndicator()
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let noteLabel = NSTextField(wrappingLabelWithString: "")
    private let actionStack = NSStackView()
    private var pageView: NSView?
    private static let inset = NSSize(width: 12, height: 8)
    static let font = NSFont.systemFont(ofSize: 15)
    static let noteFont = NSFont.systemFont(ofSize: 11)
    /// 人机验证页的高度(验证框 + 说明放得下)。
    static let pageHeight: CGFloat = 440
    private static let actionRowHeight: CGFloat = 30
    /// 结果在这段时间内到达就直接出字,不闪一下「正在…」(本机翻译 / 近端接口常在 100ms 内)。
    static let loadingIndicatorDelay: TimeInterval = 0.25
    private var loadingToken = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.font = Self.font
        textView.textColor = .labelColor
        textView.textContainerInset = Self.inset
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineFragmentPadding = 0
        textView.isAutomaticLinkDetectionEnabled = false
        textView.setAccessibilityLabel(L10n.t("lookup.a11y.translation", "译文"))

        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        addSubview(scrollView)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        addSubview(spinner)

        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.maximumNumberOfLines = 4
        addSubview(statusLabel)

        noteLabel.font = Self.noteFont
        noteLabel.textColor = .secondaryLabelColor
        noteLabel.isHidden = true
        addSubview(noteLabel)

        actionStack.orientation = .horizontal
        actionStack.spacing = 8
        actionStack.isHidden = true
        addSubview(actionStack)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    var text: String? {
        if case .text(let value, _) = state { return value }
        return nil
    }

    private var note: String? {
        if case .text(_, let note) = state { return note }
        return nil
    }

    var textViewForCopy: NSTextView { textView }

    func setState(_ newState: State) {
        state = newState
        loadingToken &+= 1
        if case .loading = newState {} else { spinner.stopAnimation(nil) }
        var showsText = false, showsStatus = false
        var actions: [Action] = []
        var page: NSView?
        switch newState {
        case .loading(let message):
            statusLabel.stringValue = message
            // 先留一行空位,过一小会儿还没结果才出转圈和提示
            let token = loadingToken
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.loadingIndicatorDelay) { [weak self] in
                guard let self, self.loadingToken == token, case .loading = self.state else { return }
                self.spinner.startAnimation(nil)
                self.statusLabel.isHidden = false
            }
        case .partial(let value):
            showsText = true
            show(value)
        case .text(let value, let note):
            showsText = true
            show(value)
            noteLabel.stringValue = note ?? ""
        case .message(let message, let buttons):
            statusLabel.stringValue = message
            showsStatus = true
            actions = buttons
        case .page(let view, let buttons):
            page = view
            actions = buttons
        }
        scrollView.isHidden = !showsText
        noteLabel.isHidden = note == nil
        statusLabel.isHidden = !showsStatus
        setActions(actions)
        if pageView !== page {
            if pageView?.superview === self { pageView?.removeFromSuperview() }
            pageView = page
            if let page {
                page.autoresizingMask = []
                addSubview(page)
            }
        }
        needsLayout = true
        onNaturalHeightChange?()
    }

    /// 换正文。新文字只是接着旧文字往下写时只追加,用户正在选的字和滚动位置不动。
    private func show(_ value: String) {
        let old = textView.string
        if !old.isEmpty, value.hasPrefix(old), let storage = textView.textStorage {
            let added = String(value.dropFirst(old.count))
            guard !added.isEmpty else { return }
            storage.append(NSAttributedString(string: added, attributes: [.font: Self.font,
                                                                          .foregroundColor: NSColor.labelColor]))
        } else {
            textView.string = value
            textView.setSelectedRange(NSRange(location: 0, length: 0))
        }
    }

    private func setActions(_ actions: [Action]) {
        actionStack.setViews(actions.map { action in
            let button = ClosureButton(action: action.handler)
            button.title = action.title
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
            return button
        }, in: .leading)
        actionStack.isHidden = actions.isEmpty
    }

    /// 给定宽度下正文的自然高度(不含标题栏)。
    func naturalHeight(forWidth width: CGFloat) -> CGFloat {
        switch state {
        case .partial(let value):
            return Self.textHeight(value, width: width)
        case .text(let value, let note):
            return Self.textHeight(value, width: width) + Self.noteHeight(note, width: width)
        case .page:
            return Self.pageHeight + Self.actionRowHeight + Self.inset.height
        case .loading:
            // 与一行结果同高:短结果到达时窗口不跳
            return Self.oneLineHeight
        case .message(let message, let actions):
            let labelWidth = max(40, width - Self.inset.width * 2)
            let rect = (message as NSString).boundingRect(
                with: NSSize(width: labelWidth, height: 400),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: NSFont.systemFont(ofSize: 12)])
            return ceil(rect.height) + Self.inset.height * 2 + (actions.isEmpty ? 0 : Self.actionRowHeight)
        }
    }

    private static func noteHeight(_ note: String?, width: CGFloat) -> CGFloat {
        guard let note, !note.isEmpty else { return 0 }
        let rect = (note as NSString).boundingRect(
            with: NSSize(width: max(40, width - inset.width * 2), height: 200),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: noteFont])
        return ceil(rect.height) + inset.height
    }

    static let oneLineHeight: CGFloat = textHeight("Ag", width: 400)

    static func textHeight(_ text: String, width: CGFloat) -> CGFloat {
        let storage = NSTextStorage(string: text, attributes: [.font: font])
        let container = NSTextContainer(size: NSSize(width: max(20, width - inset.width * 2),
                                                     height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        let manager = NSLayoutManager()
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)
        return ceil(manager.usedRect(for: container).height) + inset.height * 2
    }

    override func layout() {
        super.layout()
        let noteHeight = Self.noteHeight(note, width: bounds.width)
        scrollView.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - noteHeight))
        noteLabel.frame = NSRect(x: Self.inset.width, y: bounds.height - noteHeight,
                                 width: bounds.width - Self.inset.width * 2, height: max(0, noteHeight - Self.inset.height))
        textView.frame.size.width = scrollView.contentSize.width
        let inset = Self.inset
        let lineMidY = Self.oneLineHeight / 2
        spinner.frame = NSRect(x: inset.width, y: lineMidY - 8, width: 16, height: 16)
        if case .loading = state {
            statusLabel.frame = NSRect(x: inset.width + 24, y: lineMidY - 9, width: bounds.width - inset.width * 2 - 24, height: 18)
        } else {
            let labelHeight = max(18, bounds.height - inset.height * 2 - (actionStack.isHidden ? 0 : Self.actionRowHeight))
            statusLabel.frame = NSRect(x: inset.width, y: inset.height, width: bounds.width - inset.width * 2,
                                       height: labelHeight)
        }
        let stackSize = actionStack.fittingSize
        actionStack.frame = NSRect(x: inset.width, y: bounds.height - stackSize.height - 6,
                                   width: stackSize.width, height: stackSize.height)
        pageView?.frame = NSRect(x: 0, y: 0, width: bounds.width,
                                 height: max(0, bounds.height - Self.actionRowHeight - inset.height))
    }
}

// MARK: - 网页卡正文(热池 WKWebView:Google 搜索 / AI 模式 / AI 模式翻译)

@MainActor
final class LookupWebBody: NSView, WKNavigationDelegate, WKUIDelegate {
    /// 搜索页首帧(FirstPaintBridge)或「只显示回答」就绪。
    var onFirstPaint: (() -> Void)?
    /// AI 模式翻译卡:回答区已隔离出来(或超时按原样显示)。
    var onRevealed: ((_ isolated: Bool) -> Void)?

    let isolateAnswer: Bool
    private var entry: WarmWebViewPool.Entry?
    private let placeholder = LookupPlaceholderView()
    private let spinner = NSProgressIndicator()
    private let statusLabel = NSTextField(labelWithString: "")
    private var revealed = false
    private var revealTimeout: DispatchWorkItem?
    private var messageProxy: LookupScriptProxy?
    private(set) var currentURL: URL?
    /// 构建时确定、出窗时再发的 URL(控制器统一安排加载顺序)。
    var pendingURL: URL?

    static let isolateMessageName = "c2sLookupAnswer"
    /// 回答区等多久还没认出来就按原样显示整页(AI 模式回答是流式的,首段一般 2–4s 出现)。
    static let revealTimeoutSeconds: TimeInterval = 9

    init(isolateAnswer: Bool, loadingText: String) {
        self.isolateAnswer = isolateAnswer
        super.init(frame: .zero)
        let entry = WarmWebViewPool.shared.checkout()
        self.entry = entry
        let webView = entry.webView
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.onDidOpenInBrowser = nil
        addSubview(webView)
        entry.firstPaintHandler.onFirstPaint = { [weak self] _ in
            MainActor.assumeIsolated { self?.handleFirstPaint() }
        }
        if isolateAnswer {
            let proxy = LookupScriptProxy { [weak self] body in
                guard (body as? String) == "isolated" else { return }
                self?.reveal(isolated: true)
            }
            messageProxy = proxy
            webView.configuration.userContentController.add(proxy, name: Self.isolateMessageName)
        }

        // 占位层盖在 WebView 上面(不用 alpha=0 藏 WebView:不可见的 WKWebView 会暂停
        // requestAnimationFrame,首帧桥和回答隔离脚本都依赖它)
        addSubview(placeholder)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        placeholder.addSubview(spinner)
        statusLabel.stringValue = loadingText
        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabelColor
        placeholder.addSubview(statusLabel)
        // 搜索卡:只盖到首帧;AI 翻译卡:盖到回答隔离完成,防止闪出整页 chrome
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    var webView: WKWebView? { entry?.webView }

    func load(_ url: URL) {
        currentURL = url
        revealed = false
        placeholder.isHidden = false
        entry?.webView.load(URLRequest(url: url))
        if isolateAnswer {
            revealTimeout?.cancel()
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated { self?.reveal(isolated: false) }
            }
            revealTimeout = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.revealTimeoutSeconds, execute: work)
        }
    }

    /// 浮窗关闭:解绑并把 WebView 还给热池(移除本卡注册的消息通道)。
    func tearDown() {
        revealTimeout?.cancel()
        guard let entry else { return }
        self.entry = nil
        if messageProxy != nil {
            entry.webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.isolateMessageName)
            messageProxy = nil
        }
        entry.webView.removeFromSuperview()
        WarmWebViewPool.shared.recycle(entry)
    }

    override func layout() {
        super.layout()
        entry?.webView.frame = bounds
        placeholder.frame = bounds
        spinner.frame = NSRect(x: 12, y: 12, width: 16, height: 16)
        statusLabel.frame = NSRect(x: 36, y: 12, width: max(0, bounds.width - 48), height: 18)
    }

    private func handleFirstPaint() {
        onFirstPaint?()
        onFirstPaint = nil
        if !isolateAnswer { reveal(isolated: false) }
    }

    private func reveal(isolated: Bool) {
        guard !revealed else { return }
        revealed = true
        revealTimeout?.cancel()
        placeholder.isHidden = true
        spinner.stopAnimation(nil)
        onRevealed?(isolated)
        onRevealed = nil
    }

    private func installIsolation(in webView: WKWebView) {
        guard isolateAnswer else { return }
        webView.evaluateJavaScript(AIModeAnswerIsolation.script, completionHandler: nil)
    }

    /// 提取已隔离的回答正文纯文本（用于 ⌘C / 复制按钮一键复制）。
    func extractAnswerText(completion: @escaping @MainActor (String?) -> Void) {
        guard let webView else { completion(nil); return }
        let js = #"""
        (function () {
          var el = document.querySelector('[data-container-id="main-col"]') || document.querySelector('[data-subtree="aimc"]');
          return el ? (el.innerText || '').trim() : '';
        })();
        """#
        webView.evaluateJavaScript(js) { result, _ in
            let text = (result as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            MainActor.assumeIsolated {
                completion((text?.isEmpty == false) ? text : nil)
            }
        }
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        installIsolation(in: webView)
        // 人机验证 / 登录 / consent 页上没有回答可隔离:马上露出来让用户处理,不干等超时
        if isolateAnswer, !Self.isAnswerPage(webView.url) { reveal(isolated: false) }
    }

    /// 能隔离出回答的页面 = google.com/search(非 /sorry)。
    static func isAnswerPage(_ url: URL?) -> Bool {
        guard let url, let host = url.host?.lowercased() else { return true } // about:blank 等过渡页不算
        guard url.scheme?.hasPrefix("http") == true else { return true }
        return (host == "www.google.com" || host == "google.com") && url.path == "/search"
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        installIsolation(in: webView) // 幂等(脚本自带去重)
        // 非 Google 搜索页(登录、consent、/sorry)没有首帧桥 → 加载完就揭开
        if !isolateAnswer { reveal(isolated: false) }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code != NSURLErrorCancelled { reveal(isolated: false) }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code != NSURLErrorCancelled { reveal(isolated: false) }
    }

    /// 点结果链接离开 Google → 交给默认浏览器(浮窗很小,不在里面浏览外站)。
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if navigationAction.targetFrame?.isMainFrame ?? true,
           let url = navigationAction.request.url,
           ResultWebView.isExternalDestination(url) {
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
            if ResultWebView.isExternalDestination(url) {
                NSWorkspace.shared.open(url)
            } else {
                webView.load(navigationAction.request)
            }
        }
        return nil
    }
}

/// 网页卡加载占位(跟随深浅色)。
@MainActor
final class LookupPlaceholderView: NSView {
    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
    }
}

/// 弱持有的消息代理:WKUserContentController 强持 handler,直接传卡片会成环。
final class LookupScriptProxy: NSObject, WKScriptMessageHandler {
    private let handler: @MainActor (Any) -> Void

    init(handler: @escaping @MainActor (Any) -> Void) {
        self.handler = handler
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        let body = message.body
        MainActor.assumeIsolated { handler(body) }
    }
}

/// AI 模式「只显示回答」(尽力而为):找到回答容器后,沿祖先链把每一层的兄弟节点都藏掉
/// (顶栏、tabs、用户提问气泡、底部追问输入框都在兄弟分支里)。只依赖较稳定的数据属性
/// `data-container-id="main-col"` / `data-subtree="aimc"`(2026-12 实测),不依赖混淆类名;
/// 认不出来就什么都不做,由原生侧超时后按原样显示整页。
enum AIModeAnswerIsolation {
    static let script = #"""
    (function () {
      if (window.__c2sIsolateInstalled) { return 'installed'; }
      window.__c2sIsolateInstalled = true;
      var announced = false, pending = false;
      function post(m) { try { window.webkit.messageHandlers.c2sLookupAnswer.postMessage(m); } catch (e) {} }
      function findAnswer() {
        return document.querySelector('[data-container-id="main-col"]')
            || document.querySelector('[data-subtree="aimc"]');
      }
      function ensureStyle() {
        if (document.getElementById('c2s-lookup-isolate')) { return; }
        var style = document.createElement('style');
        style.id = 'c2s-lookup-isolate';
        style.textContent = '[data-c2s-hide]{display:none !important}'
          + '[data-c2s-path]{margin-top:0 !important;padding-top:0 !important;min-height:0 !important}'
          + 'body{padding-top:0 !important;margin-top:0 !important}';
        (document.head || document.documentElement).appendChild(style);
      }
      function isolate() {
        var target = findAnswer();
        if (!target || !document.body) { return false; }
        for (var el = target; el && el !== document.body && el !== document.documentElement; el = el.parentElement) {
          var parent = el.parentElement;
          if (!parent) { break; }
          el.setAttribute('data-c2s-path', '');
          for (var i = 0; i < parent.children.length; i++) {
            var sib = parent.children[i];
            if (sib !== el && !/^(SCRIPT|STYLE|LINK|META)$/.test(sib.tagName) && !sib.hasAttribute('data-c2s-hide')) {
              sib.setAttribute('data-c2s-hide', '');
            }
          }
        }
        ensureStyle();
        if (!announced && (target.innerText || '').trim().length > 0) {
          announced = true;
          window.scrollTo(0, 0);
          post('isolated');
        }
        return true;
      }
      var observer = new MutationObserver(function () {
        if (pending) { return; }
        pending = true;
        setTimeout(function () { pending = false; isolate(); }, 16);
      });
      function start() {
        isolate();
        observer.observe(document.documentElement, { childList: true, subtree: true });
      }
      if (document.documentElement) { start(); } else { document.addEventListener('DOMContentLoaded', start); }
      return 'ok';
    })();
    """#
}
