import AppKit
import SwiftUI
import Foundation
import WebKit
import C2SCore

/// 结果面板数据模型(OverlayWindowController 持有并驱动)。
@MainActor
public final class ResultSheetModel: ObservableObject {
    @Published public var content: ResultContent = .hidden
    /// 搜索条药丸里展示的查询串。
    @Published public var query: String?
    /// 图搜时药丸里展示的裁剪缩略图(查询上下文,与文字 query 对等)。
    @Published public var queryImage: CGImage?
    /// 搜索框提交(F11 v2):文字模式 = 整条查询(可编辑替换);
    /// 图搜模式 = 追加条件(multisearch,图不被顶掉)。由 coordinator 按上下文路由。
    public var onQuerySubmit: ((String) -> Void)?
    /// 面板 WebView 当前主 frame URL(multisearch 需要带 vsrid 的结果页 URL)。
    public var currentPageURL: URL?
    /// 面板 WebView 报告 Lens 被风控拦截(参数 = 用户可读原因)。
    public var onLensBlocked: ((String) -> Void)?
    /// 面板 WebView 报告 Lens 导航失败(参数 = 用户可读原因)。
    public var onLensFailure: ((String) -> Void)?
    /// 每次 showResult 递增:同 URL 的「新一次搜索」也要强制重新加载
    /// (只挡 SwiftUI 重绘风暴,不挡用户重复搜索)。
    @Published public var loadToken = 0
    /// 面板右上 × 的动作:与 Esc 同义,退出整个覆盖层(独立窗时为关闭面板)。
    public var onDismiss: (() -> Void)?
    /// 仅收起结果面板（保留冻屏覆盖层与当前选区，方便继续调框/换词）。
    public var onCollapse: (() -> Void)?
    /// 点击药丸内工具模式 chip 的 ×，退出当前工具模式回到普通搜索/基础识图。
    public var onClearModeChip: (() -> Void)?
    /// × 按钮的无障碍标签（区分「退出圈选」与「关闭面板」）。
    public var dismissAccessibilityLabel: String?
    /// 自动换边:选区在右半屏 → 面板停靠左侧(false);手动拖过面板后不再自动换。
    @Published public var dockTrailing: Bool = true
    /// 本次覆盖层会话内用户是否手动拖动过面板(拖过 → 尊重手动位置)。
    public var userMovedPanel = false
    /// 主 frame URL 变化上报(整屏提问要等带 vsrid 的 URL 就绪)。
    public var onPageURLChanged: ((URL?) -> Void)?
    /// prompt 模式 chip(nil = 普通搜索):翻译/可视化/图片编辑。真实查询是
    /// prompt 包装 + AI Mode,药丸文本仍是原文或指令(可编辑重发)。
    @Published public var modeChip: QueryModeChip?
    /// 详情屏(双联手机屏):点结果里的外部链接后在旁边展开;nil = 收起。
    @Published public var detailURL: URL?
    /// 同一链接再次点击也要重载。
    @Published public var detailToken = 0

    // MARK: 语音输入 / AI 模式模型档位(页面自带界面,见 AIModePageControl.swift)

    /// 面板当前 WebView(没有网页内容时为 nil)。
    public let webHandle = ResultWebViewHandle()
    /// 语音提问状态:🎤 按钮据此显示「正在听」等。
    @Published public private(set) var voiceState: ResultVoiceInput.State = .idle
    /// 语音状态变化(提交时参数里带识别出的问题)。
    public var onVoiceStateChange: ((ResultVoiceInput.State) -> Void)?
    /// 下一次加载这条 AI 模式 URL 时要用的模型档位(只对 URL 完全一致的那次加载生效)。
    public private(set) var aiModeModelRequest: (url: URL, model: AIModeModel)?
    /// 档位切换结果;`outcome.note` 非 nil 时可以显示一行轻提示。
    public var onAIModeModelOutcome: ((AIModeModelPicker.Outcome) -> Void)?

    private var voiceSession: ResultVoiceInput?
    private var voicePending = false

    public init() {
        webHandle.onAttach = { [weak self] webView in
            guard let self, self.voicePending else { return }
            self.voicePending = false
            self.beginVoice(in: webView, loadIfNeeded: false)
        }
        webHandle.onDetach = { [weak self] in
            self?.stopVoiceInput()
        }
    }

