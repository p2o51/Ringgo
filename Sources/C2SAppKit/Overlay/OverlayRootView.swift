import SwiftUI
import C2SCore

/// 覆盖层根视图(ui-style §4.1/4.3):冻结帧背景(显式 `.frame(点尺寸)`,
/// 禁止 `.aspectRatio(.fill)` —— 坐标 P0)+ scrim + 笔刷描边 + 词高亮 +
/// 泪滴手柄 + 可调矩形 + 底部结果面板。
struct OverlayRootView: View {
    let capture: CaptureResult
    @ObservedObject var viewModel: SelectionViewModel
    @ObservedObject var sheetModel: ResultSheetModel
    @ObservedObject var toolbarState: OverlayToolbarState
    @ObservedObject var tools: ToolsStore
    /// TranslationController(macOS 15+,Any 盒装;旧系统 nil)。
    let translationBox: Any?
    /// AppleTranslationBridge(macOS 15+,Any 盒装;供圈选一次性文字翻译挂载 .translationTask)。
    let oneShotAppleBridgeBox: Any?
    let reduceEffects: Bool
    var onAskAboutScreen: (String) -> Void = { _ in }
    var onSubmitScreenEdit: (String) -> Void = { _ in }
    var onAskAboutSelection: (String) -> Void = { _ in }
    var onVoiceInputScreen: () -> Void = {}
    var onVoiceInputSelection: () -> Void = {}
    var onCopyImage: (CGRect) -> Void = { _ in }
    var onPickTranslationTarget: (String) -> Void = { _ in }
    var onSetDefaultTranslationTarget: (String) -> Void = { _ in }
    var onToggleTranslateSelection: () -> Void = {}
    var onToggleVisualizeSelection: () -> Void = {}
    var onTranslateImage: () -> Void = {}
    var onVisualizeImage: () -> Void = {}
    var onSubmitImageEdit: (String) -> Void = { _ in }
    var onCustomTool: (ToolDefinition) -> Void = { _ in }
    /// F24 📸:退出覆盖层并把选区送进截图标注编辑器。
    var onShootSelection: (CGRect) -> Void = { _ in }
    /// 画布右键 = 退出(同 Esc);nil = 设置里关掉了「右键退出」。
    var onRightClickCanvas: (() -> Void)? = nil
    /// 用户开始画布圈选或刚完成选区时退回命令态焦点（确保空格语音 / 1–9 工具键立即可用）。
    var onReturnToCommandFocus: () -> Void = {}

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let coordinateSpaceName = "c2s.overlay"

