import SwiftUI
import C2SCore

/// 选区迷你工具条(features/ui-style:选中文字/图片后出现在选区尾部附近)。
/// 无输入框——搜索编辑在结果面板里;这里只有动作按钮:
/// .text → [翻译][可视化][置顶自定义…][⋯][截图], .image → [翻译][可视化][编辑][置顶自定义…][⋯][截图](复制统一走 ⌘C)。
/// 视觉:横排胶囊 + Liquid Glass 背板 + hairline 描边 + 轻投影;中性色,不用光谱色。
/// 摆位:调用方用 `estimatedSize(for:)` + `placement(selection:canvas:size:)` 计算
/// top-left origin(覆盖层点坐标,左上原点)后直接放置;出现动画在组件内部。
/// 触觉(Haptics.confirm)由调用方在回调里做,组件只回调。
struct SelectionMiniToolbar: View {
    let kind: MiniToolbarKind
    /// 当前 prompt 模式(= 面板 chip 的模式):对应按钮高亮(再点退出/恢复原搜索)。
    /// v3 起两键并存,整胶囊 accent 高亮会指代不明 → 改为按钮级 accent 前景高亮。
    var activeMode: QueryPromptMode?
    let reduceEffects: Bool
    /// nil = 不显示对应按钮。
    var onTranslate: (() -> Void)?
    var onVisualize: (() -> Void)?
    /// 图片选区「编辑」内联输入的展开状态。容器持有(参与尺寸估算与摆位):
    /// 点「编辑」→ 按钮旁展开指令输入框(自动聚焦),回车才发起编辑(v4,2026-07-03)。
    var editExpanded: Binding<Bool> = .constant(false)
    /// 编辑指令提交(nano banana);nil = 不显示编辑按钮。
    var onEditSubmit: ((String) -> Void)?

    /// 用户自定义工具：前 2 个置顶展示在工具条上，其余收进「⋯」菜单。
    var pinnedCustomTools: [ToolDefinition] = []
    var overflowCustomTools: [ToolDefinition] = []
    /// 工具 ID → 1–9 数字快捷键编号（与「设置 › 工具」顺序严格一致）。
    var shortcutIndexByToolID: [String: Int] = [:]
    /// 是否处于命令态（在贴身提问框打字时柔化键帽提示，避免误导）。
    var showShortcutHints: Bool = true
    var onCustomTool: ((ToolDefinition) -> Void)?

    /// F24 📸:退出覆盖层并把选区送进截图标注编辑器（带右侧搜索/AI 面板）。nil = 不显示。
    var onShoot: (() -> Void)?

    /// 「改选」chip(独立小胶囊,与动作胶囊隔开——语义是切换选区类型,不是操作):
    /// .text → 「改选图片」(图上文字被误选时改回框选);nil = 不显示。
    var onSwitchToImage: (() -> Void)?
    /// .image → 「改选文字」(async:框内无已知词时会裁剪选区补刀 OCR)。
    /// .noText = 确实没有文字,chip 原地摇头 + 浮出「未识别到文字」说明
    /// (选区不动);.superseded = 结果作废,完全静默。nil = 不显示。
    var onSwitchToText: (() async -> TextSwitchOutcome)?

    /// 指令草稿(提交后保留,再次展开可微调重发)。
    @State private var editText = ""
    @FocusState private var editFieldFocused: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// onAppear 驱动一次的入场标记(scale 0.92→1 + 淡入;减弱动态 → 纯淡入)。
    @State private var appeared = false
    /// 摇头动画相位(+1 = 三个来回;整数静止位无位移)。
    @State private var shakePhase: CGFloat = 0
    /// 「未识别到文字」浮出说明(1.6s 后自动隐去)。
    @State private var noTextCaptionVisible = false
    @State private var captionTask: Task<Void, Never>?
    /// 「改选文字」进行中(补刀 OCR 在飞):图标位转圈,防重复点击。
    @State private var switchingToText = false
    /// 在飞的切换任务:用户转去编辑/翻译/可视化(意图已变)或工具条卸载时取消,
    /// 晚到的结果经 VM 的 Task.isCancelled 检查静默作废。
    @State private var switchTask: Task<Void, Never>?

