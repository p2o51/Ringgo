import AppKit
import SwiftUI
import C2SCore

/// 截图下面唯一的一条:识图 · 翻译 | 输入框 ⋯。窗口够宽时可视化、改图和置顶的自定义工具也露出来。
/// 正在找 / 结果正摆着的那个词有颜色;再按一次 = 取消 / 收起。
struct EditorSearchBar: View {
    @ObservedObject var session: EditorSearchSession
    @ObservedObject var tools: ToolsStore
    let tint: EditorTint
    let width: CGFloat
    let windowWidth: CGFloat
    let reduceEffects: Bool

    @State private var text = ""
    @FocusState private var focused: Bool

    struct Item: Identifiable, Equatable {
        let id: String
        let icon: String
        let title: String
        let tool: ToolDefinition?
    }

    /// 全部图片工具,按出场顺序:识图、翻译、可视化、改图、置顶的自定义、其余自定义。
    static func items(_ tools: ToolsStore) -> [Item] {
        func item(_ tool: ToolDefinition, title: String? = nil) -> Item {
            Item(id: tool.id, icon: tool.icon, title: title ?? tool.name, tool: tool)
        }
        let builtIns = tools.builtInTools(for: .image)
        func builtIn(_ id: String, title: String? = nil) -> [Item] {
            builtIns.filter { $0.id == id }.map { item($0, title: title) }
        }
        return [Item(id: EditorSearchSession.visualSearchID, icon: "viewfinder",
                     title: L10n.t("editor.bar.visual_search", "识图"), tool: nil)]
            + builtIn(ToolDefinition.builtInImageTranslateID)
            + builtIn(ToolDefinition.builtInImageVisualizeID)
            // 「编辑」在编辑器里说不清是编辑什么
            + builtIn(ToolDefinition.builtInImageEditID, title: L10n.t("editor.bar.edit_image", "改图"))
            + tools.pinnedCustomTools(for: .image).map { item($0) }
            + tools.overflowCustomTools(for: .image).map { item($0) }
    }

    struct Fit: Equatable {
        /// 露在条上的个数(从头数起)。
        var visible: Int
        /// 字太长(别的语言)又太窄时只留图标。
        var showsTitles: Bool
    }

    static let roomyWindow: CGFloat = 1100
    private static let minimumField: CGFloat = 150
    /// 左右边距 + 分隔线 + ⋯。
    private static let fixed: CGFloat = 8 + 6 + 13 + 34

