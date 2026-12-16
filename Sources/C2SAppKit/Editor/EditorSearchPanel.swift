import AppKit
import SwiftUI
import C2SCore

/// F22/S5 编辑器 AI 一次性动作。
enum EditorAIPrompt {
    case translate
    case visualize
}

/// 编辑器右侧常驻搜索/AI 面板会话控制器（每个编辑器窗口独立一份，关窗即取消）。
///
/// 复用圈选同款 `ResultWebView`（同一 `.default()` 持久 Cookie 与登录态、403 风控恢复流、
/// 首帧撤骨架），并在每次执行动作时把**含最新标注的压平画布**发往 Lens / AI Mode。
@MainActor
final class EditorSearchSession: ObservableObject {
    @Published var isVisible: Bool
    @Published var activeToolID: String?
    @Published var statusBanner: String?
    let sheetModel = ResultSheetModel()
    var onVoiceSubmitted: ((String) -> Void)?

    struct PendingPrompt {
        let query: String
        let pillText: String?
        let chip: QueryModeChip?
        let aiMode: Bool
        let toolID: String?
    }

    private var pendingPrompt: PendingPrompt?
    private var lensAttempt = 0
    private var preparationGeneration = 0
    private var preparationTask: Task<Void, Never>?
    private var bannerTask: Task<Void, Never>?
    private var lastThumbnail: CGImage?
    private var baseLensURL: URL?
    private var lastRequest: (image: CGImage, prompt: PendingPrompt?)?
    private var staleVSRID: String?
    private var sawUploadCommit = false