    // MARK: - 尺寸常量(estimatedSize 与 body 共用,保持一致)

    private enum Metrics {
        static let height: CGFloat = 36
        static let paddingH: CGFloat = 12        // 胶囊内容水平内边距
        static let buttonPaddingH: CGFloat = 10  // 单按钮左右内边距
        static let iconTextSpacing: CGFloat = 5
        static let fontSize: CGFloat = 12
        static let hairline: CGFloat = 0.5
        static let gap: CGFloat = 10             // 工具条与选区的间隙
        static let screenMargin: CGFloat = 8     // 屏幕边缘留白
        /// SF 图标估算宽(12pt medium 符号 ~14pt,留 1pt 余量)。
        static let iconWidth: CGFloat = 15
        /// 数字快捷键微键帽宽（4pt 间距 + 16pt 键帽）。
        static let shortcutBadgeWidth: CGFloat = 20
        /// 编辑内联输入框宽 / 提交按钮区宽(图标 16 + 左右 padding)。
        static let editFieldWidth: CGFloat = 210
        static let editSubmitWidth: CGFloat = 26
        static let editFieldLeadingGap: CGFloat = 8
        /// 「改选」chip 与动作胶囊的间隔(独立胶囊,视觉隔开)。
        static let switchChipGap: CGFloat = 8
    }

    /// 按钮/chip 标题按**当前语言实测**(F19 之前按两个汉字硬编码,英文
    /// "Translate/Capture" 实渲染超估算 20-30pt,右贴屏缘时最尾的 📸 会被
    /// 挤出屏点不到)。会话内标题不变,static let 缓存一次。
    private static func textWidth(_ text: String) -> CGFloat {
        let font = NSFont.systemFont(ofSize: Metrics.fontSize, weight: .medium)
        return ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }
    private static func buttonWidth(_ title: String, hasShortcut: Bool = false) -> CGFloat {
        Metrics.iconWidth + Metrics.iconTextSpacing + textWidth(title)
            + (hasShortcut ? Metrics.shortcutBadgeWidth : 0)
            + Metrics.buttonPaddingH * 2
    }
    private static let translateButtonWidth = buttonWidth(L10n.t("common.translate", "翻译"), hasShortcut: true)
    private static let visualizeButtonWidth = buttonWidth(L10n.t("common.visualize", "可视化"), hasShortcut: true)
    private static let editButtonWidth = buttonWidth(L10n.t("common.edit", "编辑"), hasShortcut: true)
    private static let editExpandedButtonWidth = buttonWidth(L10n.t("common.edit", "编辑"), hasShortcut: false)
    private static let shootButtonWidth = buttonWidth(L10n.t("minitoolbar.shoot", "截图"), hasShortcut: false)
    private static let switchToImageChipWidth = Metrics.iconWidth + Metrics.iconTextSpacing
        + textWidth(L10n.t("minitoolbar.switch_to_image", "改选图片"))
        + Metrics.paddingH * 2 + Metrics.switchChipGap
    private static let switchToTextChipWidth = Metrics.iconWidth + Metrics.iconTextSpacing
        + textWidth(L10n.t("minitoolbar.switch_to_text", "改选文字"))
        + Metrics.paddingH * 2 + Metrics.switchChipGap

    private var motionReduced: Bool { reduceEffects || reduceMotion }

    // MARK: - Body