    /// 用 AI 模式页面自己的麦克风提问:在看不见的桌面版落地页上点麦克风(见 `VoiceCapturePage`),
    /// 识别出的问题交给调用方去问。
    /// 状态经 `voiceState` / `onVoiceStateChange` 发布;提交后药丸里会显示识别出的问题。
    public func startVoiceInput() {
        stopVoiceInput()
        // 面板是 iPhone UA,手机版 AI 模式页没有麦克风:在看不见的桌面版页面上听,
        // 识别出的问题经 `.submitted` 交给调用方带上下文去问(面板当前页面不动)。
        guard let host = webHandle.webView?.superview ?? Self.visibleHostView() else {
            setVoiceState(.failed(.pageNotReady))
            return
        }
        voiceSession = ResultVoiceInput.startHidden(host: host) { [weak self] state in
            self?.setVoiceState(state)
        }
        setVoiceState(voiceSession?.state ?? .idle)
    }

    /// 当前可见窗口的内容视图(圈选覆盖层 / 编辑器),给看不见的语音页面落脚。
    private static func visibleHostView() -> NSView? {
        if let view = NSApp.keyWindow?.contentView { return view }
        return NSApp.windows.first { $0.isVisible && $0.contentView != nil }?.contentView
    }

    /// 说完了 → 发送(听的时候再按一次空格 / 🎤);还在准备 → 取消。取消请用 `stopVoiceInput`(Esc)。
    public func finishVoiceInput() {
        if voiceState == .listening, let session = voiceSession {
            session.sendNow()
        } else {
            stopVoiceInput()
        }
    }

    /// 结束语音会话(不影响页面里已经开始的提问)。
    public func stopVoiceInput() {
        voicePending = false
        voiceSession?.cancel()
        voiceSession = nil
        if voiceState == .preparing || voiceState == .listening { setVoiceState(.idle) }
    }

    /// 让下一次加载 `url`(AI 模式文字提问)用指定档位。Hydrogen / 默认 = 清掉请求。
    public func requestAIModeModel(_ model: AIModeModel, for url: URL) {
        aiModeModelRequest = AIModeModelPicker.pageName(model) == nil ? nil : (url, model)
    }

    /// ResultWebView 加载 `url` 前调用:取走与它匹配的档位请求(一次性)。
    func takeAIModeModel(for url: URL) -> AIModeModel? {
        guard let request = aiModeModelRequest, request.url == url else { return nil }
        aiModeModelRequest = nil
        return request.model
    }

    private func beginVoice(in webView: WKWebView, loadIfNeeded: Bool) {
        voiceSession = ResultVoiceInput.start(in: webView, loadIfNeeded: loadIfNeeded) { [weak self] state in
            self?.setVoiceState(state)
        }
        setVoiceState(voiceSession?.state ?? .idle)
    }

    private func setVoiceState(_ state: ResultVoiceInput.State) {
        guard voiceState != state else { return }
        voiceState = state
        if case .submitted(let text) = state { query = text }
        onVoiceStateChange?(state)
    }
}

/// ui-style §4.6(v3,2026-07-03):**手机屏幕比例的独立悬浮面板**。
/// 宽 390pt、高 ≈ 宽 × 19.5/9(受屏高约束),默认停靠屏幕右侧垂直居中;
/// 顶部抓手条可拖到任意位置(夹在屏内),右上 × 关闭。
/// 谷歌移动版页面在此宽度渲染最佳;取代 v2 底部三段 detent 上滑面板(全宽利用率低)。
struct ResultSheetView: View {
    @ObservedObject var model: ResultSheetModel
    let reduceEffects: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 搜索框内容 = 可编辑的查询(圈选文字直接进框;图搜时为追加条件)。
    @State private var editText = ""
    @State private var webLoading = true
    /// 面板中心(nil = 默认停靠右侧居中);拖抓手移动后记住位置(本次覆盖层会话内)。
    @State private var panelCenter: CGPoint?
    /// 拖拽起点的面板中心(非 nil = 拖拽进行中,位置更新不加动画、跟手)。
    @State private var dragStartCenter: CGPoint?

    private static let phoneWidth: CGFloat = 390     // 手机逻辑宽度(iPhone 15 同款)
    private static let phoneAspect: CGFloat = 19.5 / 9
    private static let edgeMargin: CGFloat = 24
    private static let clampInset: CGFloat = 8

    // MARK: - 派生状态

    private var isHidden: Bool {
        if case .hidden = model.content { return true }
        return false
    }

    private var webSource: WebSource? {
        switch model.content {
        case .web(let url):
            return .url(url, token: model.loadToken)
        case .lensUpload(let payload):
            return .lensUpload(html: payload.html, baseURL: payload.baseURL, token: payload.attempt)
        default:
            return nil
        }
    }

