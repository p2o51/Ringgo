import SwiftUI
import C2SCore

/// F22 标注编辑器主视图(spec S4,版式对齐 CleanShot、材质走 Ringgo 玻璃语言)。
/// v2(2026-09-29 UI 现代化):
/// - 原生统一工具栏(NSHostingView 场景桥接 .toolbars):红绿灯与工具同一行,
///   去掉旧版「空标题栏 + 工具行 + AI 行」三层叠;macOS 26 自动得到 Liquid Glass。
/// - 颜色/粗细收进一个样式钮(弹出面板),工具栏在窄窗口下也不溢出。
/// - 画布底部三组悬浮玻璃控件:缩放 · 搜索与工具(`EditorSearchBar`) · 导出(拖出/分享/钉图/复制);
///   搜索的结果从图后面出来(`EditorStageController`)。
struct EditorRootView: View {
    @ObservedObject var model: EditorModel
    let searchSession: EditorSearchSession
    let tools: ToolsStore
    let viewport: EditorViewport
    let tint: EditorTint
    let reduceEffects: Bool
    var onDone: () -> Void = {}
    var onSaveAs: () -> Void = {}
    var onCopy: () -> Void = {}
    var onShare: (CGRect) -> Void = { _ in }
    /// Drag Me:拖出前现场压平写临时文件(nil = 压平失败)。
    var provideDragFileURL: () -> URL? = { nil }
    /// F23 钉图:当前画布(含未 Done 标注)钉成置顶浮窗。
    var onPin: () -> Void = {}

    @State private var stylePopoverShown = false
    @State private var copyConfirmed = false
    @State private var copyResetTask: Task<Void, Never>?

    /// 文本编辑态焦点(中途插入的 TextField 不会自动成 first responder,
    /// 不管焦点的话「打字无处可去」,2026-07-17 审查)。
    @FocusState private var textFieldFocused: Bool

    /// 画布留白:底部让出悬浮控件的高度,「适应」时图不被控件压住。
    /// 手势坐标只用 top/leading 换算(见 pixelPoint)。
    private static let canvasInsets = EdgeInsets(top: EditorStage.canvasTop, leading: EditorStage.canvasSide,
                                                 bottom: EditorStage.canvasBottom, trailing: EditorStage.canvasSide)