    var body: some View {
        // 「改选」chip(独立小胶囊)在前 + 动作胶囊在后;整体一起入场。
        // placement 右对齐选区右缘 → 动作胶囊位置与无 chip 时基本一致,chip 向左伸出。
        HStack(alignment: .center, spacing: Metrics.switchChipGap) {
            switchChip
            actionCapsule
        }
        .scaleEffect(motionReduced || appeared ? 1 : 0.92)
        .opacity(appeared ? 1 : 0)
        .onAppear {
            let animation: Animation = motionReduced
                ? .easeOut(duration: 0.15)
                : .spring(response: 0.25, dampingFraction: 0.8)
            withAnimation(animation) { appeared = true }
        }
        .onDisappear {
            switchTask?.cancel()
            captionTask?.cancel()
        }
        // 展开编辑 = 意图转向图片编辑:取消在飞的「改选文字」,并收掉可能
        // 残留的失败气泡(chip 隐藏期间它无处渲染,重挂载时会凭空闪现)
        .onChange(of: editExpanded.wrappedValue) { _, expanded in
            guard expanded else { return }
            switchTask?.cancel()
            captionTask?.cancel()
            noTextCaptionVisible = false
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.t("minitoolbar.a11y", "选区工具条"))
    }

    private struct TextBarItem: Identifiable {
        let id: String
        let icon: String
        let title: String
        let shortcut: Int?
        let highlighted: Bool
        let action: () -> Void
    }

    private var visiblePinnedTools: [ToolDefinition] {
        Array(pinnedCustomTools.prefix(2))
    }

    private var menuOverflowTools: [ToolDefinition] {
        Array(pinnedCustomTools.dropFirst(2)) + overflowCustomTools
    }

    /// 文字工具条按钮按「设置 › 工具」与 1–9 快捷键顺序升序排列，保证键帽从左到右单调递增（如 1 翻译、2 解释、3 总结、5 可视化）。
    private var orderedTextBarItems: [TextBarItem] {
        var items: [TextBarItem] = []
        if let onTranslate {
            let id = ToolDefinition.builtInTextTranslateID
            items.append(TextBarItem(id: id,
                                     icon: "translate",
                                     title: L10n.t("common.translate", "翻译"),
                                     shortcut: shortcutIndexByToolID[id],
                                     highlighted: activeMode == .translate,
                                     action: onTranslate))
        }
        if let onVisualize {
            let id = ToolDefinition.builtInTextVisualizeID
            items.append(TextBarItem(id: id,
                                     icon: "chart.bar.xaxis",
                                     title: L10n.t("common.visualize", "可视化"),
                                     shortcut: shortcutIndexByToolID[id],
                                     highlighted: activeMode == .visualize,
                                     action: onVisualize))
        }
        if let onCustomTool {
            for tool in visiblePinnedTools {
                items.append(TextBarItem(id: tool.id,
                                         icon: tool.icon,
                                         title: tool.name,
                                         shortcut: shortcutIndexByToolID[tool.id],
                                         highlighted: activeMode == .custom(tool.id),
                                         action: { onCustomTool(tool) }))
            }
        }
        return items.sorted { lhs, rhs in
            (lhs.shortcut ?? Int.max) < (rhs.shortcut ?? Int.max)
        }
    }

