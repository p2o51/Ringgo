import SwiftUI
import C2SCore

/// 设置 › 工具与 Prompt：按「文字工具」「图片工具」分治管理内置与自定义 Prompt 动作。
@MainActor
struct ToolsSettingsTab: View {
    @ObservedObject var tools: ToolsStore
    @ObservedObject private var lookupSettings = SelectionTranslateSettings.shared
    @State private var selectedTarget: ToolTargetKind = .text
    @State private var editingTool: ToolDefinition?
    @State private var isCreatingNew = false

    private var hasCustomLLM: Bool {
        lookupSettings.makeLLMEngine() != nil
    }

    private var shortcutIndexByID: [String: Int] {
        Dictionary(
            uniqueKeysWithValues: tools.tools(for: selectedTarget).prefix(9).enumerated().map { ($0.element.id, $0.offset + 1) }
        )
    }

    var body: some View {
        let shortcuts = shortcutIndexByID
        Form {
            Section {
                Picker(L10n.t("settings.tools.kind_label", "类型"), selection: $selectedTarget) {
                    Text(L10n.t("settings.tools.kind_text", "文字")).tag(ToolTargetKind.text)
                    Text(L10n.t("settings.tools.kind_image", "图片")).tag(ToolTargetKind.image)
                }
                .pickerStyle(.segmented)

                Text(selectedTarget == .text
                     ? L10n.t("settings.tools.caption_text", "选中文字后按数字键 1–9 可直达下列工具，按空格语音提问。模板支持 {selection} 和 {target_language}。")
                     : L10n.t("settings.tools.caption_image", "圈选图片后按数字键 1–9 可直达下列工具，按空格语音提问，也在标注编辑器中可用。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section(L10n.t("settings.tools.section_builtin", "内置工具")) {
                ForEach(tools.builtInTools(for: selectedTarget)) { tool in
                    ToolRowView(
                        tool: tool,
                        shortcutNumber: shortcuts[tool.id],
                        usesCustomLLM: tool.target == .text && tool.outputStyle == .oneShot && hasCustomLLM,
                        onSelectModel: { tools.setModel($0, for: tool.id) },
                        onTogglePinned: { tools.setPinned($0, for: tool.id) },
                        onDuplicate: {
                            if let copy = tools.duplicateAsCustom(id: tool.id) {
                                editingTool = copy
                            }
                        },
                        onEdit: nil,
                        onDelete: nil
                    )
                }
            }

            Section {
                let customList = tools.customTools.filter { $0.target == selectedTarget }
                if customList.isEmpty {
                    Text(L10n.t("settings.tools.empty_custom", "暂无自定义工具。可新建常用指令（如解释、总结、润色），或复制内置工具修改。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ForEach(customList) { tool in
                        ToolRowView(
                            tool: tool,
                            shortcutNumber: shortcuts[tool.id],
                            usesCustomLLM: tool.target == .text && tool.outputStyle == .oneShot && hasCustomLLM,
                            onSelectModel: { tools.setModel($0, for: tool.id) },
                            onTogglePinned: { tools.setPinned($0, for: tool.id) },
                            onDuplicate: {
                                if let copy = tools.duplicateAsCustom(id: tool.id) {
                                    editingTool = copy
                                }
                            },
                            onEdit: { editingTool = tool },
                            onDelete: { tools.deleteCustomTool(id: tool.id) }
                        )
                    }
                }

                Button {
                    isCreatingNew = true
                } label: {
                    Label(L10n.t("settings.tools.add_custom", "新建自定义工具…"), systemImage: "plus")
                }
            } header: {
                Text(L10n.t("settings.tools.section_custom", "自定义工具"))
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $isCreatingNew) {
            ToolEditorSheet(
                initial: ToolDefinition(
                    name: "",
                    icon: selectedTarget == .text ? "sparkles" : "wand.and.rays",
                    target: selectedTarget,
                    promptTemplate: selectedTarget == .text ? "{selection}" : "",
                    model: .default,
                    isBuiltIn: false,
                    isPinned: true
                ),
                isNew: true,
                hasCustomLLM: hasCustomLLM,
                onSave: { tools.addCustomTool($0) }
            )
        }
        .sheet(item: $editingTool) { tool in
            ToolEditorSheet(
                initial: tool,
                isNew: false,
                hasCustomLLM: hasCustomLLM,
                onSave: { tools.updateCustomTool($0) }
            )
        }
    }
}

private struct ToolRowView: View {
    let tool: ToolDefinition
    let shortcutNumber: Int?
    let usesCustomLLM: Bool
    let onSelectModel: (AIModeModel) -> Void
    let onTogglePinned: (Bool) -> Void
    let onDuplicate: () -> Void
    let onEdit: (() -> Void)?
    let onDelete: (() -> Void)?

    @State private var pinHovered = false

    private var canTogglePin: Bool {
        !tool.isBuiltIn || (tool.target == .text
                            && tool.id != ToolDefinition.builtInTextTranslateID
                            && tool.id != ToolDefinition.builtInTextVisualizeID)
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: tool.icon)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 22, height: 22)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(tool.name)
                        .font(.system(size: 13, weight: .medium))
                    if let shortcutNumber {
                        Text("\(shortcutNumber)")
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 16, minHeight: 16)
                            .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                            .help(L10n.f("minitoolbar.shortcut_help_fmt", "%@（按 %d）", tool.name, shortcutNumber))
                    }
                    if tool.isBuiltIn {
                        Text(L10n.t("settings.tools.builtin_badge", "内置"))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                    }
                }
                Text(tool.humanSubtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            if usesCustomLLM {
                Text(L10n.t("settings.tools.uses_custom_llm", "使用你填的模型"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.05), in: Capsule())
                    .help(L10n.t("settings.tools.uses_custom_llm_help", "已在「划词与翻译」配置大模型接口，运行此工具时会直接使用你填写的模型"))
            } else {
                Picker("", selection: Binding(
                    get: { tool.model },
                    set: { onSelectModel($0) }
                )) {
                    ForEach(AIModeModel.allCases) { model in
                        Text(model.shortLabel).tag(model)
                    }
                }
                .labelsHidden()
                .frame(width: 98)
                .help(L10n.t("settings.tools.model_help", "AI Mode 模型"))
            }

            if canTogglePin {
                Button {
                    onTogglePinned(!tool.isPinned)
                } label: {
                    Image(systemName: tool.isPinned ? "pin.fill" : "pin")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(tool.isPinned ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color.primary.opacity(pinHovered ? 0.08 : 0)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .onHover { pinHovered = $0 }
                .help(tool.isPinned
                      ? L10n.t("settings.tools.pin_active_help", "已常驻工具条（点击收进 ⋯ 菜单）")
                      : L10n.t("settings.tools.pin_inactive_help", "已收进 ⋯ 菜单（点击常驻工具条）"))
                .accessibilityLabel(tool.isPinned
                                    ? L10n.t("settings.tools.pin_active_help", "已常驻工具条（点击收进 ⋯ 菜单）")
                                    : L10n.t("settings.tools.pin_inactive_help", "已收进 ⋯ 菜单（点击常驻工具条）"))
            }

            Menu {
                if let onEdit {
                    Button(L10n.t("common.edit", "编辑"), action: onEdit)
                }
                Button(L10n.t("settings.tools.duplicate", "复制为自定义工具"), action: onDuplicate)
                if let onDelete {
                    Divider()
                    Button(L10n.t("settings.tools.delete", "删除"), role: .destructive, action: onDelete)
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.vertical, 2)
    }
}

private struct ToolEditorSheet: View {
    @Environment(\.dismiss) private var dismiss

    let initial: ToolDefinition
    let isNew: Bool
    let hasCustomLLM: Bool
    let onSave: (ToolDefinition) -> Void

    @State private var name: String
    @State private var icon: String
    @State private var promptTemplate: String
    @State private var model: AIModeModel
    @State private var outputStyle: ToolOutputStyle
    @State private var isPinned: Bool

    private static let iconChoices = [
        "sparkles", "text.quote", "doc.text.magnifyingglass", "chevron.left.forwardslash.chevron.right",
        "wand.and.stars", "lightbulb", "list.bullet.rectangle", "globe", "paintbrush", "chart.bar.xaxis",
    ]

    init(initial: ToolDefinition, isNew: Bool, hasCustomLLM: Bool, onSave: @escaping (ToolDefinition) -> Void) {
        self.initial = initial
        self.isNew = isNew
        self.hasCustomLLM = hasCustomLLM
        self.onSave = onSave
        _name = State(initialValue: initial.name)
        _icon = State(initialValue: initial.icon)
        _promptTemplate = State(initialValue: initial.promptTemplate)
        _model = State(initialValue: initial.model)
        _outputStyle = State(initialValue: initial.outputStyle)
        _isPinned = State(initialValue: initial.isPinned)
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !promptTemplate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var overriddenByCustomLLM: Bool {
        initial.target == .text && outputStyle == .oneShot && hasCustomLLM
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isNew ? L10n.t("settings.tools.new_title", "新建自定义工具")
                       : L10n.t("settings.tools.edit_title", "编辑自定义工具"))
                .font(.headline)

            Form {
                TextField(L10n.t("settings.tools.name_label", "名称"), text: $name)

                LabeledContent(L10n.t("settings.tools.icon_label", "图标")) {
                    HStack(spacing: 6) {
                        ForEach(Self.iconChoices, id: \.self) { symbol in
                            Button {
                                icon = symbol
                            } label: {
                                Image(systemName: symbol)
                                    .font(.system(size: 13))
                                    .frame(width: 26, height: 26)
                                    .background(icon == symbol ? Color.accentColor.opacity(0.18) : Color.clear,
                                                in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                    .foregroundStyle(icon == symbol ? Color.accentColor : .primary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if initial.target == .text {
                    Picker(L10n.t("settings.tools.output_style_label", "结果样式"), selection: $outputStyle) {
                        ForEach(ToolOutputStyle.allCases) { style in
                            Text(style.displayName).tag(style)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 3) {
                    Picker(L10n.t("settings.tools.model_label", "AI Mode 模型"), selection: $model) {
                        ForEach(AIModeModel.allCases) { m in
                            Text(m.displayName).tag(m)
                        }
                    }
                    .disabled(overriddenByCustomLLM)
                    if overriddenByCustomLLM {
                        Text(L10n.t("settings.tools.uses_custom_llm_help", "已在「划词与翻译」配置大模型接口，运行此工具时会直接使用你填写的模型"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Toggle(L10n.t("settings.tools.pin_toggle", "常驻工具条"), isOn: $isPinned)

                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.t("settings.tools.prompt_label", "指令内容"))
                        .font(.system(size: 12, weight: .medium))
                    TextEditor(text: $promptTemplate)
                        .font(.system(size: 12.5))
                        .frame(height: 110)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
                        )
                    Text(initial.target == .text
                         ? L10n.t("settings.tools.prompt_hint_text", "可用变量：{selection}（选中文字）、{target_language}（目标语言）。")
                         : L10n.t("settings.tools.prompt_hint_image", "可用变量：{target_language}（目标语言）；图片会随指令一起发送。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button(L10n.t("common.cancel", "取消")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L10n.t("editor.close_save", "保存")) {
                    let saved = ToolDefinition(
                        id: initial.id,
                        name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                        icon: icon,
                        target: initial.target,
                        promptTemplate: promptTemplate.trimmingCharacters(in: .whitespacesAndNewlines),
                        model: model,
                        outputStyle: outputStyle,
                        isBuiltIn: false,
                        isPinned: isPinned
                    )
                    onSave(saved)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
        }
        .padding(18)
        .frame(width: 460, height: 450)
    }
}