    static func itemWidth(_ title: String?) -> CGFloat {
        guard let title else { return 18 + 18 }
        let text = (title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 14, weight: .medium)]).width
        return 18 + 18 + 6 + ceil(text)
    }

    /// `pinned` = 可以露出来的个数(未置顶的自定义工具永远在 ⋯ 里)。
    static func fit(titles: [String], pinned: Int, width: CGFloat, windowWidth: CGFloat) -> Fit {
        var used = fixed + titles.prefix(2).reduce(0) { $0 + itemWidth($1) }
        guard width - used >= 110 else { return Fit(visible: min(2, titles.count), showsTitles: false) }
        var visible = min(2, titles.count)
        if windowWidth >= roomyWindow {
            while visible < min(pinned, titles.count), width - used - itemWidth(titles[visible]) >= minimumField {
                used += itemWidth(titles[visible])
                visible += 1
            }
        }
        return Fit(visible: visible, showsTitles: true)
    }

    static func barWidth(windowWidth: CGFloat) -> CGFloat { windowWidth >= roomyWindow ? 600 : 420 }

    var body: some View {
        let items = Self.items(tools)
        let fit = Self.fit(titles: items.map(\.title),
                           pinned: 4 + tools.pinnedCustomTools(for: .image).count,
                           width: width, windowWidth: windowWidth)
        HStack(spacing: 0) {
            ForEach(items.prefix(fit.visible)) { item in
                EditorBarWord(item: item, showsTitle: fit.showsTitles, isOn: isOn(item), isBusy: isOn(item) && session.isBusy,
                              tint: tint, reduceEffects: reduceEffects) { press(item) }
            }
            Rectangle()
                .fill(Color.primary.opacity(0.14))
                .frame(width: 0.5, height: 18)
                .padding(.horizontal, 6)
            field
            if ResultVoiceInput.isUIEnabled, text.isEmpty { voiceButton }
            if canSend {
                sendButton
            } else {
                menu(Array(items.dropFirst(fit.visible)))
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 6)
        .frame(width: width, height: 44)
        .editorFloatingGlass()
        .onChange(of: session.isEditing) { _, editing in
            if editing { DispatchQueue.main.async { focused = true } }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.t("editor.bar.label", "搜索与工具"))
    }

    // MARK: 词

    private func isOn(_ item: Item) -> Bool {
        if session.isEditing { return item.id == ToolDefinition.builtInImageEditID }
        return session.currentID == item.id
    }

    private func press(_ item: Item) {
        if item.id == ToolDefinition.builtInImageEditID {
            session.pressEdit()
        } else if let tool = item.tool {
            session.isEditing = false
            session.press(.tool(tool))
        } else {
            session.isEditing = false
            session.press(.visualSearch)
        }
    }

    // MARK: 输入框

    private var placeholder: String {
        if session.isEditing { return L10n.t("editor.bar.edit_placeholder", "想怎么改…") }
        return session.isOpen ? L10n.t("editor.bar.follow_up_placeholder", "接着问…")
                              : L10n.t("editor.bar.placeholder", "问这张图…")
    }

    private var field: some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.plain)
            .font(.system(size: 14))
            .focused($focused)
            .onSubmit(send)
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture { focused = true }
            .accessibilityLabel(placeholder)
    }

    private var canSend: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func send() {
        guard canSend else { return }
        let sent = text
        text = ""
        session.submit(sent)
    }

    private var sendButton: some View {
        Button(action: send) {
            Image(systemName: "arrow.up")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(tint.onAccent)
                .frame(width: 32, height: 32)
                .background(Circle().fill(tint.accent))
                .contentShape(Circle())
        }
        .buttonStyle(EditorPressStyle())
        .help(L10n.t("editor.bar.send", "发送"))
        .accessibilityLabel(L10n.t("editor.bar.send", "发送"))
    }

    private var voiceButton: some View {
        let listening = session.voice.voiceState == .listening
        let help: String
        switch session.voice.voiceState {
        case .preparing: help = L10n.t("voice.preparing_help", "正在打开语音输入（点按取消）")
        case .listening: help = L10n.t("voice.listening_help", "正在收音（点按停止）")
        default: help = L10n.t("voice.ask_help", "语音提问（AI Mode）")
        }
        return Button { session.toggleVoice() } label: {
            Group {
                if session.voice.voiceState == .preparing {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(listening ? AnyShapeStyle(Color.red) : AnyShapeStyle(.secondary))
                }
            }
            .frame(width: 32, height: 32)
            .contentShape(Circle())
        }
        .buttonStyle(EditorPressStyle())
        .help(help)
        .accessibilityLabel(help)
    }

    // MARK: ⋯

    /// 收在 ⋯ 里的工具正在用时,⋯ 替它亮着 / 转着(提问也是)。
    @ViewBuilder private func menu(_ items: [Item]) -> some View {
        let hidden = items.contains { isOn($0) }
        let busy = session.isBusy && (hidden || session.currentID == EditorSearchSession.askID)
        if busy {
            Button { session.cancel() } label: {
                EditorBarSpinner(tint: tint, reduceEffects: reduceEffects)
                    .frame(width: 32, height: 32)
                    .contentShape(Circle())
            }
            .buttonStyle(EditorPressStyle())
            .help(L10n.t("common.cancel", "取消"))
            .accessibilityLabel(L10n.t("common.cancel", "取消"))
        } else if !items.isEmpty {
            Menu {
                ForEach(items) { item in
                    // Toggle = 系统菜单自己的勾;图标要点名,菜单里的 Label 默认只画字
                    Toggle(isOn: Binding(get: { isOn(item) }, set: { _ in press(item) })) {
                        Label(item.title, systemImage: item.icon)
                    }
                    .labelStyle(.titleAndIcon)
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(hidden ? AnyShapeStyle(tint.accent) : AnyShapeStyle(.primary))
                    .frame(width: 32, height: 32)
                    .contentShape(Circle())
            }
            .menuStyle(.button)
            .buttonStyle(EditorPressStyle())
            .menuIndicator(.hidden)
            .fixedSize()
            .help(L10n.t("editor.bar.more", "更多工具"))
            .accessibilityLabel(L10n.t("editor.bar.more", "更多工具"))
        }
    }
}