    private var actionCapsule: some View {
        // v4:严格分文字工具与图片工具；支持用户自定义 Prompt 芯片与「⋯」溢出菜单；复制统一走 ⌘C
        HStack(spacing: 0) {
            switch kind {
            case .text:
                let textItems = orderedTextBarItems
                ForEach(Array(textItems.enumerated()), id: \.element.id) { index, item in
                    if index > 0 { divider }
                    toolbarButton(icon: item.icon,
                                  title: item.title,
                                  shortcutNumber: item.shortcut,
                                  action: item.action,
                                  highlighted: item.highlighted)
                }
                if let onCustomTool, !menuOverflowTools.isEmpty {
                    if !textItems.isEmpty { divider }
                    overflowToolsMenu(tools: menuOverflowTools, onPick: onCustomTool)
                }
                if onShoot != nil {
                    if !textItems.isEmpty || (onCustomTool != nil && !menuOverflowTools.isEmpty) { divider }
                    toolbarButton(icon: "camera", title: L10n.t("minitoolbar.shoot", "截图"),
                                  help: L10n.t("minitoolbar.shoot_help", "在标注编辑器中打开"),
                                  action: onShoot!)
                }
            case .image:
                if editExpanded.wrappedValue, onEditSubmit != nil {
                    // 编辑输入态:[编辑(高亮,点击收起)][指令输入][↑ 提交]
                    toolbarButton(icon: "wand.and.stars", title: L10n.t("common.edit", "编辑"),
                                  action: { editExpanded.wrappedValue = false },
                                  highlighted: true)
                    divider
                    editField
                } else {
                    // 图片动作 = 用户意图明确留在图片:顶掉在飞的「改选文字」,
                    // 防补刀晚到把工具条翻成文字面、清掉 Lens 挂起/编辑草稿
                    if let onTranslate {
                        toolbarButton(icon: "translate", title: L10n.t("common.translate", "翻译"),
                                      shortcutNumber: shortcutIndexByToolID[ToolDefinition.builtInImageTranslateID],
                                      action: supersedingSwitch(onTranslate),
                                      highlighted: activeMode == .translate)
                    }
                    if onTranslate != nil, onVisualize != nil { divider }
                    if let onVisualize {
                        toolbarButton(icon: "chart.bar.xaxis", title: L10n.t("common.visualize", "可视化"),
                                      shortcutNumber: shortcutIndexByToolID[ToolDefinition.builtInImageVisualizeID],
                                      action: supersedingSwitch(onVisualize),
                                      highlighted: activeMode == .visualize)
                    }
                    if onVisualize != nil, onEditSubmit != nil { divider }
                    if onEditSubmit != nil {
                        toolbarButton(icon: "wand.and.stars", title: L10n.t("common.edit", "编辑"),
                                      shortcutNumber: shortcutIndexByToolID[ToolDefinition.builtInImageEditID],
                                      action: supersedingSwitch { editExpanded.wrappedValue = true },
                                      highlighted: activeMode == .editImage)
                    }
                    if let onCustomTool {
                        ForEach(visiblePinnedTools) { tool in
                            divider
                            toolbarButton(icon: tool.icon, title: tool.name,
                                          shortcutNumber: shortcutIndexByToolID[tool.id],
                                          action: supersedingSwitch { onCustomTool(tool) },
                                          highlighted: activeMode == .custom(tool.id))
                        }
                        if !menuOverflowTools.isEmpty {
                            divider
                            overflowToolsMenu(tools: menuOverflowTools,
                                              onPick: { tool in supersedingSwitch { onCustomTool(tool) }() })
                        }
                    }
                    if onShoot != nil { divider }
                    if let onShoot {
                        toolbarButton(icon: "camera", title: L10n.t("minitoolbar.shoot", "截图"),
                                      help: L10n.t("minitoolbar.shoot_help", "在标注编辑器中打开"),
                                      action: onShoot)
                    }
                }
            }
        }
        .padding(.horizontal, Metrics.paddingH)
        .frame(height: Metrics.height)
        // v3:两键并存,整胶囊 accent 实底(v2 单键开关语义)已不可用 ——
        // 高亮改为按钮级 accent 前景(玻璃胶囊常驻;胶囊内塞小胶囊依旧不做,双层药丸难看)。
        .toolbarGlass(in: Capsule())
        .overlay(
            Capsule().strokeBorder(Color(nsColor: .separatorColor),
                                   lineWidth: Metrics.hairline)
        )
        .shadow(color: .black.opacity(0.16), radius: 5, y: 2)
        .animation(motionReduced ? nil : .easeOut(duration: 0.12), value: activeMode)
    }

    // MARK: - 「改选」chip(切换选区类型;编辑输入展开时让位隐藏)