    var body: some View {
        let size = capture.context.pointSize
        ZStack(alignment: .topLeading) {
            background(size: size)
                // 出现涟漪(F14):以屏幕中心为源,一次 ~1.1s;减弱动态时禁用
                .rippleOnAppear(origin: CGPoint(x: size.width / 2, y: size.height / 2),
                                size: size,
                                enabled: !(reduceMotion || reduceEffects))
            scrim(size: size)
            // 四点渐变微光(F14):独立叶子订阅 brushState,笔刷/悬停移动零根视图重建
            ShimmerHostView(brushState: viewModel.brushState,
                            size: size,
                            reduceEffects: reduceEffects || reduceMotion)
                .frame(width: size.width, height: size.height)
                .allowsHitTesting(false)
            BrushCanvasLayer(brushState: viewModel.brushState, size: size)
                .allowsHitTesting(false)
            HoverHintLayer(hoverState: viewModel.hoverState,
                           motionReduced: reduceMotion || reduceEffects)
                .allowsHitTesting(false)
            WordHighlightLayer(brushState: viewModel.brushState, size: size)
                .allowsHitTesting(false)
            textHandles
                .allowsHitTesting(false)
            rectOverlay(size: size)
                .allowsHitTesting(false)
            WindowHandleHostLayer(handles: viewModel.displayedWindowHandles,
                                  hoverState: viewModel.hoverState,
                                  paused: !isSheetHidden,
                                  motionReduced: reduceMotion || reduceEffects)
                .allowsHitTesting(false)
            interactionLayer(size: size)
            translationLayer
                .frame(width: size.width, height: size.height, alignment: .topLeading)
            miniToolbar(size: size)
            bottomToolbar(size: size)
            sheet
            copyToast(size: size)
                .animation(reduceEffects || reduceMotion
                           ? .easeOut(duration: 0.14)
                           : .spring(response: 0.26, dampingFraction: 0.86),
                           value: toolbarState.toast)
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .coordinateSpace(name: Self.coordinateSpaceName)
        .onChange(of: viewModel.rectSelection) { _, _ in
            toolbarState.imageEditExpanded = false // 换框/调框 = 新意图,编辑输入收起
        }
        .onChange(of: viewModel.miniToolbarKind) { _, newKind in
            if newKind != nil {
                onReturnToCommandFocus()
            }
        }
    }

    private var isSheetHidden: Bool {
        if case .hidden = sheetModel.content { return true }
        return false
    }

    // MARK: - 背景(坐标 P0:像素与词框 1:1 对齐,靠显式点尺寸 frame)

    private func background(size: CGSize) -> some View {
        Image(decorative: capture.image, scale: capture.context.effectiveScaleX)
            .resizable()
            .frame(width: size.width, height: size.height)
    }

    // MARK: - scrim:黑 8% + 边缘极淡径向 vignette(合计 ~12%)

    private func scrim(size: CGSize) -> some View {
        ZStack {
            Color.black.opacity(0.08)
            RadialGradient(colors: [.clear, Color.black.opacity(0.04)],
                           center: .center,
                           startRadius: min(size.width, size.height) * 0.35,
                           endRadius: max(size.width, size.height) * 0.7)
        }
        .frame(width: size.width, height: size.height)
        .allowsHitTesting(false)
    }

    // MARK: - 泪滴手柄:首词左上朝上 / 末词右下朝下(命中检测在 ViewModel)

    @ViewBuilder private var textHandles: some View {
        if let anchors = viewModel.textHandleAnchors {
            ZStack(alignment: .topLeading) {
                TeardropHandle(pointsUp: true, anchor: anchors.start)
                TeardropHandle(pointsUp: false, anchor: anchors.end)
            }
            // 重选文字时手柄滑移到新位置;拖手柄本身时跟手零动画
            .animation((reduceMotion || reduceEffects || viewModel.isDraggingHandle)
                       ? nil
                       : .spring(response: 0.30, dampingFraction: 0.80),
                       value: viewModel.selectionBounds)
            .transition(.opacity)
        }
    }

    // MARK: - 可调矩形(2026-07-03 参照原版裁剪框重设计,ui-style §4.3):
    //          白色圆角四角括号 + 光谱辉光环(品牌时刻)+ 框外加重压暗聚焦

    fileprivate static let spectrum: [Color] = [
        Color(red: 0.259, green: 0.522, blue: 0.957),  // Blue
        Color(red: 0.918, green: 0.263, blue: 0.208),  // Red
        Color(red: 0.984, green: 0.737, blue: 0.020),  // Yellow
        Color(red: 0.204, green: 0.659, blue: 0.325),  // Green
        Color(red: 0.259, green: 0.522, blue: 0.957),  // 回到 Blue,角向渐变闭环
    ]

    @ViewBuilder private func rectOverlay(size: CGSize) -> some View {
        let motionReduced = reduceMotion || reduceEffects
        ZStack(alignment: .topLeading) {
            if let rect = viewModel.rectSelection {
                let bracket = rect.insetBy(dx: -3, dy: -3) // 括号略微外扩,不压住内容
                // 框外压暗(淡入即可,不参与弹入缩放)
                Canvas { context, _ in
                    var dim = Path()
                    dim.addRect(CGRect(origin: .zero, size: size))
                    dim.addRoundedRect(in: rect, cornerSize: CGSize(width: 10, height: 10))
                    context.fill(dim, with: .color(.black.opacity(0.16)), style: FillStyle(eoFill: true))
                }
                .frame(width: size.width, height: size.height)
                .transition(.opacity)

                // 光谱环 + 玻璃括号:生成时从框中心弹入(spring 缩放 + 淡入,原版"形态转化"一拍)
                ZStack(alignment: .topLeading) {
                    spectrumRing(bracket, motionReduced: motionReduced)
                    glassBrackets(bracket)
                }
                .frame(width: size.width, height: size.height, alignment: .topLeading)
                .transition(motionReduced
                            ? .opacity
                            : .asymmetric(
                                insertion: .scale(scale: 1.07,
                                                  anchor: UnitPoint(x: rect.midX / size.width,
                                                                    y: rect.midY / size.height))
                                    .combined(with: .opacity),
                                removal: .opacity))
            }
        }
        // 出现/消失:弹入/淡出(value = 是否有框)
        .animation(motionReduced ? .easeOut(duration: 0.12)
                                 : .spring(response: 0.28, dampingFraction: 0.78),
                   value: viewModel.rectSelection != nil)
        // 重选(轻点别处出新框):旧框滑移变形过去;拖角/拖边调整时跟手零动画
        .animation((motionReduced || viewModel.isResizingRect)
                   ? nil
                   : .spring(response: 0.30, dampingFraction: 0.80),
                   value: viewModel.rectSelection)
    }

    /// 光谱辉光环:30fps 节流 + 紧凑局部 drawingGroup 离屏光栅化(避免每帧全屏重算 blur(14))。
    @ViewBuilder private func spectrumRing(_ bracket: CGRect, motionReduced: Bool) -> some View {
        if motionReduced {
            ringShape(bracket, angle: .zero).opacity(0.5)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { ctx in
                let t = ctx.date.timeIntervalSinceReferenceDate
                ringShape(bracket, angle: .degrees((t * 24).truncatingRemainder(dividingBy: 360)))
                    .opacity(0.45 + 0.10 * sin(t * 1.6))
            }
        }
    }

    private func ringShape(_ bracket: CGRect, angle: Angle) -> some View {
        let pad: CGFloat = 28
        return RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(
                AngularGradient(gradient: Gradient(colors: Self.spectrum),
                                center: .center,
                                angle: angle),
                lineWidth: 10)
            .frame(width: bracket.width + 10, height: bracket.height + 10)
            .blur(radius: 14)
            .frame(width: bracket.width + pad * 2, height: bracket.height + pad * 2)
            .drawingGroup()
            .offset(x: bracket.minX - pad, y: bracket.minY - pad)
    }

    // MARK: - 全屏翻译层(F10;macOS 15+,含不可见 translationTask 宿主)

    private var translationAvailable: Bool {
        if #available(macOS 15.0, *) { return true }
        return false
    }

    @ViewBuilder private var translationLayer: some View {
        if #available(macOS 15.0, *) {
            ZStack(alignment: .topLeading) {
                if let controller = translationBox as? TranslationController {
                    TranslationLayer(controller: controller,
                                     reduceEffects: reduceEffects || reduceMotion)
                }
                if let bridge = oneShotAppleBridgeBox as? AppleTranslationBridge {
                    AppleTranslationHostView(bridge: bridge)
                }
            }
        }
    }