private struct EditorBarWord: View {
    let item: EditorSearchBar.Item
    let showsTitle: Bool
    let isOn: Bool
    let isBusy: Bool
    let tint: EditorTint
    let reduceEffects: Bool
    let action: () -> Void
    @State private var hovered = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                ZStack {
                    if isBusy {
                        EditorBarSpinner(tint: tint, reduceEffects: reduceEffects)
                    } else {
                        Image(systemName: item.icon).font(.system(size: 14, weight: .medium))
                    }
                }
                .frame(width: 18, height: 18)
                if showsTitle {
                    Text(item.title).font(.system(size: 14, weight: .medium)).lineLimit(1).fixedSize()
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 32)
            .foregroundStyle(isOn ? AnyShapeStyle(tint.accent) : AnyShapeStyle(.primary))
            .background(Capsule().fill(Color.primary.opacity(hovered && isEnabled ? 0.07 : 0)))
            .contentShape(Capsule())
        }
        .buttonStyle(EditorPressStyle())
        .onHover { hovered = $0 }
        .help(showsTitle ? "" : item.title)
        .accessibilityLabel(item.title)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityValue(isBusy ? L10n.t("editor.bar.searching", "正在处理") : "")
    }
}

/// 转圈:一段弧,颜色跟着图。减弱动态时用系统的。
private struct EditorBarSpinner: View {
    let tint: EditorTint
    let reduceEffects: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var turning = false

    var body: some View {
        if reduceEffects || reduceMotion {
            ProgressView().controlSize(.small)
        } else {
            Circle()
                .trim(from: 0.08, to: 0.8)
                .stroke(AngularGradient(colors: [tint.accent.opacity(0), tint.accent], center: .center,
                                        startAngle: .degrees(20), endAngle: .degrees(290)),
                        style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                .frame(width: 13, height: 13)
                .rotationEffect(.degrees(turning ? 360 : 0))
                .animation(.linear(duration: 0.8).repeatForever(autoreverses: false), value: turning)
                .onAppear { turning = true }
        }
    }
}

// MARK: - 找的时候图四周的一圈柔光

/// 图自己的颜色,慢慢绕着图走。只用图层动画,不占主线程。
struct EditorHalo: NSViewRepresentable {
    let isOn: Bool
    let tint: EditorTint
    let reduceEffects: Bool

    func makeNSView(context: Context) -> HaloView { HaloView() }

    func updateNSView(_ view: HaloView, context: Context) {
        view.colour = tint.accentColor
        view.still = reduceEffects || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        view.isOn = isOn
    }

    final class HaloView: NSView {
        private let glow = CALayer()
        var colour: NSColor = .controlAccentColor { didSet { needsDisplay = true } }
        var still = false
        var isOn = false { didSet { if isOn != oldValue { change() } } }

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.masksToBounds = false
            glow.opacity = 0
            glow.shadowOpacity = 1
            glow.shadowRadius = 26
            glow.shadowOffset = .zero
            layer?.addSublayer(glow)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override var wantsUpdateLayer: Bool { true }

        override func updateLayer() {
            effectiveAppearance.performAsCurrentDrawingAppearance { glow.shadowColor = colour.cgColor }
        }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            glow.frame = bounds
            glow.shadowPath = CGPath(rect: bounds.insetBy(dx: -4, dy: -4), transform: nil)
            CATransaction.commit()
        }