    @ViewBuilder private var switchChip: some View {
        let config: (icon: String, title: String, help: String, action: () -> Void)? = {
            switch kind {
            case .text:
                guard let onSwitchToImage else { return nil }
                return ("photo",
                        L10n.t("minitoolbar.switch_to_image", "改选图片"),
                        L10n.t("minitoolbar.switch_to_image_help", "还原原始框选范围，改为搜图"),
                        onSwitchToImage)
            case .image:
                guard onSwitchToText != nil, !editExpanded.wrappedValue else { return nil }
                return ("text.viewfinder",
                        L10n.t("minitoolbar.switch_to_text", "改选文字"),
                        L10n.t("minitoolbar.switch_to_text_help", "识别框内文字并切换为文字选区"),
                        switchToTextTapped)
            }
        }()
        if let config {
            MiniToolbarChipButton(
                icon: config.icon,
                title: config.title,
                help: config.help,
                isLoading: switchingToText,
                fontSize: Metrics.fontSize,
                iconTextSpacing: Metrics.iconTextSpacing,
                paddingH: Metrics.paddingH,
                height: Metrics.height,
                action: config.action
            )
            .toolbarGlass(in: Capsule())
            .overlay(
                Capsule().strokeBorder(Color(nsColor: .separatorColor),
                                       lineWidth: Metrics.hairline)
            )
            .shadow(color: .black.opacity(0.16), radius: 5, y: 2)
            .modifier(ShakeEffect(phase: shakePhase))
            .overlay(alignment: .top) { noTextCaption }
            .accessibilityLabel(config.title)
            .accessibilityValue(noTextCaptionVisible ? L10n.t("minitoolbar.no_text", "未识别到文字") : "")
        }
    }

    /// 包装图片动作:先取消在飞的「改选文字」再执行(意图被新动作顶掉)。
    private func supersedingSwitch(_ action: @escaping () -> Void) -> () -> Void {
        {
            switchTask?.cancel()
            action()
        }
    }