    private var isLensContent: Bool {
        if case .lensUpload = model.content { return true }
        return false
    }

    private var isOneShotContent: Bool {
        if case .oneShot = model.content { return true }
        return false
    }

    /// 同步进搜索框的查询串:model.query 优先,loading 的乐观预填兜底。
    private var syncedQuery: String? {
        if let q = model.query, !q.isEmpty { return q }
        if case .loading(let q) = model.content { return q }
        return nil
    }

    private var motionReduced: Bool {
        reduceMotion || reduceEffects
    }

    var body: some View {
        GeometryReader { geo in
            let panelSize = Self.panelSize(in: geo.size)
            let center = Self.clamped(currentCenter(in: geo.size, panel: panelSize),
                                      in: geo.size, panel: panelSize)
            let detailCenter = Self.clamped(
                CGPoint(x: center.x + (model.dockTrailing ? -1 : 1) * (panelSize.width + 14),
                        y: center.y),
                in: geo.size, panel: panelSize)
            panel(container: geo.size, size: panelSize)
                .position(center)
                .offset(x: (isHidden && !motionReduced) ? 24 : 0) // 隐藏时轻微右滑 + 淡出
                .opacity(isHidden ? 0 : 1)
                .animation(dragStartCenter != nil ? nil
                           : (motionReduced ? .easeInOut(duration: 0.15)
                                            : .spring(response: 0.4, dampingFraction: 0.85)),
                           value: isHidden)
                .animation(motionReduced ? .easeInOut(duration: 0.15)
                                          : .spring(response: 0.4, dampingFraction: 0.85),
                           value: model.dockTrailing)
                .allowsHitTesting(!isHidden) // 隐藏时绝不挡覆盖层手势
                .disabled(isHidden)          // 并释放键盘焦点,防止盲打进隐形输入框

            // 详情屏:贴主面板靠屏幕中心一侧,随主面板拖动(中心由主面板推导)
            if let detailURL = model.detailURL, !isHidden {
                DetailPanel(url: detailURL,
                            token: model.detailToken,
                            size: panelSize,
                            reduceEffects: reduceEffects,
                            onClose: { model.detailURL = nil },
                            onDismissOverlay: { model.onDismiss?() })
                    .position(detailCenter)
                    .transition(motionReduced
                                ? .opacity
                                : .opacity.combined(with: .move(
                                    edge: model.dockTrailing ? .trailing : .leading)))
            }
        }
        .animation(motionReduced ? .easeInOut(duration: 0.15)
                                 : .spring(response: 0.4, dampingFraction: 0.85),
                   value: model.detailURL)
        .onChange(of: isHidden) { _, hidden in
            if hidden {
                editText = ""
                model.detailURL = nil // 主面板收起,详情屏一并收
            } else {
                editText = syncedQuery ?? ""
            }
        }
        .onChange(of: syncedQuery) { _, q in
            // coordinator 发起新搜索时把查询同步进可编辑框(圈选文字直接进框)
            editText = q ?? ""
        }
        .onChange(of: webSource) { _, source in
            if source != nil { webLoading = true }
        }
    }

    // MARK: - 尺寸/位置(纯函数,便于推理)

    /// 手机比例:宽优先 390,高 = 宽 × 19.5/9,两者都夹进屏内。
    static func panelSize(in container: CGSize) -> CGSize {
        let w = min(phoneWidth, max(300, container.width - 2 * edgeMargin))
        let h = min(w * phoneAspect, max(320, container.height - 2 * edgeMargin))
        return CGSize(width: w, height: h)
    }

    static func clamped(_ center: CGPoint, in container: CGSize, panel: CGSize) -> CGPoint {
        let minX = panel.width / 2 + clampInset
        let maxX = max(minX, container.width - panel.width / 2 - clampInset)
        let minY = panel.height / 2 + clampInset
        let maxY = max(minY, container.height - panel.height / 2 - clampInset)
        return CGPoint(x: min(max(center.x, minX), maxX),
                       y: min(max(center.y, minY), maxY))
    }

    private func currentCenter(in container: CGSize, panel: CGSize) -> CGPoint {
        if let panelCenter { return panelCenter }
        // 默认停靠边由 dockTrailing 决定(自动避开选区一侧)
        let x = model.dockTrailing
            ? container.width - panel.width / 2 - Self.edgeMargin
            : panel.width / 2 + Self.edgeMargin
        return CGPoint(x: x, y: container.height / 2)
    }

