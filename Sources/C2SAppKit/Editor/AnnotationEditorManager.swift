import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers
import C2SCore

/// F22 编辑器窗口管理(spec S4):每张截图一个文档窗口、可多开。
/// 生命周期与内存纪律:全分辨率解码位图**只在窗口打开期间存在**——
/// 关窗把纯值文档 + 原始编码 Data 存回托盘项(TrayShotItem.EditorState),
/// 释放 EditorModel/CGImage;重开再解码重建(spec S4「重开回到同一文档」)。
@MainActor
final class AnnotationEditorManager: NSObject {

    private let settings: SettingsStore
    private weak var tray: QuickAccessTray?
    private let pinManager: PinManager
    private var windows: [UUID: EditorWindowBox] = [:]
    private var imageTasks: [UUID: Task<Void, Never>] = [:]
    private var preparedImageActions: [UUID: PreparedImageAction] = [:]

    private enum PreparedImageAction {
        case share(anchor: CGRect)
        case pin
    }

    /// item 直接存进 box:脏关窗的「保存」不得回查托盘——编辑期间项可能已被
    /// 移除(拖出/×/自动收起),回查得 nil 会让保存静默失效(2026-07-17 审查)。
    private final class EditorWindowBox {
        let window: NSWindow
        let model: EditorModel
        let item: TrayShotItem
        let search: EditorSearchSession
        let stage: EditorStageController
        let answer: EditorAnswerView
        var zoomWatch: AnyCancellable?
        var keyMonitor: Any?
        init(built: BuiltWindow, model: EditorModel, item: TrayShotItem) {
            window = built.window
            search = built.search
            stage = built.stage
            answer = built.answer
            self.model = model
            self.item = item
        }
    }

    init(settings: SettingsStore, tray: QuickAccessTray, pinManager: PinManager) {
        self.settings = settings
        self.tray = tray
        self.pinManager = pinManager
    }

    // MARK: 打开 / 关闭