    /// 「改选文字」点击:框内无已知词时后台补刀 OCR(图标位转圈);
    /// .noText(确实没字)→ 摇头 + 浮出说明,选区不动;.superseded → 完全静默。
    private func switchToTextTapped() {
        guard let onSwitchToText, !switchingToText else { return }
        switchingToText = true
        switchTask = Task { @MainActor in
            let outcome = await onSwitchToText()
            switchingToText = false
            guard outcome == .noText else { return }
            if !motionReduced {
                withAnimation(.easeInOut(duration: 0.45)) { shakePhase += 1 }
            }
            captionTask?.cancel()
            withAnimation(.easeOut(duration: 0.15)) { noTextCaptionVisible = true }
            captionTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_600_000_000)
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.25)) { noTextCaptionVisible = false }
            }
        }
    }

    /// 浮出说明:chip 上方 8pt 的小玻璃气泡,不参与布局(不会挤动工具条摆位)。
    @ViewBuilder private var noTextCaption: some View {
        if noTextCaptionVisible {
            Text(L10n.t("minitoolbar.no_text", "未识别到文字"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .toolbarGlass(in: Capsule())
                .overlay(
                    Capsule().strokeBorder(Color(nsColor: .separatorColor),
                                           lineWidth: Metrics.hairline)
                )
                .shadow(color: .black.opacity(0.16), radius: 4, y: 1)
                .fixedSize()
                .offset(y: -(Metrics.height - 6))
                .transition(motionReduced
                            ? .opacity
                            : .opacity.combined(with: .move(edge: .bottom)))
                .allowsHitTesting(false)
                .accessibilityHidden(true) // 语义由 chip 的 accessibilityValue 承担
        }
    }

    // MARK: - 子视图

    /// 按钮 = SF 图标 + 小字 + 可选数字快捷键键帽,悬停淡底 + 按压微缩;平时中性前景色(克制),
    /// 模式进行中 = accent 前景 + semibold(按钮级高亮,见 body 注释)。
    private func toolbarButton(icon: String, title: String,
                               shortcutNumber: Int? = nil,
                               help: String? = nil,
                               action: @escaping () -> Void,
                               highlighted: Bool = false) -> some View {
        let resolvedHelp: String? = {
            if let help { return help }
            if let shortcutNumber {
                return L10n.f("minitoolbar.shortcut_help_fmt", "%@（按 %d）", title, shortcutNumber)
            }
            return nil
        }()
        return MiniToolbarActionButton(
            icon: icon,
            title: title,
            shortcutNumber: shortcutNumber,
            showShortcutHints: showShortcutHints,
            help: resolvedHelp,
            highlighted: highlighted,
            fontSize: Metrics.fontSize,
            iconTextSpacing: Metrics.iconTextSpacing,
            paddingH: Metrics.buttonPaddingH,
            action: action
        )
    }

    /// 编辑指令内联输入:自动聚焦,回车/↑ 提交(空指令不发);草稿保留可微调重发。
    private var editField: some View {
        HStack(spacing: 4) {
            TextField(L10n.t("common.edit_placeholder", "描述要怎么改这张图…"), text: $editText)
                .textFieldStyle(.plain)
                .font(.system(size: Metrics.fontSize + 1))
                .frame(width: Metrics.editFieldWidth)
                .focused($editFieldFocused)
                .onSubmit(submitEdit)
                .onExitCommand { editExpanded.wrappedValue = false }
                .onAppear {
                    // 异步一拍等字段挂进视图树再要焦点(展开当帧要不到)
                    DispatchQueue.main.async { editFieldFocused = true }
                }
            Button(action: submitEdit) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(canSubmitEdit
                                     ? AnyShapeStyle(Color.accentColor)
                                     : AnyShapeStyle(.tertiary))
            }
            .buttonStyle(.plain)
            .disabled(!canSubmitEdit)
            .accessibilityLabel(L10n.t("minitoolbar.submit_edit_a11y", "提交编辑指令"))
        }
        .padding(.leading, Metrics.editFieldLeadingGap)
    }

    private var canSubmitEdit: Bool {
        !editText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func submitEdit() {
        let text = editText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        editExpanded.wrappedValue = false
        onEditSubmit?(text)
    }

    private func overflowToolsMenu(tools: [ToolDefinition],
                                   onPick: @escaping (ToolDefinition) -> Void) -> some View {
        Menu {
            ForEach(tools) { tool in
                let menuTitle: String = {
                    if let num = shortcutIndexByToolID[tool.id] {
                        return "\(num)  \(tool.name)"
                    }
                    return tool.name
                }()
                Button {
                    onPick(tool)
                } label: {
                    Label(menuTitle, systemImage: tool.icon)
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: Metrics.fontSize, weight: .medium))
                .foregroundStyle(.primary)
                .padding(.horizontal, Metrics.buttonPaddingH)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(L10n.t("minitoolbar.more_tools", "更多工具"))
        .accessibilityLabel(L10n.t("minitoolbar.more_tools", "更多工具"))
    }

    /// 按钮之间的 hairline 竖分隔线(留出上下空隙,不顶到胶囊边)。
    private var divider: some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(width: Metrics.hairline)
            .padding(.vertical, 10)
    }

    // MARK: - 摆位(纯静态函数,调用方定位用)

    /// 估算尺寸:按 kind 的完整按钮集合估算(含「改选」chip 与自定义工具;编辑展开时 chip 让位)。
    static func estimatedSize(for kind: MiniToolbarKind,
                              editExpanded: Bool = false,
                              pinnedCustomTools: [ToolDefinition] = [],
                              hasOverflowMenu: Bool = false,
                              shortcutIndexByToolID: [String: Int] = [:]) -> CGSize {
        let extraPinned = Array(pinnedCustomTools.prefix(2))
        let extraWidth: CGFloat = extraPinned.reduce(0) { sum, tool in
            let hasShortcut = shortcutIndexByToolID[tool.id] != nil
            return sum + Metrics.hairline + buttonWidth(tool.name, hasShortcut: hasShortcut)
        } + (hasOverflowMenu || pinnedCustomTools.count > 2 ? (Metrics.hairline + 34) : 0)

        let width: CGFloat
        switch kind {
        case .text:  // [改选图片] [翻译][解释][总结][可视化][⋯][截图]
            width = switchToImageChipWidth + Metrics.paddingH * 2
                + translateButtonWidth + visualizeButtonWidth + shootButtonWidth
                + Metrics.hairline * 2 + extraWidth
        case .image where editExpanded: // [编辑][指令输入][↑](chip 隐藏,📸 隐藏)
            width = Metrics.paddingH * 2 + editExpandedButtonWidth + Metrics.hairline
                + Metrics.editFieldLeadingGap + Metrics.editFieldWidth + Metrics.editSubmitWidth
        case .image: // [改选文字] [翻译][可视化][编辑][自定义…][截图]
            width = switchToTextChipWidth + Metrics.paddingH * 2
                + translateButtonWidth + visualizeButtonWidth + editButtonWidth + shootButtonWidth
                + Metrics.hairline * 3 + extraWidth
        }
        return CGSize(width: width, height: Metrics.height)
    }

    /// 摆位纯函数。坐标系 = 覆盖层点坐标(左上原点),返回组合单元（工具条 + 提问框 + 二维码卡）的 top-left origin。
    ///
    /// 候选顺序（同时兼顾不出屏、不遮选区、不与已展开的结果面板 `avoidRect` 相撞）：
    /// 1. 选区**右下外侧**（gap 10pt，右对齐选区右缘，水平 clamp 进安全区）。
    /// 2. 选区**右上外侧**（下方空间不够时翻到上方）。
    /// 3. 选区**右侧外**（上下都放不下时退到右侧）。
    /// 4. 选区**左侧外**（右侧放不下或与结果面板相撞时镜像到左侧）。
    /// 5. 兜底：压在选区右下角内侧（优先避开 `avoidRect`，绝不出屏）。
    static func placement(selection: CGRect,
                          canvas: CGSize,
                          size: CGSize,
                          avoidRect: CGRect? = nil) -> CGPoint {
        let gap = Metrics.gap
        let margin = Metrics.screenMargin

        // 安全水平范围：优先避开左右停靠的结果面板（若剩余宽度足够放下 size.width）。
        var safeMinX = margin
        var safeMaxX = canvas.width - margin
        if let avoid = avoidRect {
            let leftSpace = avoid.minX - gap - margin
            let rightSpace = (canvas.width - margin) - (avoid.maxX + gap)
            if avoid.midX >= canvas.width / 2, leftSpace >= size.width {
                safeMaxX = avoid.minX - gap
            } else if avoid.midX < canvas.width / 2, rightSpace >= size.width {
                safeMinX = avoid.maxX + gap
            }
        }

        func clampedX(_ x: CGFloat, minBound: CGFloat = safeMinX, maxBound: CGFloat = safeMaxX) -> CGFloat {
            let hi = maxBound - size.width
            guard hi >= minBound else {
                let fallbackHi = canvas.width - margin - size.width
                guard fallbackHi >= margin else { return margin }
                return min(max(x, margin), fallbackHi)
            }
            return min(max(x, minBound), hi)
        }
        func clampedY(_ y: CGFloat) -> CGFloat {
            let maxY = canvas.height - margin - size.height
            guard maxY >= margin else { return margin }
            return min(max(y, margin), maxY)
        }
        func collidesAvoid(_ origin: CGPoint) -> Bool {
            guard let avoid = avoidRect else { return false }
            return CGRect(origin: origin, size: size).intersects(avoid)
        }

        let alignedX = clampedX(selection.maxX - size.width)

        // 候选 1:选区下方外侧（右下角优先）。
        let belowY = selection.maxY + gap
        if belowY + size.height <= canvas.height - margin {
            let candidate = CGPoint(x: alignedX, y: belowY)
            if !collidesAvoid(candidate) { return candidate }
        }

        // 候选 2:翻到选区上方外侧。
        let aboveY = selection.minY - gap - size.height
        if aboveY >= margin {
            let candidate = CGPoint(x: alignedX, y: aboveY)
            if !collidesAvoid(candidate) { return candidate }
        }

        // 候选 3:选区右侧外,垂直居中。
        let sideY = clampedY(selection.midY - size.height / 2)
        let rightX = selection.maxX + gap
        if rightX + size.width <= safeMaxX {
            let candidate = CGPoint(x: rightX, y: sideY)
            if !collidesAvoid(candidate) { return candidate }
        }

        // 候选 4:镜像到选区左侧外。
        let leftX = selection.minX - gap - size.width
        if leftX >= safeMinX {
            let candidate = CGPoint(x: leftX, y: sideY)
            if !collidesAvoid(candidate) { return candidate }
        }

        // 若有 avoidRect 导致上下候选都碰撞但实际可贴屏幕另一侧，再回退到不检查 avoidRect 的下/上候选
        if belowY + size.height <= canvas.height - margin {
            return CGPoint(x: alignedX, y: belowY)
        }
        if aboveY >= margin {
            return CGPoint(x: alignedX, y: aboveY)
        }

        // 兜底:全屏级大选区,保证不出屏,贴选区右下角内侧（水平避开结果面板）。
        return CGPoint(x: clampedX(selection.maxX - size.width - margin),
                       y: clampedY(selection.maxY - size.height - margin))
    }
}

private struct MiniToolbarActionButton: View {
    let icon: String
    let title: String
    let shortcutNumber: Int?
    let showShortcutHints: Bool
    let help: String?
    let highlighted: Bool
    let fontSize: CGFloat
    let iconTextSpacing: CGFloat
    let paddingH: CGFloat
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: iconTextSpacing) {
                Image(systemName: icon)
                    .font(.system(size: fontSize, weight: highlighted ? .semibold : .medium))
                Text(title)
                    .font(.system(size: fontSize, weight: highlighted ? .semibold : .medium))
                if let shortcutNumber {
                    Text("\(shortcutNumber)")
                        .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(highlighted
                                         ? AnyShapeStyle(Color.accentColor.opacity(0.9))
                                         : AnyShapeStyle(.secondary))
                        .frame(minWidth: 15, minHeight: 15)
                        .padding(.horizontal, 1.5)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(highlighted
                                      ? Color.accentColor.opacity(0.14)
                                      : Color.primary.opacity(0.07))
                        )
                        .opacity(showShortcutHints ? 1 : 0.3)
                }
            }
            .foregroundStyle(highlighted ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.primary))
            .padding(.horizontal, paddingH)
            .frame(maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(hovered ? 0.08 : 0))
                    .padding(.vertical, 4)
                    .padding(.horizontal, 2)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(MiniToolbarPressStyle())
        .onHover { hovered = $0 }
        .help(help ?? "")
        .accessibilityLabel(highlighted ? L10n.f("minitoolbar.button_active", "%@（进行中，点按退出）", title) : title)
    }
}