    // MARK: - 选区右下角浮条（迷你工具条 + AI Mode 提问框 + 可选二维码卡片；拖拽中隐藏）

    @ViewBuilder private func miniToolbar(size: CGSize) -> some View {
        if let kind = viewModel.miniToolbarKind, let bounds = viewModel.selectionBounds {
            // F9:图片选区解出二维码时,在工具条与提问框下方叠加结果卡片(纯增量,文字选区无)
            let barcode = (kind == .image) ? viewModel.barcodeResult : nil
            let targetKind: ToolTargetKind = (kind == .text) ? .text : .image
            let pinnedCustom = tools.pinnedCustomTools(for: targetKind)
            let overflowCustom = tools.overflowCustomTools(for: targetKind)
            let orderedTools = tools.tools(for: targetKind)
            let shortcutMap: [String: Int] = Dictionary(
                uniqueKeysWithValues: orderedTools.prefix(9).enumerated().map { ($0.element.id, $0.offset + 1) }
            )
            let showAskBar = !(kind == .image && toolbarState.imageEditExpanded)
            let toolbarSize = SelectionMiniToolbar.estimatedSize(
                for: kind,
                editExpanded: kind == .image && toolbarState.imageEditExpanded,
                pinnedCustomTools: pinnedCustom,
                hasOverflowMenu: !overflowCustom.isEmpty,
                shortcutIndexByToolID: shortcutMap)
            // 摆位按「工具条 + 贴身提问框 + 二维码卡片」整体尺寸算，同时避开已展开的结果面板
            let unitSize = combinedMiniToolbarSize(toolbar: toolbarSize,
                                                   showAskBar: showAskBar,
                                                   barcode: barcode)
            let avoidSheet = occupiedSheetRect(in: size)
            let origin = SelectionMiniToolbar.placement(selection: bounds,
                                                        canvas: size,
                                                        size: unitSize,
                                                        avoidRect: avoidSheet)
            let motionReduced = reduceMotion || reduceEffects

            VStack(alignment: .trailing, spacing: 8) {
                miniToolbarBar(kind: kind, bounds: bounds,
                               pinnedCustom: pinnedCustom, overflowCustom: overflowCustom,
                               shortcutMap: shortcutMap)
                if showAskBar {
                    SelectionAskBar(
                        kind: kind,
                        toolbarState: toolbarState,
                        voiceState: sheetModel.voiceState,
                        reduceEffects: motionReduced,
                        onSubmit: onAskAboutSelection,
                        onVoiceInput: onVoiceInputSelection
                    )
                    .id("ask-\(kind)")
                    .transition(motionReduced
                                ? .opacity
                                : .opacity.combined(with: .scale(scale: 0.96, anchor: .topTrailing)))
                }
                if let barcode {
                    BarcodeResultCard(result: barcode,
                                      reduceEffects: motionReduced,
                                      onOpened: { viewModel.onDismiss() })
                        .transition(motionReduced
                                    ? .opacity
                                    : .opacity.combined(with: .move(edge: .top)))
                }
            }
            .offset(x: origin.x, y: origin.y)
            .animation(motionReduced ? .easeOut(duration: 0.15)
                       : .spring(response: 0.3, dampingFraction: 0.85), value: barcode)
            .animation(motionReduced ? .easeOut(duration: 0.15)
                       : .spring(response: 0.3, dampingFraction: 0.85), value: origin)
        }
    }