    // MARK: - 面板

    private func panel(container: CGSize, size: CGSize) -> some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        return VStack(spacing: 0) {
            dragStrip(container: container, panel: size)
            searchPill
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            contentArea
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(width: size.width, height: size.height)
        .panelGlass(in: shape)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
        .shadow(color: Color.black.opacity(0.25), radius: 24, x: 0, y: 8)
    }

    /// 抓手条:拖动移动面板;右侧 × 关闭。
    /// 拖拽手势只挂在这条上(不挂药丸,避免与 TextField 抢事件)。
    private func dragStrip(container: CGSize, panel: CGSize) -> some View {
        ZStack {
            Capsule()
                .fill(Color.secondary.opacity(0.4))
                .frame(width: 36, height: 5)
            HStack {
                if !isOneShotContent {
                    ConfirmOpenButton(
                        urlProvider: { model.currentPageURL },
                        disabledReason: isLensContent
                            ? L10n.t("result.lens_bound_reason", "Lens 结果与本面板会话绑定,外部浏览器打开会失效")
                            : (model.currentPageURL == nil ? L10n.t("result.page_not_loaded", "页面尚未加载") : nil),
                        onOpened: { model.onDismiss?() }) // 打开即退出覆盖层,浏览器就在眼前
                        .padding(.leading, 10)
                }
                Spacer()
                HStack(spacing: 6) {
                    if let onCollapse = model.onCollapse {
                        Button(action: onCollapse) {
                            Image(systemName: model.dockTrailing
                                  ? "chevron.right.circle.fill" : "chevron.left.circle.fill")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help(L10n.t("result.collapse_help", "收起面板（保留圈选）"))
                        .accessibilityLabel(L10n.t("result.collapse_a11y", "收起面板"))
                    }
                    Button {
                        model.onDismiss?()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(model.dismissAccessibilityLabel ?? L10n.t("common.exit_selection", "退出圈选"))
                    .accessibilityLabel(model.dismissAccessibilityLabel ?? L10n.t("common.exit_selection", "退出圈选"))
                }
                .padding(.trailing, 10)
            }
        }
        .frame(height: 30)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .gesture(moveDrag(container: container, panel: panel))
        .accessibilityHint(L10n.t("result.drag_hint", "拖动可移动面板"))
    }

    /// 拖动坐标系必须用 .global:手势挂在「跟着拖拽移动的视图」上,
    /// .local 的坐标系会随视图一起动,translation 读数与已应用位移互咬 → 抖动。
    /// 位移是增量量,global 与容器 local 同尺度,可直接叠加。
    private func moveDrag(container: CGSize, panel: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .global)
            .onChanged { value in
                if dragStartCenter == nil {
                    dragStartCenter = currentCenter(in: container, panel: panel)
                    model.userMovedPanel = true // 手动拖过 → 本次会话不再自动换边
                }
                guard let start = dragStartCenter else { return }
                let clamped = Self.clamped(
                    CGPoint(x: start.x + value.translation.width,
                            y: start.y + value.translation.height),
                    in: container, panel: panel)
                // 对齐整数点位,避免亚像素渲染的细微闪动
                panelCenter = CGPoint(x: clamped.x.rounded(), y: clamped.y.rounded())
            }
            .onEnded { _ in
                dragStartCenter = nil
            }
    }

    private var searchPill: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)
            if let chip = model.modeChip {
                // prompt 模式 chip(翻译/可视化/编辑/自定义工具):真实查询是 prompt+AI Mode,点 × 退回普通搜索
                HStack(spacing: 4) {
                    Image(systemName: chip.icon)
                        .font(.system(size: 10, weight: .semibold))
                    Text(chip.label)
                        .font(.system(size: 11, weight: .medium))
                    if let clear = model.onClearModeChip {
                        Button(action: clear) {
                            Image(systemName: "xmark")
                                .font(.system(size: 8.5, weight: .bold))
                        }
                        .buttonStyle(.plain)
                        .help(L10n.t("result.clear_mode_chip", "退出当前工具模式"))
                        .accessibilityLabel(L10n.t("result.clear_mode_chip", "退出当前工具模式"))
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .foregroundStyle(Color.white)
                .background(Capsule().fill(Color.accentColor))
                .fixedSize()
            }
            if let thumb = model.queryImage {
                // 图搜查询上下文:圈出的图的缩略图(与文字 query 对等)
                Image(decorative: thumb, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 40, height: 30)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
            }
            // 可编辑的查询框:圈选文字直接进框可改;图搜时为「添加到搜索」追加条件。
            // 不用 @FocusState 自动聚焦:面板出现时不抢覆盖层键盘焦点
            // (图片编辑的指令输入在迷你工具条内联完成,v4)。
            TextField(pillPlaceholder, text: $editText)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .frame(minWidth: 80)
                .onSubmit(submitQuery)
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Capsule().fill(.quaternary))
    }

