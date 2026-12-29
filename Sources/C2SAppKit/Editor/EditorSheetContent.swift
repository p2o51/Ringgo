import AppKit
import SwiftUI
import C2SCore

/// 结果面板的内容:顶上一条(↗ 复制 … ×,看链接时 ‹ ›),下面是回答 / Google 的页面 / 出错说明。
/// 高度由这里量出来交给舞台;写的过程中按几行一级往上长,写完再收到正好。
@MainActor
final class EditorSheetContentView: NSView {
    static let stripHeight: CGFloat = 40
    private static let side: CGFloat = 24, top: CGFloat = 6, foot: CGFloat = 22
    /// 流式时一次长这么多(三行)。
    private static let step: CGFloat = 69

    /// Google 的页面摆在这里(由 `EditorSearchSession` 放进来)。
    let pageHolder = NSView()
    weak var stage: EditorStageController?

    private let session: EditorSearchSession
    private let strip: NSHostingView<EditorSheetStrip>
    private let body = EditorFlippedView()
    private let notice = NSHostingView(rootView: EditorSheetNotice(text: ""))
    private let answer = EditorAnswerView()
    private let spinner = NSProgressIndicator()
    private var errorView: NSView?
    private var detailView: NSView?
    private let detailModel = DetailPanelModel()
    private var detailToken = 0
    private var streamedHeight: (narrow: CGFloat, wide: CGFloat) = (0, 0)
    private var shownKind = ""