    /// 计算已展开的结果面板占据的画布矩形（用于右下角提问框与工具条自动避让）。
    private func occupiedSheetRect(in canvas: CGSize) -> CGRect? {
        guard !isSheetHidden else { return nil }
        let panelSize = ResultSheetView.panelSize(in: canvas)
        let margin: CGFloat = 24
        let x = sheetModel.dockTrailing
            ? canvas.width - panelSize.width - margin
            : margin
        let y = (canvas.height - panelSize.height) / 2
        return CGRect(x: x, y: y, width: panelSize.width, height: panelSize.height)
    }

    /// 迷你工具条本体(text/image 两套按钮集);摆位与二维码卡片的组合由 miniToolbar 统一处理。
    @ViewBuilder private func miniToolbarBar(kind: MiniToolbarKind,
                                             bounds: CGRect,
                                             pinnedCustom: [ToolDefinition],
                                             overflowCustom: [ToolDefinition],
                                             shortcutMap: [String: Int]) -> some View {
        let activeMode = sheetModel.modeChip?.mode
        let showHints = !toolbarState.askFieldFocused
        switch kind {
        case .text:
            SelectionMiniToolbar(
                kind: .text,
                activeMode: activeMode,
                reduceEffects: reduceEffects || reduceMotion,
                onTranslate: { onToggleTranslateSelection() },
                onVisualize: { onToggleVisualizeSelection() },
                pinnedCustomTools: pinnedCustom,
                overflowCustomTools: overflowCustom,
                shortcutIndexByToolID: shortcutMap,
                showShortcutHints: showHints,
                onCustomTool: onCustomTool,
                onShoot: { if let rect = viewModel.shotRect { onShootSelection(rect) } },
                onSwitchToImage: { viewModel.switchSelectionToImage() })
                .id("text-\(Int(bounds.minX))-\(Int(bounds.minY))-\(Int(bounds.width))")
        case .image:
            SelectionMiniToolbar(
                kind: .image,
                activeMode: activeMode,
                reduceEffects: reduceEffects || reduceMotion,
                onTranslate: { onTranslateImage() },
                onVisualize: { onVisualizeImage() },
                editExpanded: $toolbarState.imageEditExpanded,
                onEditSubmit: { onSubmitImageEdit($0) },
                pinnedCustomTools: pinnedCustom,
                overflowCustomTools: overflowCustom,
                shortcutIndexByToolID: shortcutMap,
                showShortcutHints: showHints,
                onCustomTool: onCustomTool,
                onShoot: { if let rect = viewModel.shotRect { onShootSelection(rect) } },
                onSwitchToText: {
                    let outcome = await viewModel.switchSelectionToText()
                    if outcome == .noText { Haptics.align() } // 「没有可选的」轻提示
                    return outcome
                })
                // 展开/收起时宽度动画(摆位随 origin 变化由 miniToolbar 的 origin 动画覆盖;减弱动态直切)
                .animation((reduceMotion || reduceEffects) ? nil
                           : .spring(response: 0.25, dampingFraction: 0.85),
                           value: toolbarState.imageEditExpanded)
                .id("image-\(Int(bounds.minX))-\(Int(bounds.minY))-\(Int(bounds.width))")
        }
    }

    /// 「工具条 + 贴身提问框 + 二维码卡片」组合尺寸。
    private func combinedMiniToolbarSize(toolbar: CGSize,
                                         showAskBar: Bool,
                                         barcode: BarcodeResult?) -> CGSize {
        var width = toolbar.width
        var height = toolbar.height
        if showAskBar {
            width = max(width, SelectionAskBar.width)
            height += 8 + SelectionAskBar.height
        }
        if let barcode {
            let cardHeight = BarcodeResultCard.height(for: barcode)
            width = max(width, BarcodeResultCard.cardWidth)
            height += 8 + cardHeight
        }
        return CGSize(width: width, height: height)
    }