        private func change() {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = glow.presentation()?.opacity ?? glow.opacity
            fade.toValue = isOn ? 0.5 : 0
            fade.duration = isOn ? 0.35 : 0.25
            glow.opacity = isOn ? 0.5 : 0
            glow.add(fade, forKey: "fade")
            glow.removeAnimation(forKey: "orbit")
            guard isOn, !still else { return }
            let orbit = CAKeyframeAnimation(keyPath: "shadowOffset")
            orbit.values = (0...16).map { step -> NSValue in
                let angle = Double(step) / 16 * 2 * .pi
                return NSValue(size: NSSize(width: cos(angle) * 16, height: sin(angle) * 16))
            }
            orbit.duration = 2.6
            orbit.repeatCount = .infinity
            glow.add(orbit, forKey: "orbit")
        }
    }
}

struct EditorPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .opacity(configuration.isPressed ? 0.75 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

// MARK: - 底部三组的摆法

/// 缩放在左、操作条在中间(偏左 10,正好在两边胶囊的正中;窗口很窄时再往左让)、导出在右;「取消裁剪」放得下就挨着缩放,
/// 放不下就在它上面。操作条的位置只看窗口宽,别的东西出来进去它都不动。
struct EditorFloatingLayout: Layout {
    static let margin: CGFloat = 14, gap: CGFloat = 10

    static func barWidth(in width: CGFloat, zoom: CGFloat, export: CGFloat) -> CGFloat {
        let room = width - margin * 2 - gap * 2 - zoom - export
        return max(200, min(EditorSearchBar.barWidth(windowWidth: width), floor(room)))
    }

    /// 操作条的左边:在中间;右边的胶囊挤过来时往左让,把左边空着的用上。
    static func barX(in width: CGFloat, bar: CGFloat, zoom: CGFloat, export: CGFloat) -> CGFloat {
        max(margin + zoom + gap, min(width / 2 - 10 - bar / 2, width - margin - export - gap - bar))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? 876, height: proposal.height ?? 100)
    }

    /// subviews:缩放、操作条、导出、(取消裁剪)。
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let floor = bounds.maxY - Self.margin
        let zoom = subviews[0].sizeThatFits(.unspecified)
        let bar = subviews[1].sizeThatFits(.unspecified)
        let export = subviews[2].sizeThatFits(.unspecified)
        let barX = bounds.minX + Self.barX(in: bounds.width, bar: bar.width, zoom: zoom.width, export: export.width)
        // 三组的中线对齐(操作条高一点)
        let middle = floor - 22
        subviews[0].place(at: CGPoint(x: bounds.minX + Self.margin, y: middle), anchor: .leading, proposal: .unspecified)
        subviews[1].place(at: CGPoint(x: barX, y: middle), anchor: .leading, proposal: .unspecified)
        subviews[2].place(at: CGPoint(x: bounds.maxX - Self.margin, y: middle), anchor: .trailing, proposal: .unspecified)
        guard subviews.count > 3 else { return }
        let crop = subviews[3].sizeThatFits(.unspecified)
        let beside = bounds.minX + Self.margin + zoom.width + 8
        if beside + crop.width + 8 <= barX {
            subviews[3].place(at: CGPoint(x: beside, y: middle), anchor: .leading, proposal: .unspecified)
        } else {
            subviews[3].place(at: CGPoint(x: bounds.minX + Self.margin, y: middle - 22 - 8), anchor: .bottomLeading,
                              proposal: .unspecified)
        }
    }
}

extension View {
    /// 画布上的悬浮玻璃胶囊:macOS 26+ Liquid Glass,旧系统薄材质 + hairline + 软投影。
    @ViewBuilder
    func editorFloatingGlass() -> some View {
        if #available(macOS 26.0, *) {
            glassEffect(.regular, in: Capsule())
        } else {
            background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
        }
    }
}