    init(session: EditorSearchSession, tint: EditorTint) {
        self.session = session
        strip = NSHostingView(rootView: EditorSheetStrip(session: session, detail: detailModel, tint: tint))
        super.init(frame: .zero)
        // 尺寸和位置都由这里给:面板移动时它们不必跟着重算
        strip.sizingOptions = []
        strip.safeAreaRegions = []
        notice.sizingOptions = []
        notice.safeAreaRegions = []
        wantsLayer = true
        body.wantsLayer = true
        addSubview(body)
        body.addSubview(pageHolder)
        body.addSubview(answer)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        body.addSubview(spinner)
        addSubview(notice)
        addSubview(strip)
        notice.isHidden = true
        pageHolder.isHidden = true
        answer.isHidden = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(L10n.t("editor.sheet.label", "结果"))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    var answerView: EditorAnswerView { answer }

    // MARK: 摆放

    override func layout() {
        super.layout()
        strip.frame = CGRect(x: 0, y: 0, width: bounds.width, height: Self.stripHeight)
        var y = Self.stripHeight
        if !notice.isHidden {
            let height = noticeHeight(bounds.width)
            notice.frame = CGRect(x: 0, y: y, width: bounds.width, height: height)
            y += height
        }
        body.frame = CGRect(x: 0, y: y, width: bounds.width, height: max(1, bounds.height - y))
        for view in [pageHolder, errorView, detailView] where view != nil { view?.frame = body.bounds }
        answer.frame = body.bounds
        answer.insets = NSEdgeInsets(top: Self.top, left: Self.side, bottom: Self.foot, right: Self.side)
        spinner.frame = CGRect(x: (body.bounds.width - 16) / 2, y: max(8, min(24, body.bounds.height / 2 - 8)),
                               width: 16, height: 16)
    }

    private func noticeHeight(_ width: CGFloat) -> CGFloat {
        guard let text = session.notice, session.detail == nil else { return 0 }
        return ceil(EditorSheetNotice.height(of: text, width: width))
    }

    // MARK: 内容

    /// 换成会话此刻的样子,并把高度告诉舞台。
    func render(fresh: Bool) {
        guard session.isOpen else { return }
        let kind: String
        var narrow: CGFloat = 0, wide: CGFloat = 0
        var full = false

        if let detail = session.detail {
            kind = "detail"
            full = true
            if detailView == nil || detailToken != detail.token {
                let view = NSHostingView(rootView: DetailWebView(initialURL: detail.url, token: detail.token,
                                                                 model: detailModel))
                detailView?.removeFromSuperview()
                body.addSubview(view)
                detailView = view
                detailToken = detail.token
            }
        } else {
            detailView?.removeFromSuperview()
            detailView = nil
            switch session.face {
            case .none:
                return
            case .waiting:
                // 已经开着:先别变大小,等内容来了一起变
                kind = "waiting"
                (narrow, wide) = (64, 64)
                full = stage?.sheet == .full && !fresh
            case .page:
                kind = "page"
                full = true
            case .answer(let text, let question, let note, let done):
                kind = "answer"
                answer.set(text.attributed(question: question, note: note),
                           fades: !fresh && !(stage?.reducesMotion ?? false))
                narrow = answer.height(width: EditorStage.sheetWidth - Self.side * 2) + Self.top + Self.foot
                wide = answer.height(width: EditorStage.wideSheetWidth - Self.side * 2) + Self.top + Self.foot
                if done {
                    streamedHeight = (0, 0)
                } else {
                    if fresh { streamedHeight = (0, 0) }
                    func up(_ h: CGFloat, _ last: CGFloat) -> CGFloat { max(last, ceil(h / Self.step) * Self.step) }
                    streamedHeight = (up(narrow, streamedHeight.narrow), up(wide, streamedHeight.wide))
                    (narrow, wide) = streamedHeight
                }
            case .error(let message, let recoveries):
                kind = "error"
                errorView?.removeFromSuperview()
                let view = NSHostingView(rootView: EditorSheetError(message: message, recoveries: recoveries,
                                                                    session: session))
                body.addSubview(view)
                errorView = view
                narrow = EditorSheetError.height(message, width: EditorStage.sheetWidth)
                wide = EditorSheetError.height(message, width: EditorStage.wideSheetWidth)
            }
        }

        if kind != shownKind {
            crossfade()
            shownKind = kind
            pageHolder.isHidden = kind != "page"
            answer.isHidden = kind != "answer"
            if kind != "error" { errorView?.removeFromSuperview(); errorView = nil }
            if kind == "waiting" { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        }
        let faded: CGFloat = session.isStale ? 0.35 : 1
        if answer.alphaValue != faded {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.15
                answer.animator().alphaValue = faded
            }
        }
        if let text = session.notice, session.detail == nil {
            notice.rootView = EditorSheetNotice(text: text)
            notice.isHidden = false
        } else {
            notice.isHidden = true
        }
        needsLayout = true

        guard let stage else { return }
        if full {
            stage.show(.full, repick: fresh)
        } else {
            let head = Self.stripHeight
            stage.show(.content(height: head + noticeHeight(EditorStage.sheetWidth) + narrow,
                                wideHeight: head + noticeHeight(EditorStage.wideSheetWidth) + wide),
                       repick: fresh)
        }
        if fresh { NSAccessibility.post(element: self, notification: .layoutChanged) }
    }

    /// 内容换样子时淡一下,不硬切。
    private func crossfade() {
        guard !shownKind.isEmpty, window != nil else { return }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = 0.16
        body.layer?.add(fade, forKey: "swap")
    }
}

final class EditorFlippedView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - 回答正文

/// 可选中、可滚动的正文。新写出来的字淡进来;高度用同一套排版引擎量,不会差一行。
@MainActor
final class EditorAnswerView: NSView {
    let textView: EditorAnswerTextView
    private let scroll = EditorOverlayScrollView()
    private let storage = NSTextStorage()
    private var rulers: [CGFloat: (NSLayoutManager, NSTextContainer)] = [:]
    var insets = NSEdgeInsets() { didSet { place() } }

    init() {
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: CGSize(width: 300, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = true
        layout.addTextContainer(container)
        textView = EditorAnswerTextView(frame: .zero, textContainer: container)
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.maxSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        super.init(frame: .zero)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.verticalScrollElasticity = .automatic
        scroll.automaticallyAdjustsContentInsets = false
        scroll.documentView = textView
        addSubview(scroll)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        place()
    }

    private func place() {
        scroll.frame = bounds
        textView.textContainerInset = NSSize(width: insets.left, height: insets.top)
        textView.minSize = CGSize(width: 0, height: 0)
        if textView.frame.width != bounds.width { textView.setFrameSize(CGSize(width: bounds.width, height: textView.frame.height)) }
        // 上下留白不一样:多出来的放在滚动区底部
        scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: max(0, insets.bottom - insets.top), right: 0)
    }