    /// 占位符按模式:编辑图片 = 指令输入;图搜 = 追加条件;其余 = 搜索。
    private var pillPlaceholder: String {
        if model.modeChip?.mode == .editImage { return L10n.t("common.edit_placeholder", "描述要怎么改这张图…") }
        return model.queryImage != nil ? L10n.t("result.add_to_search", "添加到搜索") : L10n.t("common.search", "搜索")
    }

    private func submitQuery() {
        // 面板隐藏时输入框不得凭空触发搜索重开面板
        guard !isHidden else { editText = ""; return }
        let text = editText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        model.onQuerySubmit?(text)
    }

    // MARK: - 内容区

    @ViewBuilder
    private var contentArea: some View {
        switch model.content {
        case .hidden:
            Color.clear
        case .loading:
            ResultSkeletonView(reduceEffects: reduceEffects)
        case .web, .lensUpload:
            ZStack {
                if let source = webSource {
                    // 风控 403 / 网络失败只对 Lens 链路走恢复路径;普通网页照常
                    ResultWebView(source: source,
                                  isLoading: $webLoading,
                                  sheetModel: model,
                                  onBlocked: isLensContent ? { model.onLensBlocked?($0) } : nil,
                                  onFailure: isLensContent ? { model.onLensFailure?($0) } : nil,
                                  onURLChange: { url in
                                      model.currentPageURL = url
                                      model.onPageURLChanged?(url)
                                  },
                                  onOpenDetail: { url in
                                      model.detailToken += 1
                                      model.detailURL = url
                                  },
                                  onOpenedInBrowser: { model.onDismiss?() })
                }
                if webLoading {
                    // 加载中骨架盖在 WebView 上,didFinish 后 120ms 淡出无缝换入
                    ResultSkeletonView(reduceEffects: reduceEffects)
                        .background(.ultraThinMaterial)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.12), value: webLoading)
        case .oneShot(let card):
            OneShotResultView(content: card, loadToken: model.loadToken)
        case .error(let message, let retry, let login):
            errorCard(message: message, retry: retry, login: login)
        }
    }

    /// 原生错误卡(features §8:绝不把错误串塞进搜索)。
    private func errorCard(message: String, retry: (() -> Void)?, login: (() -> Void)?) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 28))
                .foregroundStyle(Color(nsColor: .systemRed))
            Text(message)
                .font(.system(size: 13))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                if let retry {
                    Button(L10n.t("common.retry", "重试"), action: retry)
                        .buttonStyle(.borderedProminent)
                }
                if let login {
                    Button(L10n.t("result.login_google", "登录 Google"), action: login)
                        .buttonStyle(.bordered)
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.regularMaterial))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
        )
        .padding(16)
    }
}

/// 加载骨架:几条圆角占位条 + 轻微 opacity 脉动(减弱动态 → 静态)。
private struct ResultSkeletonView: View {
    let reduceEffects: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing = false

    private static let rows: [(fraction: CGFloat, height: CGFloat)] = [
        (0.55, 14), (0.92, 12), (0.86, 12), (0.90, 12), (0.62, 12),
    ]

    var body: some View {
        GeometryReader { geo in
            VStack(alignment: .leading, spacing: 12) {
                ForEach(Self.rows.indices, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(.quaternary)
                        .frame(width: geo.size.width * Self.rows[i].fraction,
                               height: Self.rows[i].height)
                }
            }
            .opacity(motionReduced ? 0.55 : (pulsing ? 0.35 : 0.7))
            .onAppear {
                guard !motionReduced else { return }
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                    pulsing = true
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .accessibilityHidden(true)
    }

    private var motionReduced: Bool {
        reduceMotion || reduceEffects
    }
}

private extension View {
    /// 面板底:macOS 26+ 用 Liquid Glass(系统级质感,2026-07-03 用户点名),
    /// 旧系统回退 ultraThinMaterial;两个分支都由调用方再 clipShape。
    @ViewBuilder
    func panelGlass(in shape: some Shape) -> some View {
        if #available(macOS 26.0, *) {
            glassEffect(.regular, in: shape)
        } else {
            background(.ultraThinMaterial)
        }
    }
}