    init(initiallyVisible: Bool) {
        self.isVisible = initiallyVisible
        sheetModel.onQuerySubmit = { [weak self] text in self?.submitFollowUp(text) }
        sheetModel.onPageURLChanged = { [weak self] url in self?.handlePageURL(url) }
        sheetModel.onLensBlocked = { [weak self] reason in self?.handleBlocked(reason) }
        sheetModel.onLensFailure = { [weak self] reason in self?.handleFailure(reason) }
        sheetModel.onDismiss = { [weak self] in self?.isVisible = false }
        sheetModel.onClearModeChip = { [weak self] in self?.returnToBaseLens() }
        sheetModel.onVoiceStateChange = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed(let failure):
                self.showBanner(failure.message)
            case .submitted(let spoken):
                self.onVoiceSubmitted?(spoken)
            default:
                break
            }
        }
        sheetModel.onAIModeModelOutcome = { [weak self] outcome in
            guard let self, let note = outcome.note else { return }
            self.showBanner(note)
        }
    }

    func toggleVoiceInput() {
        if sheetModel.voiceState == .preparing || sheetModel.voiceState == .listening {
            // 听的时候再按一次 = 说完了,发送(Esc 才是取消)
            sheetModel.finishVoiceInput()
        } else {
            sheetModel.startVoiceInput()
        }
    }

    private func showBanner(_ message: String) {
        bannerTask?.cancel()
        statusBanner = message
        bannerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_200_000_000)
            guard !Task.isCancelled else { return }
            self?.statusBanner = nil
        }
    }

    /// 纯 Lens 识图（无 prompt，查看以图搜图结果）。
    func sendImageSearch(image: CGImage) {
        activeToolID = nil
        startUpload(image: image, prompt: nil)
    }

    /// 带 Prompt 的 AI Mode 动作（翻译 / 可视化 / 编辑 / 自定义图片工具 / 提问）。
    func sendPrompt(image: CGImage,
                    query: String,
                    pillText: String?,
                    chip: QueryModeChip?,
                    aiMode: Bool,
                    toolID: String?) {
        // 真开关：若点击的是当前已激活的工具且已有 baseLensURL，则退回纯 Lens 结果
        if let toolID, activeToolID == toolID, baseLensURL != nil {
            returnToBaseLens()
            return
        }
        activeToolID = toolID
        let prompt = PendingPrompt(query: query, pillText: pillText, chip: chip,
                                   aiMode: aiMode, toolID: toolID)
        startUpload(image: image, prompt: prompt)
    }

    func returnToBaseLens() {
        activeToolID = nil
        pendingPrompt = nil
        if let base = baseLensURL {
            show(.web(base), query: nil, queryImage: lastThumbnail, chip: nil)
        } else {
            clear()
        }
    }

    func clear() {
        cancel()
        activeToolID = nil
        baseLensURL = nil
        lastThumbnail = nil
        lastRequest = nil
        sheetModel.detailURL = nil
        sheetModel.currentPageURL = nil
        show(.hidden, query: nil, queryImage: nil, chip: nil)
    }

    func cancel() {
        preparationGeneration += 1
        preparationTask?.cancel()
        preparationTask = nil
        bannerTask?.cancel()
        bannerTask = nil
        pendingPrompt = nil
        sheetModel.stopVoiceInput()
    }

    private func startUpload(image: CGImage, prompt: PendingPrompt?) {
        staleVSRID = Self.vsrid(of: sheetModel.currentPageURL)
        sawUploadCommit = false
        baseLensURL = nil
        sheetModel.currentPageURL = nil
        sheetModel.detailURL = nil
        pendingPrompt = prompt
        lensAttempt += 1
        let attempt = lensAttempt
        preparationGeneration += 1
        let generation = preparationGeneration
        preparationTask?.cancel()
        lastThumbnail = nil
        show(.loading(query: prompt?.pillText), query: prompt?.pillText,
             queryImage: nil, chip: prompt?.chip)

        preparationTask = Task.detached(priority: .userInitiated) { [weak self] in
            let processed = LensService.downscaled(
                image, maxDimension: LensService.maxImageDimension) ?? image
            let thumbnail = LensService.downscaled(processed, maxDimension: 240)
            do {
                let payload = try LensService().uploadPayload(
                    forPreparedImage: processed, attempt: attempt)
                guard !Task.isCancelled else { return }
                await self?.finishPreparation(payload: payload, processed: processed,
                                              thumbnail: thumbnail, prompt: prompt,
                                              generation: generation)
            } catch {
                guard !Task.isCancelled else { return }
                await self?.failPreparation(error, processed: processed,
                                            prompt: prompt, generation: generation)
            }
        }
    }

    private func finishPreparation(payload: LensUploadPayload,
                                   processed: CGImage,
                                   thumbnail: CGImage?,
                                   prompt: PendingPrompt?,
                                   generation: Int) {
        guard generation == preparationGeneration else { return }
        preparationTask = nil
        lastRequest = (processed, prompt)
        lastThumbnail = thumbnail
        show(.lensUpload(payload), query: prompt?.pillText,
             queryImage: thumbnail, chip: prompt?.chip)
    }

    private func failPreparation(_ error: Error,
                                 processed: CGImage,
                                 prompt: PendingPrompt?,
                                 generation: Int) {
        guard generation == preparationGeneration else { return }
        preparationTask = nil
        pendingPrompt = nil
        lastRequest = (processed, prompt)
        let message = (error as? LocalizedError)?.errorDescription
            ?? L10n.t("error.image_search_failed", "图像搜索失败,请重试。")
        show(.error(message: message, retry: { [weak self] in self?.retry() }, login: nil),
             query: prompt?.pillText, queryImage: lastThumbnail, chip: prompt?.chip)
    }

    private func show(_ content: ResultContent, query: String?, queryImage: CGImage?,
                      chip: QueryModeChip? = nil) {
        sheetModel.loadToken &+= 1
        sheetModel.content = content
        sheetModel.query = query
        sheetModel.queryImage = queryImage
        sheetModel.modeChip = chip
    }

    private func handlePageURL(_ url: URL?) {
        guard let url else { return }
        let vsrid = Self.vsrid(of: url)
        if vsrid == nil {
            sawUploadCommit = true
            return
        }
        if vsrid == staleVSRID { return }
        guard sawUploadCommit || pendingPrompt == nil else { return }
        staleVSRID = nil
        if baseLensURL == nil {
            baseLensURL = url
        }
        guard let pending = pendingPrompt,
              let multisearch = SearchURLBuilder.lensMultisearch(currentResultURL: url,
                                                                 text: pending.query,
                                                                 aiMode: pending.aiMode)
        else { return }
        pendingPrompt = nil
        show(.web(multisearch), query: pending.pillText,
             queryImage: lastThumbnail, chip: pending.chip)
    }

    private func submitFollowUp(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        pendingPrompt = nil
        let targetURL = baseLensURL ?? sheetModel.currentPageURL
        if lastThumbnail != nil,
           let base = targetURL,
           let multisearch = SearchURLBuilder.lensMultisearch(currentResultURL: base,
                                                              text: trimmed,
                                                              aiMode: true) {
            activeToolID = nil
            show(.web(multisearch), query: trimmed, queryImage: lastThumbnail, chip: nil)
            return
        }
        guard let url = SearchURLBuilder.googleSearch(query: trimmed,
                                                      viewport: CGSize(width: 390, height: 760),
                                                      aiMode: true)
        else { return }
        activeToolID = nil
        show(.web(url), query: trimmed, queryImage: nil, chip: nil)
    }

    private func handleBlocked(_ reason: String) {
        show(.error(message: reason,
                    retry: { [weak self] in self?.retry() },
                    login: { [weak self] in
                        guard let self,
                              let url = URL(string: "https://accounts.google.com/ServiceLogin?continue=https%3A%2F%2Fwww.google.com%2F")
                        else { return }
                        self.show(.web(url), query: nil, queryImage: nil)
                    }),
             query: nil, queryImage: lastThumbnail)
    }

    private func handleFailure(_ reason: String) {
        show(.error(message: reason,
                    retry: { [weak self] in self?.retry() },
                    login: nil),
             query: nil, queryImage: lastThumbnail)
    }

    private func retry() {
        guard let (image, prompt) = lastRequest else { return }
        startUpload(image: image, prompt: prompt)
    }

    private static func vsrid(of url: URL?) -> String? {
        guard let url else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "vsrid" })?.value
    }
}