private struct MiniToolbarChipButton: View {
    let icon: String
    let title: String
    let help: String
    let isLoading: Bool
    let fontSize: CGFloat
    let iconTextSpacing: CGFloat
    let paddingH: CGFloat
    let height: CGFloat
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: iconTextSpacing) {
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.72)
                        .frame(width: fontSize + 2, height: fontSize + 2)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: fontSize, weight: .medium))
                }
                Text(title)
                    .font(.system(size: fontSize, weight: .medium))
            }
            .foregroundStyle(hovered ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            .padding(.horizontal, paddingH)
            .frame(height: height)
            .background(Capsule().fill(Color.primary.opacity(hovered ? 0.06 : 0)))
            .contentShape(Capsule())
        }
        .buttonStyle(MiniToolbarPressStyle())
        .onHover { hovered = $0 }
        .help(help)
    }
}

private struct MiniToolbarPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .opacity(configuration.isPressed ? 0.8 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

/// 摇头动画(经典「密码错误」水平抖动):phase 每 +1 摇三个来回(±5pt),
/// 整数静止位 sin = 0,动画结束自动归位无残余位移。
private struct ShakeEffect: GeometryEffect {
    var phase: CGFloat

    var animatableData: CGFloat {
        get { phase }
        set { phase = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: sin(phase * .pi * 6) * 5, y: 0))
    }
}