    func open(_ item: TrayShotItem) {
        if let box = windows[item.id] {
            box.window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        // 续编回原始底图(Done 后 item.data 已是压平版);首开即当前 data
        let sourceData = item.editorState?.sourceData ?? item.data
        let sourcePointSize = item.editorState?.sourcePointSize ?? item.pointSize
        guard let source = Self.decodeImage(sourceData) else { return }
        let model = EditorModel(source: source,
                                pointSize: sourcePointSize,
                                displayName: item.fileURL?.lastPathComponent
                                    ?? FilenameTemplate.expand(settings.shotFilenameTemplate,
                                                               date: Date()),
                                document: item.editorState?.document,
                                committed: item.editorState?.committedDocument)
        if item.editorState == nil {
            item.editorState = .init(document: model.document,
                                     committedDocument: model.committedSnapshot,
                                     sourceData: sourceData,
                                     sourcePointSize: sourcePointSize)
        }
        tray?.pauseAutoDismiss(for: item.id) // 编辑中项不许被自动收起(spec S4)

        let built = makeWindow(for: model, item: item)
        let window = built.window
        let box = EditorWindowBox(built: built, model: model, item: item)
        box.zoomWatch = model.$zoomPercent.dropFirst().sink { [weak box] percent in
            box?.stage.zoom = percent.map { $0 / 100 }
        }
        windows[item.id] = box
        installKeyMonitor(box: box)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func close(itemID: UUID) {
        guard let box = windows[itemID] else { return }
        box.search.tearDown()
        box.stage.invalidate()
        box.zoomWatch = nil
        imageTasks.removeValue(forKey: itemID)?.cancel()
        preparedImageActions[itemID] = nil
        // 纯值状态回写托盘项;EditorModel(连同 5K 位图)随 box 释放
        box.item.editorState?.document = box.model.document
        box.item.editorState?.committedDocument = box.model.committedSnapshot
        if let monitor = box.keyMonitor { NSEvent.removeMonitor(monitor) }
        box.keyMonitor = nil
        windows[itemID] = nil
        box.window.delegate = nil
        box.window.orderOut(nil)
        tray?.resumeAutoDismiss(for: itemID)
    }

    static func decodeImage(_ data: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    struct BuiltWindow {
        let window: NSWindow
        let stage: EditorStageController
        let search: EditorSearchSession
        let answer: EditorAnswerView
    }

    private func makeWindow(for model: EditorModel, item: TrayShotItem) -> BuiltWindow {
        let built = Self.build(model: model, settings: settings) { search, viewport, tint in
            EditorRootView(
                model: model,
                searchSession: search,
                tools: settings.tools,
                viewport: viewport,
                tint: tint,
                reduceEffects: settings.reduceEffects,
                onDone: { [weak self] in self?.finishDone(itemID: item.id) },
                onSaveAs: { [weak self] in self?.saveAs(itemID: item.id) },
                onCopy: { [weak self] in self?.copyFlattened(itemID: item.id) },
                onShare: { [weak self] anchor in self?.share(itemID: item.id, anchor: anchor) },
                provideDragFileURL: { [weak self] in self?.dragFileURL(itemID: item.id) },
                onPin: { [weak self] in self?.pinCurrent(itemID: item.id) })
        }
        built.search.targetLanguage = { [weak self] in self?.currentTranslationTargetName() ?? "" }
        built.window.title = model.displayName
        built.window.delegate = self
        return built
    }

    /// 窗口 + 舞台 + 搜索,接好线。
    static func build(model: EditorModel, settings: SettingsStore,
                      root: (EditorSearchSession, EditorViewport, EditorTint) -> EditorRootView) -> BuiltWindow {
        let viewport = EditorViewport()
        let tint = EditorTint(picture: model.source)
        let search = EditorSearchSession(model: model)
        let sheet = EditorSheetContentView(session: search, tint: tint)
        let (window, stage) = makeStageWindow(canvas: root(search, viewport, tint), sheet: sheet,
                                              viewport: viewport, model: model)
        stage.reduceEffects = settings.reduceEffects
        stage.view.backdropColor = tint.canvasColor
        sheet.stage = stage
        search.attach(host: stage.view, pageHolder: sheet.pageHolder)
        search.pageSize = { [weak stage] in
            CGSize(width: EditorStage.sheetWidth,
                   height: (stage?.pageHeight ?? HiddenWebContainer.pageSize.height) - EditorSheetContentView.stripHeight)
        }
        search.editModel = { [weak tools = settings.tools] in
            tools?.tool(id: ToolDefinition.builtInImageEditID)?.model ?? .default
        }
        search.onRender = { [weak sheet] fresh in sheet?.render(fresh: fresh) }
        search.onClose = { [weak stage] in stage?.hide() }
        return BuiltWindow(window: window, stage: stage, search: search, answer: sheet.answerView)
    }

    /// 窗口 + 舞台(窗口、画布、结果面板同一条弹簧)。
    static func makeStageWindow(canvas: some View, sheet: NSView, viewport: EditorViewport,
                                model: EditorModel) -> (NSWindow, EditorStageController) {
        let hosting = NSHostingView(rootView: canvas)
        // SwiftUI .toolbar 桥接成真正的 NSToolbar:红绿灯与工具同一行,
        // macOS 26 自动套 Liquid Glass(macOS 14+ API,与部署目标一致)
        hosting.sceneBridgingOptions = [.toolbars]
        // 尺寸由舞台给:不让 SwiftUI 在窗口每次变大小时反推最小 / 理想尺寸
        hosting.sizingOptions = []
        let visible = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let pointSize = CGSize(width: model.document.pixelSize.width / model.pixelsPerPoint,
                               height: model.document.pixelSize.height / model.pixelsPerPoint)
        // 窗口按图开:四周留白 + 底部操作条 + 工具栏
        let width = min(max(pointSize.width + 96, 876), visible.width * 0.92)
        let height = min(max(pointSize.height + 190, 620), visible.height * 0.88)

        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: height),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable,
                                          .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titleVisibility = .hidden
        window.toolbarStyle = .unified
        window.titlebarSeparatorStyle = .none
        window.minSize = CGSize(width: 760, height: 460)
        let view = EditorStageView(canvasHost: hosting, sheetView: EditorSheetView(content: sheet))
        window.contentView = view
        window.center()
        window.isReleasedWhenClosed = false
        let stage = EditorStageController(window: window, view: view, viewport: viewport, pictureSize: pointSize)
        return (window, stage)
    }

    // MARK: 键盘(菜单栏代理无 Edit 菜单,快捷键不会自动路由 → 本地监听)

    private func installKeyMonitor(box: EditorWindowBox) {
        box.keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak box] event in
            var consume = false
            MainActor.assumeIsolated {
                guard let self, let box, event.window === box.window else { return }
                let model = box.model
                // 前向删除/方向键等恒带 .function,不剥掉会让 keyCode 117 成死分支
                let flags = event.modifierFlags
                    .intersection(.deviceIndependentFlagsMask)
                    .subtracting(.function)
                let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
                // 文字编辑态放行一切(输入框自己的 ⌘Z/Delete)
                if model.editingTextID != nil { return }
                // 正文里选中了字 → 拷那几个字;焦点在正文里没选 → 拷整段回答
                if flags == [.command], key == "c", box.window.firstResponder === box.answer.textView, box.search.isOpen {
                    if let selected = box.answer.textView.selectedText {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(selected, forType: .string)
                        consume = true
                        return
                    }
                    if box.search.copyAnswer() { consume = true; return }
                }
                // 面板里的网页聚焦时放行 ⌘C（让用户复制搜索结果里的文字）
                if flags == [.command], key == "c",
                   OverlayWindowController.responderIsInWebView(box.window.firstResponder) {
                    return
                }
                // 提问框在打字时,编辑类按键归输入框:否则在框里按退格会删掉选中的
                // 标注、⌘Z 撤的是画布而不是刚打的字。只在框里确有内容时放行——
                // SwiftUI 会让首个输入框自动聚焦,空框也放行的话,开窗直接 ⌘C
                // 会落进空输入框、图没复制上(同 c32b981 覆盖层 ⌘C 的教训)
                if let field = box.window.firstResponder as? NSTextView, field !== box.answer.textView {
                    if field.hasMarkedText() { return } // 输入法还在选字:Esc / 退格归它
                    let isCopy = flags == [.command] && key == "c"
                    let isTextEdit = (key == "z" && flags.contains(.command))
                        || (flags.isEmpty && [51, 117].contains(event.keyCode))
                    if (isCopy && field.selectedRange().length > 0)
                        || (isTextEdit && !field.string.isEmpty) {
                        return
                    }
                }
                switch (flags, key, event.keyCode) {
                case ([.command], "z", _):
                    model.undo()
                    consume = true
                case ([.command, .shift], "z", _):
                    model.redo()
                    consume = true
                case ([.command], "c", _):
                    self.copyFlattened(itemID: box.item.id)
                    consume = true
                case ([.command], "s", _):
                    self.finishDone(itemID: box.item.id)
                    consume = true
                case ([.command, .shift], "e", _):
                    // 避开全局圈选默认热键 ⌘⇧S（Carbon 全局热键优先级高于窗口监听）
                    self.saveAs(itemID: box.item.id)
                    consume = true
                case ([.command], "=", _), ([.command], "+", _):
                    model.stepZoom(1) // spec S4:⌘+ 放大
                    consume = true
                case ([.command], "-", _):
                    model.stepZoom(-1)
                    consume = true
                case ([.command], "0", _):
                    model.zoomToFit()
                    consume = true
                case ([], _, 51), ([], _, 117): // Delete / 前向删除
                    if model.selectedID != nil {
                        model.removeSelected()
                        consume = true
                    }
                case ([], _, 53): // Esc:取消选中 → 退出改图 / 取消搜索 / 收起面板(不关窗,防误触丢工作)
                    if model.selectedID != nil {
                        model.selectedID = nil
                        consume = true
                    } else {
                        consume = box.search.escape()
                    }
                default:
                    break
                }
            }
            return consume ? nil : event
        }
    }