    // MARK: - 底部工具条（仅在未圈选任何内容时显示；一旦开始画选或已选定图/文字即隐藏，由选区右下角提问框接手）

    @ViewBuilder private func bottomToolbar(size: CGSize) -> some View {
        if case .none = viewModel.state {
            BottomToolbar(
                containerWidth: size.width,
                toolbarState: toolbarState,
                languages: toolbarState.languages,
                currentTarget: toolbarState.currentTarget,
                isSessionLanguageOverridden: toolbarState.isSessionOverridden,
                translationAvailable: translationAvailable,
                voiceState: sheetModel.voiceState,
                reduceEffects: reduceEffects || reduceMotion,
                onSubmitQuestion: onAskAboutScreen,
                onSubmitScreenEdit: onSubmitScreenEdit,
                onPickTarget: { onPickTranslationTarget($0.id) },
                onSetDefaultTarget: { onSetDefaultTranslationTarget($0.id) },
                onTranslate: { toggleFullTranslation() },
                onVoiceInput: onVoiceInputScreen)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .padding(.bottom, 48) // 上提(实测 20 太贴底)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }

    /// 顶部轻提示（⌘C 复制确认、语音报错、AI Mode 模型降级提示）。
    @ViewBuilder private func copyToast(size: CGSize) -> some View {
        let motionReduced = reduceMotion || reduceEffects
        if let toast = toolbarState.toast {
            HStack(spacing: 6) {
                Image(systemName: toast.isWarning ? "info.circle.fill" : "checkmark.circle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(toast.isWarning ? Color(nsColor: .systemOrange) : Color.green)
                Text(toast.message)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .toolbarGlass(in: Capsule())
            .overlay(Capsule().strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.16), radius: 8, y: 3)
            .frame(maxWidth: min(size.width - 48, 520))
            .frame(width: size.width, alignment: .center)
            .padding(.top, 28)
            .transition(motionReduced ? .opacity : .opacity.combined(with: .move(edge: .top)))
            .allowsHitTesting(false)
        }
    }

    private func toggleFullTranslation() {
        guard #available(macOS 15.0, *),
              let controller = translationBox as? TranslationController else { return }
        let lines = viewModel.allVisualLines.map { (rect: $0.rect, text: $0.text) }
        controller.toggle(lines: lines, targetCode: toolbarState.currentTarget.id)
    }

    // MARK: - 手势层(可视层全部 allowsHitTesting(false),手势统一从这里进状态机)

    private func interactionLayer(size: CGSize) -> some View {
        Color.clear
            .frame(width: size.width, height: size.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.coordinateSpaceName))
                    .onChanged { value in
                        if toolbarState.askFieldFocused
                            || toolbarState.bottomFieldFocused
                            || toolbarState.fullScreenEditMode {
                            onReturnToCommandFocus()
                        }
                        viewModel.dragChanged(location: value.location, start: value.startLocation)
                    }
                    .onEnded { value in
                        viewModel.dragEnded(location: value.location, start: value.startLocation)
                    }
            )
            .onContinuousHover(coordinateSpace: .named(Self.coordinateSpaceName)) { phase in
                switch phase {
                case .active(let p): viewModel.hoverLocation = p
                case .ended: viewModel.hoverLocation = nil
                }
            }
            // 只接右键的透明层:z 序在工具条/结果面板之下,那些地方的右键归它们自己
            .overlay { if let onRightClickCanvas { RightClickCatcher(action: onRightClickCanvas) } }
    }

    // MARK: - 底部结果面板(hidden 时不拦点击;非 hidden 时其区域手势归面板)

    private var sheet: some View {
        let hidden: Bool = {
            if case .hidden = sheetModel.content { return true }
            return false
        }()
        return ResultSheetView(model: sheetModel, reduceEffects: reduceEffects)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .allowsHitTesting(!hidden)
    }
}

extension OverlayRootView {
    /// 四角括号手柄:粗臂(7pt)+ Liquid Glass 本体(macOS 26+;旧系统回退薄材质),
    /// 外缘一圈 45% 白描边保证任意背景下可读,再垫极轻投影。
    @ViewBuilder func glassBrackets(_ rect: CGRect) -> some View {
        let stroked = StrokedBracketsShape(rect: rect, lineWidth: 7)
        Group {
            if #available(macOS 26.0, *) {
                Color.clear.glassEffect(.regular, in: stroked)
            } else {
                stroked.fill(.ultraThinMaterial)
            }
        }
        .overlay(stroked.stroke(Color.white.opacity(0.45), lineWidth: 0.75))
        .shadow(color: .black.opacity(0.28), radius: 3)
        .allowsHitTesting(false)
    }
}