// MARK: - 编辑器右侧停靠搜索/AI 面板视图

/// 编辑器右侧停靠的 Ringgo 搜索/AI 面板（与圈选面板共用同一套搜索/AI 体验与 Cookie）。
struct EditorInspectorPanelView: View {
    @ObservedObject var session: EditorSearchSession
    @ObservedObject var sheetModel: ResultSheetModel
    @ObservedObject var tools: ToolsStore
    let reduceEffects: Bool
    var onSearchImage: () -> Void
    var onRunTool: (ToolDefinition) -> Void
    var onEditImage: (String) -> Void
    var onAsk: (String) -> Void
    var onVoiceInput: () -> Void = {}
    var onCollapse: () -> Void

    @State private var inputText = ""
    @State private var editModeActive = false
    @State private var micHovered = false
    @State private var webLoading = true
    @FocusState private var inputFocused: Bool

    private var isHidden: Bool {
        if case .hidden = sheetModel.content { return true }
        return false
    }

    private var webSource: WebSource? {
        switch sheetModel.content {
        case .web(let url):
            return .url(url, token: sheetModel.loadToken)
        case .lensUpload(let payload):
            return .lensUpload(html: payload.html, baseURL: payload.baseURL, token: payload.attempt)
        default:
            return nil
        }
    }

    private var isLensContent: Bool {
        if case .lensUpload = sheetModel.content { return true }
        return false
    }