    // MARK: 交付(spec S4 Done 矩阵)

    /// Done = 压平持久化 + 关窗:落盘开(或已有文件)→ **覆盖同一文件**;
    /// 剪贴板开 → 同步刷新;两开关全关 → 兜底写剪贴板。
    /// 写盘失败 → 原生报错、**不关窗不更新托盘**(绝不让用户误以为已保存)。
    private func finishDone(itemID: UUID) {
        guard let box = windows[itemID], imageTasks[itemID] == nil else { return }
        let model = box.model
        let item = box.item
        model.commitTextEditing()
        let document = model.document
        let source = model.source
        let pointSize = model.flattenedPointSize
        let usePNG = item.ext == "png"
        let existingURL = item.fileURL
        let autoSave = settings.shotAutoSave
        let directory = settings.shotSaveDirectoryURL
        let template = settings.shotFilenameTemplate
        let shouldCopy = settings.shotCopyToClipboard || (existingURL == nil && !autoSave)
        let ext = item.ext
        model.isExporting = true

        let task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let flattened = AnnotationRenderer.flatten(document, source: source),
                  let data = usePNG
                    ? ShotImageEncoder.pngData(flattened, pointSize: pointSize)
                    : ShotImageEncoder.jpegData(flattened, pointSize: pointSize)
            else {
                await self?.finishEditorEncodingFailure(itemID: itemID)
                return
            }

            // PNG 交付时剪贴板直接复用 data，避免同一张 5K 图再编码一遍。
            let clipboardPNG = shouldCopy
                ? (usePNG ? data : ShotImageEncoder.pngData(flattened, pointSize: pointSize)) : nil
            let clipboardTIFF = shouldCopy
                ? ShotImageEncoder.tiffData(flattened, pointSize: pointSize) : nil
            let thumbnail = LensService.downscaled(flattened, maxDimension: 480) ?? flattened

            var fileURL = existingURL
            do {
                if let existingURL {
                    try data.write(to: existingURL, options: .atomic)
                } else if autoSave {
                    fileURL = try ShotPipeline.writeData(data, ext: ext,
                                                         directory: directory,
                                                         template: template)
                }
            } catch {
                await self?.finishEditorExportFailure(error, itemID: itemID,
                                                      directory: existingURL?.deletingLastPathComponent()
                                                        ?? directory)
                return
            }

            guard !Task.isCancelled else { return }
            await self?.finishEditorExport(itemID: itemID, data: data,
                                           clipboardPNG: clipboardPNG,
                                           clipboardTIFF: clipboardTIFF,
                                           thumbnail: thumbnail, pointSize: pointSize,
                                           fileURL: fileURL)
        }
        imageTasks[itemID] = task
    }

    private func finishEditorExport(itemID: UUID, data: Data,
                                    clipboardPNG: Data?, clipboardTIFF: Data?,
                                    thumbnail: CGImage, pointSize: CGSize,
                                    fileURL: URL?) {
        guard let box = windows[itemID] else { return }
        imageTasks[itemID] = nil
        if clipboardPNG != nil || clipboardTIFF != nil {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.declareTypes([.png, .tiff], owner: nil)
            if let clipboardPNG { pasteboard.setData(clipboardPNG, forType: .png) }
            if let clipboardTIFF { pasteboard.setData(clipboardTIFF, forType: .tiff) }
        }
        box.item.fileURL = fileURL
        box.item.updateFlattened(data: data, thumbnail: thumbnail, pointSize: pointSize)
        tray?.refreshLayout()
        box.model.markCommitted()
        box.model.isExporting = false
        Haptics.confirm()
        close(itemID: itemID)
    }

    private func finishEditorEncodingFailure(itemID: UUID) {
        guard let box = windows[itemID] else { return }
        imageTasks[itemID] = nil
        preparedImageActions[itemID] = nil
        box.model.isExporting = false
        ShotPipeline.presentSaveError(ShotPipeline.ShotDeliveryError.encodingFailed,
                                      directory: settings.shotSaveDirectoryURL)
    }

    private func finishEditorExportFailure(_ error: Error, itemID: UUID, directory: URL) {
        guard let box = windows[itemID] else { return }
        imageTasks[itemID] = nil
        preparedImageActions[itemID] = nil
        box.model.isExporting = false
        ShotPipeline.presentSaveError(error, directory: directory)
    }

    private func saveAs(itemID: UUID) {
        guard let box = windows[itemID], imageTasks[itemID] == nil else { return }
        let model = box.model
        let item = box.item
        model.commitTextEditing()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [item.ext == "png" ? .png : .jpeg]
        panel.nameFieldStringValue = model.displayName.isEmpty
            ? FilenameTemplate.expand(settings.shotFilenameTemplate, date: Date())
            : model.displayName
        panel.beginSheetModal(for: box.window) { [weak self] response in
            MainActor.assumeIsolated {
                guard response == .OK, let url = panel.url else { return }
                self?.beginSaveAs(itemID: itemID, url: url)
            }
        }
    }

    private func beginSaveAs(itemID: UUID, url: URL) {
        guard let box = windows[itemID], imageTasks[itemID] == nil else { return }
        box.model.commitTextEditing()
        let document = box.model.document
        let source = box.model.source
        let pointSize = box.model.flattenedPointSize
        let usePNG = box.item.ext == "png"
        box.model.isExporting = true
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let flattened = AnnotationRenderer.flatten(document, source: source),
                  let data = usePNG
                    ? ShotImageEncoder.pngData(flattened, pointSize: pointSize)
                    : ShotImageEncoder.jpegData(flattened, pointSize: pointSize)
            else {
                await self?.finishEditorEncodingFailure(itemID: itemID)
                return
            }
            do {
                try data.write(to: url, options: .atomic)
            } catch {
                await self?.finishEditorExportFailure(error, itemID: itemID,
                                                      directory: url.deletingLastPathComponent())
                return
            }
            guard !Task.isCancelled else { return }
            await self?.finishSaveAs(itemID: itemID)
        }
        imageTasks[itemID] = task
    }

    private func finishSaveAs(itemID: UUID) {
        guard let box = windows[itemID] else { return }
        imageTasks[itemID] = nil
        box.model.isExporting = false
        Haptics.confirm()
    }

    private func copyFlattened(itemID: UUID) {
        guard let box = windows[itemID], imageTasks[itemID] == nil else { return }
        box.model.commitTextEditing()
        let document = box.model.document
        let source = box.model.source
        let pointSize = box.model.flattenedPointSize
        box.model.isExporting = true
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let flattened = AnnotationRenderer.flatten(document, source: source),
                  let png = ShotImageEncoder.pngData(flattened, pointSize: pointSize)
            else {
                await self?.finishEditorEncodingFailure(itemID: itemID)
                return
            }
            let tiff = ShotImageEncoder.tiffData(flattened, pointSize: pointSize)
            guard !Task.isCancelled else { return }
            await self?.finishCopy(itemID: itemID, png: png, tiff: tiff)
        }
        imageTasks[itemID] = task
    }

    private func finishCopy(itemID: UUID, png: Data, tiff: Data?) {
        guard let box = windows[itemID] else { return }
        imageTasks[itemID] = nil
        box.model.isExporting = false
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.declareTypes([.png, .tiff], owner: nil)
        pasteboard.setData(png, forType: .png)
        if let tiff { pasteboard.setData(tiff, forType: .tiff) }
        box.model.copyFeedbackToken &+= 1
        Haptics.confirm()
    }

    /// anchor = 分享按钮的 frame(SwiftUI .global,顶左原点——与 flipped 的
    /// NSHostingView 同一坐标系,直接可用;审查修正:此前锚点算到右上角)。
    private func share(itemID: UUID, anchor: CGRect) {
        prepareFlattenedImage(itemID: itemID, action: .share(anchor: anchor))
    }

    // MARK: F23 钉图

    private func pinCurrent(itemID: UUID) {
        prepareFlattenedImage(itemID: itemID, action: .pin)
    }

    /// 分享、钉图都只需要一张压平图。统一后台渲染，避免每个入口各自在
    /// MainActor 上处理全分辨率画布。(搜索自己压平,见 `EditorSearchSession.upload`。)
    private func prepareFlattenedImage(itemID: UUID, action: PreparedImageAction) {
        guard let box = windows[itemID], imageTasks[itemID] == nil else { return }
        box.model.commitTextEditing()
        let document = box.model.document
        let source = box.model.source
        let pointSize = box.model.flattenedPointSize
        box.model.isExporting = true
        preparedImageActions[itemID] = action
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let flattened = AnnotationRenderer.flatten(document, source: source) else {
                await self?.finishEditorEncodingFailure(itemID: itemID)
                return
            }
            guard !Task.isCancelled else { return }
            await self?.finishPreparedImage(itemID: itemID, image: flattened,
                                            pointSize: pointSize)
        }
        imageTasks[itemID] = task
    }

    private func finishPreparedImage(itemID: UUID, image: CGImage, pointSize: CGSize) {
        guard let box = windows[itemID],
              let action = preparedImageActions.removeValue(forKey: itemID) else { return }
        imageTasks[itemID] = nil
        box.model.isExporting = false
        switch action {
        case .share(let anchor):
            guard let contentView = box.window.contentView else { return }
            let picker = NSSharingServicePicker(
                items: [NSImage(cgImage: image, size: pointSize)])
            let rect = anchor.isEmpty
                ? CGRect(x: contentView.bounds.maxX - 40,
                         y: contentView.bounds.maxY - 36, width: 24, height: 24)
                : anchor
            picker.show(relativeTo: rect, of: contentView, preferredEdge: .minY)
        case .pin:
            pinManager.pin(image: image, pointSize: pointSize,
                           origin: box.item.originGlobal, item: box.item)
        }
    }

    /// F10 语言 UX 同源:目标 = 设置持久值 ∨ 划词首选目标语言。
    private func currentTranslationTargetName() -> String {
        let code = settings.translationTargetCode.isEmpty
            ? SelectionTranslateSettings.shared.targetLanguage
            : settings.translationTargetCode
        return TranslationLanguageOption.option(for: code).displayName
    }

    /// Drag Me:拖起时现场压平写临时文件(spec S4,机制同托盘拖出)。
    private func dragFileURL(itemID: UUID) -> URL? {
        guard let box = windows[itemID] else { return nil }
        box.model.commitTextEditing()
        guard let flattened = box.model.flatten() else { return nil }
        let pointSize = box.model.flattenedPointSize
        guard let data = box.item.ext == "png"
            ? ShotImageEncoder.pngData(flattened, pointSize: pointSize)
            : ShotImageEncoder.jpegData(flattened, pointSize: pointSize) else { return nil }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RinggoDrag", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        return try? ShotPipeline.writeData(data, ext: box.item.ext, directory: dir,
                                           template: settings.shotFilenameTemplate)
    }
}