    /// 接着往下写的只补后面一段(前面的选区、滚动位置都不动)。
    func set(_ text: NSAttributedString, fades: Bool) {
        let old = storage.string as NSString, new = text.string as NSString
        guard !storage.isEqual(to: text) else { return }
        let common = Self.commonPrefix(old, new)
        let continues = common > 0 && old.length > 0 && common >= old.length - 4
        storage.beginEditing()
        if continues {
            storage.replaceCharacters(in: NSRange(location: common, length: old.length - common),
                                      with: text.attributedSubstring(from: NSRange(location: common, length: new.length - common)))
            // 段距会因为后面接了空行而变
            text.enumerateAttributes(in: NSRange(location: 0, length: common)) { attributes, range, _ in
                storage.setAttributes(attributes, range: range)
            }
        } else {
            storage.setAttributedString(text)
        }
        storage.endEditing()
        if continues, fades, new.length > common {
            textView.fadeIn(NSRange(location: common, length: new.length - common))
        } else if !continues {
            textView.stopFading()
            textView.setSelectedRange(NSRange(location: 0, length: 0))
            textView.scroll(.zero)
        }
    }

    private static func commonPrefix(_ a: NSString, _ b: NSString) -> Int {
        let limit = min(a.length, b.length)
        guard limit > 0 else { return 0 }
        // 一般是原样接着写
        if b.hasPrefix(a as String) { return a.length }
        var i = 0
        while i < limit, a.character(at: i) == b.character(at: i) { i += 1 }
        return i
    }

    func height(width: CGFloat) -> CGFloat {
        let (layout, container) = rulers[width] ?? {
            let layout = NSLayoutManager()
            let container = NSTextContainer(size: CGSize(width: width, height: CGFloat.greatestFiniteMagnitude))
            container.lineFragmentPadding = 0
            layout.addTextContainer(container)
            storage.addLayoutManager(layout)
            rulers[width] = (layout, container)
            return (layout, container)
        }()
        layout.ensureLayout(for: container)
        return ceil(layout.usedRect(for: container).height)
    }
}

/// 滚动条总是浮在内容上:接着鼠标时系统会换成占宽度的那种,字就会跟着挪。
private final class EditorOverlayScrollView: NSScrollView {
    override var scrollerStyle: NSScroller.Style {
        get { .overlay }
        set { super.scrollerStyle = .overlay }
    }

    override func tile() {
        super.scrollerStyle = .overlay
        super.tile()
    }
}

final class EditorAnswerTextView: NSTextView {
    override var textContainerOrigin: NSPoint {
        NSPoint(x: textContainerInset.width, y: textContainerInset.height)
    }

    private var fades: [(range: NSRange, start: CFTimeInterval)] = []
    private var timer: Timer?
    private static let fadeTime: CFTimeInterval = 0.22

    /// 菜单栏 App 没有「编辑」菜单,⌘C 由窗口的键盘监听转到这里:有选中就拷选中的。
    var selectedText: String? {
        let range = selectedRange()
        guard range.length > 0 else { return nil }
        return (string as NSString).substring(with: range)
    }

    func fadeIn(_ range: NSRange) {
        fades.append((range, CACurrentMediaTime()))
        step()
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.step() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stopFading() {
        fades = []
        timer?.invalidate()
        timer = nil
        guard let layoutManager else { return }
        layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(location: 0, length: string.utf16.count))
    }

    private func step() {
        guard let layoutManager, let textStorage else { return }
        let now = CACurrentMediaTime()
        let all = NSRange(location: 0, length: textStorage.length)
        for fade in fades {
            let range = NSIntersectionRange(fade.range, all)
            guard range.length > 0 else { continue }
            let progress = min(1, (now - fade.start) / Self.fadeTime)
            if progress >= 1 {
                layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range)
            } else {
                layoutManager.addTemporaryAttribute(.foregroundColor, value: NSColor.labelColor.withAlphaComponent(progress * 0.85),
                                                    forCharacterRange: range)
            }
        }
        fades.removeAll { now - $0.start >= Self.fadeTime }
        if fades.isEmpty {
            timer?.invalidate()
            timer = nil
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { stopFading() }
    }
}

// MARK: - 顶上一条

private struct EditorSheetStrip: View {
    @ObservedObject var session: EditorSearchSession
    @ObservedObject var detail: DetailPanelModel
    let tint: EditorTint
    @State private var copied = false
    @State private var copyReset: Task<Void, Never>?