    var body: some View {
        ZStack(alignment: .bottom) {
            EditorViewportInset(viewport: viewport) { canvasArea }
            floatingControls
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .toolbar { editorToolbar }
        .disabled(model.isExporting)
        .onChange(of: model.editingTextID) { _, editing in
            if editing != nil {
                // 异步一拍等输入框挂进视图树再要焦点(呼出当帧要不到)
                DispatchQueue.main.async { textFieldFocused = true }
            } else {
                textFieldFocused = false
            }
        }
        .onChange(of: model.copyFeedbackToken) { _, _ in
            copyConfirmed = true
            copyResetTask?.cancel()
            copyResetTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_400_000_000)
                guard !Task.isCancelled else { return }
                copyConfirmed = false
            }
        }
        .onDisappear { copyResetTask?.cancel() }
    }

    // MARK: - 工具栏(原生统一工具栏,经 sceneBridgingOptions 桥给 NSWindow)

    @ToolbarContentBuilder
    private var editorToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button { model.undo() } label: {
                Label(L10n.t("editor.undo", "撤销"), systemImage: "arrow.uturn.backward")
            }
            .help(L10n.t("editor.undo", "撤销"))
            .disabled(!model.canUndo)
            Button { model.redo() } label: {
                Label(L10n.t("editor.redo", "重做"), systemImage: "arrow.uturn.forward")
            }
            .help(L10n.t("editor.redo", "重做"))
            .disabled(!model.canRedo)
        }
        ToolbarItem(placement: .principal) {
            toolStrip
        }
        ToolbarItem(placement: .principal) {
            styleButton
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button(L10n.t("editor.save_as", "另存为…")) { onSaveAs() }
                .help(L10n.t("editor.save_as_help", "另存为…（⌘⇧E）"))
            Button(action: onDone) {
                if model.isExporting {
                    ProgressView().controlSize(.small)
                } else {
                    Text(L10n.t("editor.done", "完成")).foregroundStyle(tint.onAccent)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(tint.accent)
            .keyboardShortcut(.defaultAction)
        }
    }

    private var toolStrip: some View {
        HStack(spacing: 1) {
            ForEach(EditorTool.allCases) { tool in
                toolButton(tool)
            }
        }
        .padding(2)
        .modifier(LegacyToolbarGroupBackground())
        // 工具栏会拿第一个钮的说明(「选择」)当整组的:组有自己的名字和说明,每个钮各念各的
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.t("editor.tools.label", "标注工具"))
        .help(L10n.t("editor.tools.label", "标注工具"))
    }

    private func toolButton(_ tool: EditorTool) -> some View {
        let active = model.tool == tool
        return Button {
            model.commitTextEditing()
            model.tool = tool
            if tool != .select { model.selectedID = nil }
        } label: {
            Image(systemName: tool.symbol)
                .font(.system(size: 13, weight: .medium))
                // 部分符号有本地化变体(textformat 在中文下渲染成「格式」两个字),
                // 工具条要的是图形,固定取拉丁变体
                .environment(\.locale, Locale(identifier: "en_US"))
                .frame(width: 30, height: 24)
                .foregroundStyle(active ? AnyShapeStyle(tint.accent) : AnyShapeStyle(.primary))
                .background(active ? tint.accent.opacity(0.18) : .clear,
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(tool.label)
        .accessibilityLabel(tool.label)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    // MARK: 样式钮(颜色 + 粗细,弹出面板)

    private var currentColor: Color {
        Color(red: model.color.red, green: model.color.green, blue: model.color.blue)
    }

    private var styleButton: some View {
        Button {
            stylePopoverShown.toggle()
        } label: {
            ZStack {
                Circle()
                    .fill(currentColor)
                    .frame(width: 18, height: 18)
                    .overlay(Circle().strokeBorder(Color.primary.opacity(0.22), lineWidth: 0.5))
                // 线宽角标:中心白点大小随粗细档变
                Circle()
                    .fill(model.color == .presetWhite ? Color.black.opacity(0.55) : .white.opacity(0.9))
                    .frame(width: CGFloat(3 + model.strokeLevel * 2),
                           height: CGFloat(3 + model.strokeLevel * 2))
            }
            .frame(width: 30, height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L10n.t("editor.style", "颜色与粗细"))
        .accessibilityLabel(L10n.t("editor.style", "颜色与粗细"))
        .popover(isPresented: $stylePopoverShown, arrowEdge: .bottom) {
            EditorStylePalette(model: model, onChange: applyStyleToSelection)
        }
    }

    /// 改色/改粗细即时应用到当前选中对象(CleanShot 手感)。
    /// 文字的可见大小由 shape 内 fontSize 决定 → 粗细档同步改字号(审查修正)。
    private func applyStyleToSelection() {
        guard let id = model.selectedID, var object = model.document.object(id: id) else { return }
        object.color = model.color
        object.lineWidth = model.lineWidthPixels
        if case .text(let s, let origin, _) = object.shape {
            object.shape = .text(s, origin: origin, fontSize: model.fontSizePixels)
        }
        var doc = model.document
        doc.update(object)
        model.apply(doc, actionName: L10n.t("editor.undo.style", "修改样式"))
    }

    // MARK: - 画布

    private var pixelSize: CGSize { model.document.pixelSize }

    /// 视图点 / 图像像素(缩放状态在 model 上:⌘+/-/0 由窗口键盘监听触达)。
    private var zoom: CGFloat {
        ((model.zoomPercent ?? model.fitPercent) / 100) / model.pixelsPerPoint
    }

    private var canvasArea: some View {
        GeometryReader { geo in
            let fit = fitZoomPercent(available: geo.size)
            ScrollView([.horizontal, .vertical]) {
                canvasContent
                    .frame(minWidth: geo.size.width, minHeight: geo.size.height)
            }
            .scrollIndicators(.automatic)
            .modifier(EditorPlainScrollEdge())
            .onAppear { updateFit(fit) }
            .onChange(of: geo.size) { _, newSize in
                updateFit(fitZoomPercent(available: newSize))
            }
        }
    }

    private func updateFit(_ fit: CGFloat) {
        if abs(model.fitPercent - fit) > 0.01 { model.fitPercent = fit }
    }

    private func fitZoomPercent(available: CGSize) -> CGFloat {
        EditorStage.fit(CGSize(width: pixelSize.width / model.pixelsPerPoint,
                               height: pixelSize.height / model.pixelsPerPoint), in: available) * 100
    }

    private var canvasContent: some View {
        let width = pixelSize.width * zoom
        let height = pixelSize.height * zoom
        return ZStack(alignment: .topLeading) {
            annotationCanvas
            cropOverlay
            selectionChrome
            textEditingOverlay
        }
        .frame(width: width, height: height)
        .background(
            Rectangle()
                .fill(Color.black.opacity(0.001)) // 稳定命中区
        )
        // 图片「纸张」:hairline 描边在白底截图上也分得出边界,投影分两层(贴边 + 弥散)
        .overlay(Rectangle().strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
            .allowsHitTesting(false))
        .shadow(color: .black.opacity(0.10), radius: 1.5, y: 1)
        .shadow(color: .black.opacity(0.16), radius: 18, y: 8)
        .background(EditorSearchHalo(session: searchSession, tint: tint, reduceEffects: reduceEffects))
        .padding(Self.canvasInsets)
        .contentShape(Rectangle())
        .gesture(canvasGesture)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    /// 预览 = 导出同一支笔(spec S4 导出保真):标注层经 withCGContext 调
    /// AnnotationRenderer.drawAnnotations,只差一个缩放矩阵。
    /// 底图走 SwiftUI Image(AppKit 缓存纹理)——拖动每帧用 CG 重画 5K 底图
    /// 必掉帧(spec §10「画布渲染按需降采样预览」,审查修正)。
    private var annotationCanvas: some View {
        let renderDoc = renderDocument
        let width = pixelSize.width * zoom
        let height = pixelSize.height * zoom
        return ZStack(alignment: .topLeading) {
            Image(decorative: model.source, scale: 1)
                .resizable()
                .interpolation(.high)
                .frame(width: width, height: height)
            Canvas(rendersAsynchronously: false) { ctx, _ in
                ctx.withCGContext { cg in
                    cg.saveGState()
                    cg.scaleBy(x: zoom, y: zoom)
                    AnnotationRenderer.drawAnnotations(renderDoc, source: model.source, in: cg)
                    cg.restoreGState()
                }
            }
        }
        .allowsHitTesting(false)
    }

    /// 渲染文档 = 文档 + 未落笔草稿;正在文字编辑的对象隐去(输入框顶替显示)。
    private var renderDocument: AnnotationDocument {
        var doc = model.document
        doc.cropRect = nil // 编辑时永远显示全图,裁剪由 cropOverlay 表达
        if let editing = model.editingTextID {
            doc.objects.removeAll { $0.id == editing }
        }
        if let draft = model.draft {
            doc.add(draft)
        }
        return doc
    }

    /// 裁剪表达:框外压暗 + 白框(编辑器内非破坏,导出才真裁,spec S4)。
    @ViewBuilder private var cropOverlay: some View {
        if let crop = model.cropDraft ?? model.document.cropRect {
            let r = CGRect(x: crop.minX * zoom, y: crop.minY * zoom,
                           width: crop.width * zoom, height: crop.height * zoom)
            Canvas { ctx, size in
                var path = Path(CGRect(origin: .zero, size: size))
                path.addRect(r)
                ctx.fill(path, with: .color(.black.opacity(0.42)), style: FillStyle(eoFill: true))
            }
            .allowsHitTesting(false)
            Rectangle()
                .strokeBorder(.white, lineWidth: 1.5)
                .frame(width: r.width, height: r.height)
                .offset(x: r.minX, y: r.minY)
                .allowsHitTesting(false)
        }
    }

    /// 选中描边(accent 虚线外接框)。
    @ViewBuilder private var selectionChrome: some View {
        if let id = model.selectedID, let object = model.document.object(id: id),
           model.editingTextID != id {
            let box = model.document.boundingBox(of: object)
            RoundedRectangle(cornerRadius: 3)
                .strokeBorder(Color.accentColor,
                              style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                .frame(width: max(8, box.width * zoom + 8), height: max(8, box.height * zoom + 8))
                .offset(x: box.minX * zoom - 4, y: box.minY * zoom - 4)
                .allowsHitTesting(false)
        }
    }

    /// 文本编辑态:画布对应位置叠输入框(spec S4:Canvas 只能绘不能编)。
    @ViewBuilder private var textEditingOverlay: some View {
        if let id = model.editingTextID, let object = model.document.object(id: id),
           case .text(_, let origin, let fontSize) = object.shape {
            TextField(L10n.t("editor.text_placeholder", "输入文字…"),
                      text: Binding(get: { model.editingText },
                                    set: { model.editingText = $0 }))
                .textFieldStyle(.plain)
                .font(.system(size: max(9, fontSize * zoom)))
                .foregroundStyle(Color(red: object.color.red, green: object.color.green,
                                       blue: object.color.blue))
                .frame(minWidth: 120, maxWidth: 420)
                .fixedSize()
                .padding(2)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(Color.accentColor.opacity(0.7), lineWidth: 1))
                .offset(x: origin.x * zoom - 4, y: origin.y * zoom - 4)
                .focused($textFieldFocused)
                .onSubmit { model.commitTextEditing() }
                .onExitCommand { model.cancelTextEditing() }
        }
    }

    // MARK: - 画布手势(视图点 → 图像像素;全部工具统一入口)

    @State private var dragStartPixel: CGPoint?
    @State private var moveBaseline: AnnotationDocument?
    @State private var lastMovePixel: CGPoint?

    private var canvasGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                let p = pixelPoint(value.location)
                let start = pixelPoint(value.startLocation)
                handleDragChanged(at: p, start: start)
            }
            .onEnded { value in
                let p = pixelPoint(value.location)
                let start = pixelPoint(value.startLocation)
                handleDragEnded(at: p, start: start)
            }
    }

    /// 画布留白(canvasInsets)内的手势坐标 → 图像像素(钳进图内)。
    private func pixelPoint(_ location: CGPoint) -> CGPoint {
        let x = (location.x - Self.canvasInsets.leading) / zoom
        let y = (location.y - Self.canvasInsets.top) / zoom
        return CGPoint(x: min(max(0, x), pixelSize.width),
                       y: min(max(0, y), pixelSize.height))
    }

    private func handleDragChanged(at p: CGPoint, start: CGPoint) {
        if dragStartPixel == nil {
            dragStartPixel = start
            beginGesture(at: start)
        }
        let movedEnough = hypot(p.x - start.x, p.y - start.y) >= 3 / max(zoom, 0.01)
        switch model.tool {
        case .select:
            guard movedEnough, model.selectedID != nil, moveBaseline != nil else { return }
            let from = lastMovePixel ?? start
            var doc = model.document
            doc.move(id: model.selectedID!, by: CGVector(dx: p.x - from.x, dy: p.y - from.y))
            model.document = doc // 拖动中直改,松手一次性入撤销栈
            lastMovePixel = p
        case .crop:
            guard movedEnough else { return }
            model.cropDraft = normalizedRect(start, p)
        case .rectHollow, .rectFilled, .ellipse, .mosaic, .spotlight:
            guard movedEnough else { return }
            model.draft = AnnotationObject(shape: shapeForRectTool(normalizedRect(start, p)),
                                           color: model.color, lineWidth: model.lineWidthPixels)
        case .line, .arrow:
            guard movedEnough else { return }
            let shape: AnnotationObject.Shape = model.tool == .line
                ? .line(from: start, to: p) : .arrow(from: start, to: p)
            model.draft = AnnotationObject(shape: shape, color: model.color,
                                           lineWidth: model.lineWidthPixels)
        case .pen:
            var points: [CGPoint]
            if case .pen(let existing)? = model.draft?.shape { points = existing } else { points = [start] }
            if let last = points.last, hypot(p.x - last.x, p.y - last.y) < 2 / max(zoom, 0.01) { return }
            points.append(p)
            model.draft = AnnotationObject(shape: .pen(points), color: model.color,
                                           lineWidth: model.lineWidthPixels)
        case .text, .counter:
            break // 点击型工具,松手处理
        }
    }

    private func beginGesture(at start: CGPoint) {
        model.commitTextEditing()
        if model.tool == .select {
            let hit = model.document.hitTest(at: start, tolerance: model.hitTolerance(zoom: zoom))
            if let hit {
                if model.selectedID == hit,
                   let object = model.document.object(id: hit),
                   case .text(let s, _, _) = object.shape {
                    // 点已选中的文字 = 进入编辑(CleanShot 手感)
                    model.beginTextEditing(id: hit, existing: s)
                    return
                }
                model.selectedID = hit
                moveBaseline = model.document
                lastMovePixel = nil
            } else {
                model.selectedID = nil
                moveBaseline = nil
            }
        }
    }

    private func handleDragEnded(at p: CGPoint, start: CGPoint) {
        defer {
            dragStartPixel = nil
            moveBaseline = nil
            lastMovePixel = nil
            model.draft = nil
        }
        let movedEnough = hypot(p.x - start.x, p.y - start.y) >= 3 / max(zoom, 0.01)
        switch model.tool {
        case .select:
            if let base = moveBaseline, movedEnough, model.selectedID != nil {
                model.commitMove(from: base)
            }
        case .crop:
            model.cropDraft = nil
            if movedEnough {
                let rect = normalizedRect(start, p)
                if rect.width >= 8, rect.height >= 8 { model.setCrop(rect) }
            } else {
                model.setCrop(nil) // 轻点 = 清除裁剪
            }
        case .rectHollow, .rectFilled, .ellipse, .mosaic, .spotlight:
            guard movedEnough else { return }
            let rect = normalizedRect(start, p)
            guard rect.width >= 3 || rect.height >= 3 else { return }
            model.addObject(AnnotationObject(shape: shapeForRectTool(rect),
                                             color: model.color,
                                             lineWidth: model.lineWidthPixels))
        case .line, .arrow:
            guard movedEnough else { return }
            let shape: AnnotationObject.Shape = model.tool == .line
                ? .line(from: start, to: p) : .arrow(from: start, to: p)
            model.addObject(AnnotationObject(shape: shape, color: model.color,
                                             lineWidth: model.lineWidthPixels))
        case .pen:
            if case .pen(let points)? = model.draft?.shape, points.count > 1 {
                model.addObject(AnnotationObject(shape: .pen(points), color: model.color,
                                                 lineWidth: model.lineWidthPixels))
            }
        case .counter:
            let object = AnnotationObject(
                shape: .counter(center: p, number: model.document.nextCounterNumber),
                color: model.color, lineWidth: model.lineWidthPixels)
            model.addObject(object)
        case .text:
            // 静默插入(不入撤销栈):提交非空文本时 commitTextEditing 才注册
            // 一条完整「添加标注」——否则 Esc/空文本给撤销链留死步(审查修正)
            let object = AnnotationObject(
                shape: .text("", origin: p, fontSize: model.fontSizePixels),
                color: model.color, lineWidth: model.lineWidthPixels)
            var doc = model.document
            doc.add(object)
            model.document = doc
            model.selectedID = object.id
            model.beginTextEditing(id: object.id, existing: "")
        }
    }

    private func shapeForRectTool(_ rect: CGRect) -> AnnotationObject.Shape {
        switch model.tool {
        case .rectFilled: return .rect(rect, filled: true)
        case .ellipse: return .ellipse(rect)
        case .mosaic: return .mosaic(rect)
        case .spotlight: return .spotlight(rect)
        default: return .rect(rect, filled: false)
        }
    }

    private func normalizedRect(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y),
               width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    // MARK: - 底部悬浮控件(缩放 · 搜索与工具 · 导出)

    private var floatingControls: some View {
        GeometryReader { geo in
            EditorFloatingLayout {
                zoomCapsule
                EditorSearchBar(session: searchSession, tools: tools, tint: tint,
                                width: EditorFloatingLayout.barWidth(in: geo.size.width, zoom: Self.zoomWidth,
                                                                     export: Self.exportWidth),
                                windowWidth: geo.size.width, reduceEffects: reduceEffects)
                exportCapsule
                if model.document.cropRect != nil {
                    Button(L10n.t("editor.crop_reset", "取消裁剪")) { model.setCrop(nil) }
                        .buttonStyle(EditorCapsuleButtonStyle())
                }
            }
        }
    }

    /// 两边胶囊的宽(内容固定;「拖我」随语言变)。
    private static let zoomWidth: CGFloat = 28 * 2 + 46 + 6
    private static let exportWidth: CGFloat = {
        let drag = (L10n.t("editor.drag_me", "拖我") as NSString)
            .size(withAttributes: [.font: NSFont.systemFont(ofSize: 11.5, weight: .medium)]).width
        return ceil(drag) + 12 + 5 + 20 + 6.5 + 28 * 3 + 2 * 4 + 6
    }()

    private var zoomCapsule: some View {
        HStack(spacing: 0) {
            EditorIconButton(systemImage: "minus", label: L10n.t("editor.zoom_out", "缩小")) {
                model.stepZoom(-1)
            }
            Button {
                model.zoomToFit()
            } label: {
                Text(verbatim: "\(Int((model.zoomPercent ?? model.fitPercent).rounded()))%")
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .frame(minWidth: 42, minHeight: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L10n.t("editor.zoom_fit", "适应"))
            EditorIconButton(systemImage: "plus", label: L10n.t("editor.zoom_in", "放大")) {
                model.stepZoom(1)
            }
        }
        .padding(3)
        .editorFloatingGlass()
    }

    private var exportCapsule: some View {
        HStack(spacing: 2) {
            EditorDragMePill(provideFileURL: provideDragFileURL)
            Rectangle()
                .fill(Color.primary.opacity(0.14))
                .frame(width: 0.5, height: 18)
                .padding(.horizontal, 3)
            // 角标顺序对齐 spec S4:📤 分享 · 📌 钉图 · ⧉ 复制
            GeometryReader { geo in
                EditorIconButton(systemImage: "square.and.arrow.up",
                                 label: L10n.t("editor.share", "分享…")) {
                    onShare(geo.frame(in: .global))
                }
            }
            .frame(width: 28, height: 28)
            EditorIconButton(systemImage: "pin", label: L10n.t("editor.pin", "钉在屏幕上"),
                             action: onPin)
            EditorIconButton(systemImage: copyConfirmed ? "checkmark" : "doc.on.doc",
                             label: copyConfirmed ? L10n.t("barcode.copied", "已复制")
                                                  : L10n.t("editor.copy", "复制"),
                             tint: copyConfirmed ? Color.green : nil,
                             action: onCopy)
        }
        .padding(3)
        .editorFloatingGlass()
    }
}

// MARK: - 编辑器零件

/// 样式弹出面板:一行色板 + 一行粗细档。宽度由色板行推出来——写死数字的话
/// 色板加宽/加色就会被面板截断(v2 首版写死 206,实际要 236,右侧色块被切)。
struct EditorStylePalette: View {
    @ObservedObject var model: EditorModel
    var onChange: () -> Void = {}

    static let palette: [AnnotationColor] = [
        .presetRed, .presetYellow, .presetGreen, .presetBlue, .presetBlack, .presetWhite,
    ]
    private static let swatchSize: CGFloat = 22
    /// 色块外圈给选中环留的空隙。
    private static let ringInset: CGFloat = 3
    private static let spacing: CGFloat = 8
    static var contentWidth: CGFloat {
        let cell = swatchSize + ringInset * 2
        let count = CGFloat(palette.count)
        return cell * count + spacing * (count - 1)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: Self.spacing) {
                ForEach(Array(Self.palette.enumerated()), id: \.offset) { _, preset in
                    swatch(preset)
                }
            }
            Divider()
            HStack(spacing: 6) {
                ForEach(0..<3, id: \.self) { level in
                    strokeOption(level)
                }
            }
        }
        .frame(width: Self.contentWidth)
        .padding(14)
    }

    private func swatch(_ preset: AnnotationColor) -> some View {
        let selected = model.color == preset
        return Button {
            model.color = preset
            onChange()
        } label: {
            Circle()
                .fill(Color(red: preset.red, green: preset.green, blue: preset.blue))
                .frame(width: Self.swatchSize, height: Self.swatchSize)
                // 白/黑色块在同色背景上要有边,旧版白边白底直接隐身
                .overlay(Circle().strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.5))
                .padding(Self.ringInset)
                .overlay {
                    Circle()
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                        .opacity(selected ? 1 : 0)
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
    }

    private func strokeOption(_ level: Int) -> some View {
        let selected = model.strokeLevel == level
        return Button {
            model.strokeLevel = level
            onChange()
        } label: {
            Capsule()
                .fill(selected ? Color.accentColor : Color.primary.opacity(0.75))
                .frame(width: 30, height: CGFloat(2 + level * 3))
                .frame(maxWidth: .infinity, minHeight: 30)
                .background(selected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.05),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L10n.t("editor.stroke", "粗细"))
    }
}


/// 工具栏底下由窗口底色统一铺一条:画布只占窗口的一部分,系统的滚动边缘效果会在接缝处断开。
private struct EditorPlainScrollEdge: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.scrollEdgeEffectHidden(true, for: .all).clipped()
        } else {
            content.clipped()
        }
    }
}