    private var imageTools: [ToolDefinition] {
        tools.tools(for: .image)
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            searchPill
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            toolChipsRow
                .padding(.bottom, 8)
            if let banner = session.statusBanner {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(nsColor: .systemOrange))
                    Text(banner)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
                .transition(.opacity)
            }
            Divider()
            contentBody
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(.regularMaterial)
        .onChange(of: webSource) { _, source in
            if source != nil { webLoading = true }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            if sheetModel.detailURL != nil {
                Button {
                    sheetModel.detailURL = nil
                } label: {
                    Label(L10n.t("common.back", "返回"), systemImage: "chevron.left")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.plain)
            } else {
                Label(L10n.t("editor.panel.title", "搜索与工具"), systemImage: "sparkles")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if !isHidden {
                ConfirmOpenButton(
                    urlProvider: { sheetModel.detailURL ?? sheetModel.currentPageURL },
                    disabledReason: isLensContent
                        ? L10n.t("result.lens_bound_reason", "Lens 结果与本面板会话绑定,外部浏览器打开会失效")
                        : ((sheetModel.detailURL ?? sheetModel.currentPageURL) == nil
                           ? L10n.t("result.page_not_loaded", "页面尚未加载") : nil),
                    onOpened: {})
            }

            Button(action: onCollapse) {
                Image(systemName: "sidebar.right")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L10n.t("editor.panel.collapse", "收起搜索面板"))
            .accessibilityLabel(L10n.t("editor.panel.collapse", "收起搜索面板"))
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
    }

    private var searchPill: some View {
        HStack(spacing: 7) {
            Image(systemName: editModeActive ? "wand.and.stars" : "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(editModeActive ? Color.accentColor : .secondary)

            if let chip = sheetModel.modeChip {
                HStack(spacing: 3) {
                    Image(systemName: chip.icon)
                        .font(.system(size: 9.5, weight: .semibold))
                    Text(chip.label)
                        .font(.system(size: 10.5, weight: .medium))
                    Button {
                        editModeActive = false
                        session.returnToBaseLens()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8.5, weight: .bold))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.t("result.clear_mode_chip", "退出当前工具模式"))
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .foregroundStyle(Color.white)
                .background(Capsule().fill(Color.accentColor))
                .fixedSize()
            }

            TextField(editModeActive
                      ? L10n.t("common.edit_placeholder", "描述要怎么改这张图…")
                      : L10n.t("editor.ai.placeholder", "对这张图提问…"),
                      text: $inputText)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($inputFocused)
                .onSubmit(submitInput)

            if ResultVoiceInput.isUIEnabled {
                Button(action: onVoiceInput) {
                    Group {
                        if sheetModel.voiceState == .preparing {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.62)
                        } else {
                            Image(systemName: "mic.fill")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(
                                    sheetModel.voiceState == .listening
                                        ? AnyShapeStyle(Color.red)
                                        : (micHovered ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                                )
                        }
                    }
                    .frame(width: 24, height: 24)
                    .background(
                        Circle().fill(
                            sheetModel.voiceState == .listening
                                ? Color.red.opacity(0.16)
                                : Color.primary.opacity(micHovered ? 0.09 : 0)
                        )
                    )
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .onHover { micHovered = $0 }
                .help(voiceHelp)
                .accessibilityLabel(voiceHelp)
            }

            let canSend = !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            Button(action: submitInput) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(canSend ? Color.white : Color.secondary)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(canSend ? Color.accentColor : Color.primary.opacity(0.08)))
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
            .help(L10n.t("editor.ai.send", "发送"))
            .accessibilityLabel(L10n.t("editor.ai.send", "发送"))
        }
        .padding(.horizontal, 11)
        .frame(height: 36)
        .background(Capsule().fill(.quaternary))
    }

    private var toolChipsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                toolChip(
                    icon: "viewfinder",
                    title: L10n.t("editor.panel.visual_search", "识图"),
                    active: !isHidden && session.activeToolID == nil && sheetModel.modeChip == nil && !editModeActive
                ) {
                    editModeActive = false
                    onSearchImage()
                }

                ForEach(imageTools) { tool in
                    let isEdit = tool.id == ToolDefinition.builtInImageEditID
                    let isActive = isEdit ? (editModeActive || session.activeToolID == tool.id)
                                          : (session.activeToolID == tool.id)
                    toolChip(icon: tool.icon, title: tool.name, active: isActive) {
                        if isEdit {
                            editModeActive.toggle()
                            if editModeActive {
                                DispatchQueue.main.async { inputFocused = true }
                            }
                        } else {
                            editModeActive = false
                            onRunTool(tool)
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
        }
    }

    private func toolChip(icon: String, title: String, active: Bool, action: @escaping () -> Void) -> some View {
        EditorToolChipButton(icon: icon, title: title, active: active, action: action)
    }

    private var voiceHelp: String {
        switch sheetModel.voiceState {
        case .preparing:
            return L10n.t("voice.preparing_help", "正在打开语音输入（点按取消）")
        case .listening:
            return L10n.t("voice.listening_help", "正在收音（点按停止）")
        default:
            return L10n.t("voice.ask_help", "语音提问（AI Mode）")
        }
    }

    private func submitInput() {
        let trimmed = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        inputText = ""
        if editModeActive {
            editModeActive = false
            onEditImage(trimmed)
        } else {
            onAsk(trimmed)
        }
    }

    @ViewBuilder
    private var contentBody: some View {
        if let detailURL = sheetModel.detailURL {
            DetailPanel(
                url: detailURL,
                token: sheetModel.detailToken,
                size: CGSize(width: 390, height: 600),
                reduceEffects: reduceEffects,
                onClose: { sheetModel.detailURL = nil },
                onDismissOverlay: {}
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            switch sheetModel.content {
            case .hidden:
                idlePlaceholder
            case .loading:
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .web, .lensUpload:
                ZStack {
                    if let source = webSource {
                        ResultWebView(
                            source: source,
                            isLoading: $webLoading,
                            sheetModel: sheetModel,
                            onBlocked: isLensContent ? { sheetModel.onLensBlocked?($0) } : nil,
                            onFailure: isLensContent ? { sheetModel.onLensFailure?($0) } : nil,
                            onURLChange: { url in
                                sheetModel.currentPageURL = url
                                sheetModel.onPageURLChanged?(url)
                            },
                            onOpenDetail: { url in
                                sheetModel.detailToken += 1
                                sheetModel.detailURL = url
                            },
                            onOpenedInBrowser: {}
                        )
                    }
                    if webLoading {
                        ProgressView()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(.ultraThinMaterial)
                            .transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: 0.12), value: webLoading)
            case .oneShot(let card):
                OneShotResultView(content: card, loadToken: sheetModel.loadToken)
            case .error(let message, let retry, let login):
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 26))
                        .foregroundStyle(Color(nsColor: .systemRed))
                    Text(message)
                        .font(.system(size: 13))
                        .multilineTextAlignment(.center)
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
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var idlePlaceholder: some View {
        VStack(spacing: 12) {
            Image(systemName: "sparkles.rectangle.stack")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.secondary)
            Text(L10n.t("editor.panel.idle_title", "搜图、翻译或直接提问"))
                .font(.system(size: 13, weight: .medium))
            Text(L10n.t("editor.panel.idle_caption",
                        "点上方工具或直接输入问题，标注内容会一并发送；操作前不会上传图片。"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button(L10n.t("editor.panel.start_visual_search", "开始识图")) {
                onSearchImage()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .padding(.top, 4)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct EditorToolChipButton: View {
    let icon: String
    let title: String
    let active: Bool
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: active ? .semibold : .medium))
                Text(title)
                    .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .foregroundStyle(active ? AnyShapeStyle(Color.white) : AnyShapeStyle(.primary))
            .background(
                Capsule().fill(
                    active ? Color.accentColor
                           : Color.primary.opacity(hovered ? 0.13 : 0.07)
                )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}