    var body: some View {
        HStack(spacing: 4) {
            if session.detail != nil {
                button("chevron.backward", L10n.t("common.back", "返回")) {
                    if detail.canGoBack { detail.goBack() } else { session.closeDetail() }
                }
                if detail.canGoForward {
                    button("chevron.forward", L10n.t("detail.forward", "前进")) { detail.goForward() }
                }
            }
            if canOpen {
                ConfirmOpenButton(urlProvider: { session.detail == nil ? session.pageURL : (detail.currentURL ?? session.detail?.url) },
                                  disabledReason: session.openInBrowserDisabledReason, onOpened: {}, minimumSize: 28)
                    .frame(minWidth: 28, minHeight: 28)
            }
            if session.detail == nil, session.answerText != nil {
                button(copied ? "checkmark" : "doc.on.doc",
                       copied ? L10n.t("barcode.copied", "已复制") : L10n.t("editor.copy_answer", "复制回答"),
                       colour: copied ? .green : nil) {
                    guard session.copyAnswer() else { return }
                    copied = true
                    copyReset?.cancel()
                    copyReset = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_400_000_000)
                        if !Task.isCancelled { copied = false }
                    }
                }
            }
            Spacer(minLength: 0)
            if session.detail != nil, detail.isLoading { ProgressView().controlSize(.mini) }
            Button { session.close() } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 16, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L10n.t("editor.sheet.close", "收起"))
            .accessibilityLabel(L10n.t("editor.sheet.close", "收起"))
        }
        .padding(.horizontal, 8)
        .padding(.top, 4)
        .frame(maxWidth: .infinity, minHeight: EditorSheetContentView.stripHeight, maxHeight: EditorSheetContentView.stripHeight)
        .tint(tint.accent)
        .onChange(of: session.currentID) { _, _ in copied = false }
    }

    private var canOpen: Bool {
        if session.detail != nil { return true }
        switch session.face {
        case .answer(_, _, _, let done): return done
        case .page: return true
        case .none, .waiting, .error: return false
        }
    }

    private func button(_ symbol: String, _ label: String, colour: Color? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(colour.map(AnyShapeStyle.init) ?? AnyShapeStyle(.secondary))
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }
}

// MARK: - 提示与出错

private struct EditorSheetNotice: View {
    let text: String
    private static let font = NSFont.systemFont(ofSize: 13)
    /// 系统橙在浅底上读不清(约 2:1),浅色用深一档的。
    private static let colour = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? .systemOrange : NSColor(srgbRed: 0.62, green: 0.30, blue: 0, alpha: 1)
    }

    static func height(of text: String, width: CGFloat) -> CGFloat {
        let box = (text as NSString).boundingRect(with: CGSize(width: width - 48, height: 1000),
                                                  options: [.usesLineFragmentOrigin, .usesFontLeading],
                                                  attributes: [.font: font])
        return box.height + 12
    }

    var body: some View {
        Text(text)
            .font(Font(Self.font))
            .foregroundStyle(Color(nsColor: Self.colour))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(.horizontal, 24)
            .padding(.top, 4)
    }
}

private struct EditorSheetError: View {
    let message: String
    let recoveries: [EditorSearchSession.Recovery]
    let session: EditorSearchSession
    private static let font = NSFont.systemFont(ofSize: 15)

    static func height(_ message: String, width: CGFloat) -> CGFloat {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        let box = (message as NSString).boundingRect(with: CGSize(width: width - 48, height: 2000),
                                                     options: [.usesLineFragmentOrigin, .usesFontLeading],
                                                     attributes: [.font: font, .paragraphStyle: style])
        return ceil(box.height) + 6 + 14 + 28 + 22
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(message)
                .font(Font(Self.font))
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                ForEach(recoveries, id: \.self) { recovery in
                    Button(title(recovery)) { session.recover(recovery) }
                        .controlSize(.large)
                }
            }
            .frame(height: 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, 24)
        .padding(.top, 6)
    }

    private func title(_ recovery: EditorSearchSession.Recovery) -> String {
        switch recovery {
        case .retry: return L10n.t("common.retry", "重试")
        case .login: return L10n.t("result.login_google", "登录 Google")
        case .showPage: return L10n.t("lookup.show_page", "显示页面")
        }
    }
}