/// 画布视口:面板出来时右边 / 下边让出一块。只有这一层跟着每帧更新。
private struct EditorViewportInset<Content: View>: View {
    @ObservedObject var viewport: EditorViewport
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .padding(.trailing, viewport.trailing)
            .padding(.bottom, viewport.bottom)
    }
}

/// 悬浮控件里的圆形图标钮(28pt 命中区,悬停淡底,按下微缩)。
private struct EditorIconButton: View {
    let systemImage: String
    let label: String
    var tint: Color? = nil
    let action: () -> Void

    @State private var hovered = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(.primary))
                .frame(width: 28, height: 28)
                .background(Circle().fill(Color.primary.opacity(hovered && isEnabled ? 0.09 : 0)))
                .contentShape(Circle())
        }
        .buttonStyle(EditorPressStyle())
        .onHover { hovered = $0 }
        .help(label)
        .accessibilityLabel(label)
    }
}

/// 独立小胶囊按钮(「取消裁剪」这类临时出现的动作)。
private struct EditorCapsuleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11.5, weight: .medium))
            .padding(.horizontal, 12)
            .frame(height: 34)
            .editorFloatingGlass()
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// macOS 26 以前工具栏不会给自定义视图套玻璃底,补一层浅底让工具条成组;
/// 26+ 系统自带的 Liquid Glass 胶囊已经成组,不再叠第二层。
private struct LegacyToolbarGroupBackground: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
        } else {
            content.background(Color.primary.opacity(0.06),
                               in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
    }
}