/// 括号的描边轮廓面(粗臂圆头):把 L 形路径转成可填充/上玻璃的闭合形状。
private struct StrokedBracketsShape: Shape {
    let rect: CGRect
    let lineWidth: CGFloat

    func path(in r: CGRect) -> Path {
        CornerBracketsShape(rect: rect)
            .path(in: r)
            .strokedPath(StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
    }
}

/// F24 v2 窗口角标:右下角单枚「臂-圆角-臂」L 形(与选区四角括号 CornerBracketsShape
/// 同一语汇,用户拍板「抽象一点,像搜索框右下角那个角」)。平时淡淡的(0.55),
/// 悬停 = 提亮 + accent 微光,预告「点下去选整窗」。
private struct WindowCornerGlyph: View {
    let hovered: Bool
    /// 全层共享的动画时间；nil = 减弱动态/静态。
    let time: TimeInterval?
    /// 外接方框边长。v2.3(2026-07-17 用户三轮调参):14/2.5 太细 → 24/12 太粗
    /// → 定格 22/7,分量在、不臃肿;悬停描边系统强调色。
    static let size: CGFloat = 22

    var body: some View {
        // v2.5(用户拍板):与选区四角括号(glassBrackets)完全同款材质——
        // 粗臂轮廓面 + Liquid Glass 本体(macOS 26+;旧系统回退薄材质)+
        // hairline 白描边 + 极轻投影;悬停 = 玻璃上叠强调色。
        // v2.6/v2.7:玻璃后垫「光谱辉光」(F14 语汇,spectrumRing 同款角向流转),
        // 呼吸 = 整枚角标缓慢变大变小 + 辉光同步明暗(锚在右下角,角尖不漂移);
        // 30fps 节流(全窗多枚常驻);减弱动态 → 静态不呼吸。
        glyph(time: time)
    }

    private func glyph(time: TimeInterval?) -> some View {
        let stroked = StrokedCornerShape(lineWidth: 7)
        let glow = StrokedCornerShape(lineWidth: 10)
        // 呼吸:±6%,~3.9s 一循环,与辉光明暗同相;悬停时停呼吸、定格放大(命中稳定)
        let breathe = time.map { 1 + 0.06 * sin($0 * 1.6) } ?? 1
        let glowAngle = Angle.degrees(((time ?? 0) * 30).truncatingRemainder(dividingBy: 360))
        let glowOpacity = time.map { 0.5 + 0.22 * sin($0 * 1.6) } ?? 0.4
        return ZStack {
            glow.fill(AngularGradient(gradient: Gradient(colors: OverlayRootView.spectrum),
                                      center: .center, angle: glowAngle))
                .blur(radius: 6)
                .opacity(glowOpacity)
            Group {
                if #available(macOS 26.0, *) {
                    Color.clear.glassEffect(.regular, in: stroked)
                } else {
                    stroked.fill(.ultraThinMaterial)
                }
            }
            if hovered {
                stroked.fill(Color.accentColor.opacity(0.8))
            }
        }
        .overlay(stroked.stroke(Color.white.opacity(hovered ? 0.7 : 0.45), lineWidth: 0.75))
        .frame(width: Self.size, height: Self.size)
        .shadow(color: hovered ? Color.accentColor.opacity(0.6) : .black.opacity(0.28),
                radius: hovered ? 7 : 3, y: 1)
        .scaleEffect(hovered ? 1.15 : breathe, anchor: .bottomTrailing)
    }
}

/// 角标的描边轮廓面(粗臂圆头):单角 L 形转闭合形状,供玻璃填充(同 StrokedBracketsShape)。
private struct StrokedCornerShape: Shape {
    let lineWidth: CGFloat

    func path(in r: CGRect) -> Path {
        BottomRightCornerShape()
            .path(in: r)
            .strokedPath(StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
    }
}

/// 右下角单角路径:竖臂下行 → 圆角 → 横臂左行(CornerBracketsShape 右下角同款几何)。
private struct BottomRightCornerShape: Shape {
    func path(in rect: CGRect) -> Path {
        let arm = rect.width
        let r = min(8, arm * 0.45)
        var p = Path()
        p.move(to: CGPoint(x: rect.maxX, y: rect.maxY - arm))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        p.addQuadCurve(to: CGPoint(x: rect.maxX - r, y: rect.maxY),
                       control: CGPoint(x: rect.maxX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.maxX - arm, y: rect.maxY))
        return p
    }
}

/// 四角括号(原版裁剪框语汇):每角一条「臂-圆角-臂」的 L 形路径,
/// 臂长/圆角随选框尺寸自适应(小框不塌)。rect 为括号外接矩形(覆盖层坐标)。
private struct CornerBracketsShape: Shape {
    let rect: CGRect