// MARK: - 关窗(× 脏检查,spec S4:问一次;「不保存」不丢矢量文档——纯值状态存回托盘项)

extension AnnotationEditorManager: NSWindowDelegate {
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let (itemID, box) = windows.first(where: { $0.value.window === sender }) else {
            return true
        }
        box.model.commitTextEditing()
        guard box.model.isDirty else {
            close(itemID: itemID)
            return false // close() 自己收窗
        }
        let alert = NSAlert()
        alert.messageText = L10n.t("editor.close_title", "要保存当前标注吗？")
        alert.informativeText = L10n.t("editor.close_body",
                                       "选择「保存」会立即导出图片；选择「暂不保存」也会保留标注草稿，下次可从预览继续编辑。")
        alert.addButton(withTitle: L10n.t("editor.close_save", "保存"))
        alert.addButton(withTitle: L10n.t("editor.close_discard", "暂不保存"))
        alert.addButton(withTitle: L10n.t("common.cancel", "取消"))
        alert.beginSheetModal(for: sender) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self else { return }
                switch response {
                case .alertFirstButtonReturn:
                    self.finishDone(itemID: itemID) // box.item 直达,不回查托盘
                case .alertSecondButtonReturn:
                    self.close(itemID: itemID) // 文档存回 item.editorState,重开可续
                default:
                    break
                }
            }
        }
        return false
    }
}