/// 只有这一小块跟着「正在找」重画。
private struct EditorSearchHalo: View {
    @ObservedObject var session: EditorSearchSession
    let tint: EditorTint
    let reduceEffects: Bool

    var body: some View {
        EditorHalo(isOn: session.isBusy, tint: tint, reduceEffects: reduceEffects)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// 「Drag Me」拖出把手(spec S4:机制同托盘拖出——压平写临时文件拖 URL)。
private struct EditorDragMePill: View {
    let provideFileURL: () -> URL?

    var body: some View {
        EditorDragSurface(provideFileURL: provideFileURL) {
            HStack(spacing: 5) {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 10, weight: .semibold))
                Text(L10n.t("editor.drag_me", "拖我"))
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .frame(height: 28)
        }
        .fixedSize()
        .help(L10n.t("editor.drag_me_help", "拖到聊天窗口或文件夹直接发送图片"))
    }
}

/// AppKit 拖出层(SwiftUI .onDrag 拖不出文件;复用 TrayDragNSView)。
private struct EditorDragSurface<Content: View>: NSViewRepresentable {
    let provideFileURL: () -> URL?
    @ViewBuilder let content: () -> Content

    func makeNSView(context: Context) -> NSView {
        let container = TrayDragNSView()
        container.provideFileURL = provideFileURL
        container.interceptsAllHits = true // 胶囊是被动展示,整块归拖拽层
        let hosting = NSHostingView(rootView: content())
        hosting.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: container.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? TrayDragNSView)?.provideFileURL = provideFileURL
    }
}