    func path(in _: CGRect) -> Path {
        let arm = min(32, rect.width / 3.2, rect.height / 3.2)
        let r = min(15, arm * 0.55)
        var p = Path()
        // 左上
        p.move(to: CGPoint(x: rect.minX, y: rect.minY + arm))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        p.addQuadCurve(to: CGPoint(x: rect.minX + r, y: rect.minY),
                       control: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.minX + arm, y: rect.minY))
        // 右上
        p.move(to: CGPoint(x: rect.maxX - arm, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        p.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + r),
                       control: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + arm))
        // 右下
        p.move(to: CGPoint(x: rect.maxX, y: rect.maxY - arm))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        p.addQuadCurve(to: CGPoint(x: rect.maxX - r, y: rect.maxY),
                       control: CGPoint(x: rect.maxX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.maxX - arm, y: rect.maxY))
        // 左下
        p.move(to: CGPoint(x: rect.minX + arm, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        p.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - r),
                       control: CGPoint(x: rect.minX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - arm))
        return p
    }
}

/// 泪滴手柄(ui-style §4.3):accent 实心,圆头半径 5、杆宽 2.5、总高 20。
/// anchor = 词角点;朝上时形状在锚点上方(圆头在顶),朝下时在锚点下方(圆头在底)。
private struct TeardropHandle: View {
    let pointsUp: Bool
    let anchor: CGPoint

    private static let width: CGFloat = 10
    private static let height: CGFloat = 20

    var body: some View {
        TeardropShape(pointsUp: pointsUp)
            .fill(Color.accentColor)
            .frame(width: Self.width, height: Self.height)
            .offset(x: anchor.x - Self.width / 2,
                    y: pointsUp ? anchor.y - Self.height : anchor.y)
    }

    private struct TeardropShape: Shape {
        let pointsUp: Bool

        func path(in rect: CGRect) -> Path {
            let headDiameter: CGFloat = 10
            let stemWidth: CGFloat = 2.5
            var p = Path()
            let stem = CGSize(width: stemWidth / 2, height: stemWidth / 2)
            if pointsUp {
                p.addEllipse(in: CGRect(x: rect.midX - headDiameter / 2, y: rect.minY,
                                        width: headDiameter, height: headDiameter))
                p.addRoundedRect(in: CGRect(x: rect.midX - stemWidth / 2, y: rect.minY + headDiameter / 2,
                                            width: stemWidth, height: rect.height - headDiameter / 2),
                                 cornerSize: stem)
            } else {
                p.addRoundedRect(in: CGRect(x: rect.midX - stemWidth / 2, y: rect.minY,
                                            width: stemWidth, height: rect.height - headDiameter / 2),
                                 cornerSize: stem)
                p.addEllipse(in: CGRect(x: rect.midX - headDiameter / 2, y: rect.maxY - headDiameter,
                                        width: headDiameter, height: headDiameter))
            }
            return p
        }
    }
}


/// 翻译层容器(单独视图以 @ObservedObject 观察控制器状态)。
@available(macOS 15.0, *)
private struct TranslationLayer: View {
    @ObservedObject var controller: TranslationController
    let reduceEffects: Bool

    var body: some View {
        ZStack(alignment: .topLeading) {
            TranslationHostView(controller: controller)
            if controller.isActive {
                TranslationOverlayView(controller: controller, reduceEffects: reduceEffects)
            }
        }
    }
}

// MARK: - 热路径叶子隔离层(避免鼠标/笔刷高频事件触发 OverlayRootView 整树重算)

/// 独立观察 brushState.shimmerPhase 的微光宿主。
private struct ShimmerHostView: View {
    @ObservedObject var brushState: BrushOverlayState
    let size: CGSize
    let reduceEffects: Bool

    var body: some View {
        ShimmerLayer(phase: brushState.shimmerPhase, size: size, reduceEffects: reduceEffects)
    }
}

/// 笔刷描边叶子层:二次贝塞尔中点平滑 + 双层柔光(仅在 brushState.points 变更时重绘本 Canvas)。
private struct BrushCanvasLayer: View {
    @ObservedObject var brushState: BrushOverlayState
    let size: CGSize

    var body: some View {
        let points = brushState.points
        Canvas { context, _ in
            guard let tip = points.last else { return }
            if points.count > 1 {
                let path = Self.smoothedPath(points)
                context.stroke(path, with: .color(Color.accentColor.opacity(0.16)),
                               style: StrokeStyle(lineWidth: 16, lineCap: .round, lineJoin: .round))
                context.stroke(path, with: .color(.white.opacity(0.22)),
                               style: StrokeStyle(lineWidth: 10, lineCap: .round, lineJoin: .round))
                context.stroke(path, with: .color(.white),
                               style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round))
            }
            // 笔尖:白点 + accent 光斑(bloom 感)
            context.fill(Path(ellipseIn: CGRect(x: tip.x - 9, y: tip.y - 9, width: 18, height: 18)),
                         with: .color(Color.accentColor.opacity(0.22)))
            context.fill(Path(ellipseIn: CGRect(x: tip.x - 4, y: tip.y - 4, width: 8, height: 8)),
                         with: .color(.white))
        }
        .frame(width: size.width, height: size.height)
    }

    /// 中点二次贝塞尔平滑:比折线 addLines 顺滑得多,快速画圈无尖角折痕。
    private static func smoothedPath(_ points: [CGPoint]) -> Path {
        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: first)
        if points.count == 2 {
            path.addLine(to: points[1])
            return path
        }
        for i in 1..<(points.count - 1) {
            let mid = CGPoint(x: (points[i].x + points[i + 1].x) * 0.5,
                              y: (points[i].y + points[i + 1].y) * 0.5)
            path.addQuadCurve(to: mid, control: points[i])
        }
        if let last = points.last {
            path.addLine(to: last)
        }
        return path
    }
}

/// 悬停预示叶子层:仅在 hoverState.hoveredWord 真正变化时重绘,移动鼠标零根视图开销。
private struct HoverHintLayer: View {
    @ObservedObject var hoverState: HoverOverlayState
    let motionReduced: Bool

    var body: some View {
        if let word = hoverState.hoveredWord {
            let r = word.rect.insetBy(dx: -2, dy: -2)
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(Color.accentColor.opacity(0.14))
                .overlay(
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .strokeBorder(Color.accentColor.opacity(0.30), lineWidth: 1)
                )
                .frame(width: r.width, height: r.height)
                .offset(x: r.minX, y: r.minY)
                .animation(motionReduced ? nil : .easeOut(duration: 0.06), value: word.id)
        }
    }
}

/// 词高亮单一 Canvas 叶子层:零 ForEach 视图 diff、零 120ms 淡入拖尾,笔刷滑过即刻亮起。
private struct WordHighlightLayer: View {
    @ObservedObject var brushState: BrushOverlayState
    let size: CGSize

    var body: some View {
        let words = brushState.highlightedWords
        Canvas { context, _ in
            guard !words.isEmpty else { return }
            let fill = Color.accentColor.opacity(0.35)
            for word in words {
                let r = word.rect.insetBy(dx: -2, dy: -2)
                context.fill(Path(roundedRect: r, cornerRadius: 3, style: .continuous), with: .color(fill))
            }
        }
        .frame(width: size.width, height: size.height)
    }
}

/// F24 v2 窗口角标叶子层:隔离观察 hoverState,并在无角标或结果面板展开时暂停 30fps 呼吸时钟。
private struct WindowHandleHostLayer: View {
    let handles: [WindowCornerHandle]
    @ObservedObject var hoverState: HoverOverlayState
    let paused: Bool
    let motionReduced: Bool

    var body: some View {
        let hovered = hoverState.hoveredWindowHandle
        let hoveredID = hovered?.windowID
        let shouldPause = motionReduced || paused || handles.isEmpty
        if shouldPause {
            content(hovered: hovered, hoveredID: hoveredID, time: nil)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                content(hovered: hovered,
                        hoveredID: hoveredID,
                        time: context.date.timeIntervalSinceReferenceDate)
            }
        }
    }

    private func content(hovered: WindowCornerHandle?, hoveredID: UInt32?, time: TimeInterval?) -> some View {
        ZStack(alignment: .topLeading) {
            if let hovered {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(.white.opacity(0.9), lineWidth: 2)
                    .frame(width: hovered.frame.width, height: hovered.frame.height)
                    .shadow(color: Color.accentColor.opacity(0.35), radius: 14)
                    .offset(x: hovered.frame.minX, y: hovered.frame.minY)
                    .transition(.opacity)
            }
            ForEach(handles, id: \.windowID) { handle in
                WindowCornerGlyph(hovered: handle.windowID == hoveredID, time: time)
                    .offset(x: handle.corner.x - WindowCornerGlyph.size,
                            y: handle.corner.y - WindowCornerGlyph.size)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: time == nil ? 0.12 : 0.18), value: handles.isEmpty)
        .animation(time == nil ? nil : .easeOut(duration: 0.15), value: hoveredID)
    }
}
