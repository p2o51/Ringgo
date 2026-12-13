import Foundation
import C2SCore

/// 统一工具清单持久化存储：内置工具受保护不可删改（可改模型/置顶/复制为自定义），
/// 自定义文字与图片 Prompt 持久化至 UserDefaults。
@MainActor
public final class ToolsStore: ObservableObject {

    public struct BuiltInOverride: Codable, Equatable {
        public var model: AIModeModel
        public var isPinned: Bool
    }

    private enum Keys {
        static let customTools = "c2s.customTools"
        static let builtInOverrides = "c2s.builtInToolOverrides"
    }

    @Published public private(set) var customTools: [ToolDefinition] = []
    @Published public private(set) var builtInOverrides: [String: BuiltInOverride] = [:]

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        load()
    }

    /// 按内容类型返回全部工具（内置工具在前，自定义工具在后）。
    public func tools(for target: ToolTargetKind) -> [ToolDefinition] {
        builtInTools(for: target) + customTools.filter { $0.target == target }
    }

    /// 返回用户置顶的自定义工具 + 除翻译/可视化之外的置顶内置文字工具（用于选区迷你工具条与编辑器芯片栏）。
    public func pinnedCustomTools(for target: ToolTargetKind) -> [ToolDefinition] {
        let extraBuiltIns: [ToolDefinition]
        if target == .text {
            let coreIDs: Set<String> = [ToolDefinition.builtInTextTranslateID, ToolDefinition.builtInTextVisualizeID]
            extraBuiltIns = builtInTools(for: .text).filter { !coreIDs.contains($0.id) && $0.isPinned }
        } else {
            extraBuiltIns = []
        }
        return extraBuiltIns + customTools.filter { $0.target == target && $0.isPinned }
    }

    /// 返回收进「⋯」溢出菜单的工具（未置顶的扩展内置文字工具 + 未置顶自定义工具）。
    public func overflowCustomTools(for target: ToolTargetKind) -> [ToolDefinition] {
        let extraBuiltIns: [ToolDefinition]
        if target == .text {
            let coreIDs: Set<String> = [ToolDefinition.builtInTextTranslateID, ToolDefinition.builtInTextVisualizeID]
            extraBuiltIns = builtInTools(for: .text).filter { !coreIDs.contains($0.id) && !$0.isPinned }
        } else {
            extraBuiltIns = []
        }
        return extraBuiltIns + customTools.filter { $0.target == target && !$0.isPinned }
    }

    /// 供划词一次性结果框使用的全部一次性文字工具（翻译 + 解释 / 总结 / 润色 + 自定义一次性文字工具）。
    public func oneShotTextTools() -> [ToolDefinition] {
        tools(for: .text).filter { $0.outputStyle == .oneShot }
    }

    public func tool(id: String) -> ToolDefinition? {
        if let builtIn = (builtInTools(for: .text) + builtInTools(for: .image)).first(where: { $0.id == id }) {
            return builtIn
        }
        return customTools.first(where: { $0.id == id })
    }

    public func builtInTools(for target: ToolTargetKind) -> [ToolDefinition] {
        let base: [ToolDefinition]
        switch target {
        case .text:
            base = [
                ToolDefinition(
                    id: ToolDefinition.builtInTextTranslateID,
                    name: L10n.t("common.translate", "翻译"),
                    icon: "translate",
                    target: .text,
                    promptTemplate: L10n.t("tools.template.translate_text", "将下面的文字翻译成{target_language}，只输出译文：\n\n{selection}"),
                    model: .default,
                    outputStyle: .oneShot,
                    isBuiltIn: true,
                    isPinned: true
                ),
                ToolDefinition(
                    id: ToolDefinition.builtInTextExplainID,
                    name: L10n.t("tools.builtin.explain", "解释"),
                    icon: "lightbulb",
                    target: .text,
                    promptTemplate: L10n.t("tools.template.explain_text", "用{target_language}简明解释下面的内容，直奔要点，不要寒暄：\n\n{selection}"),
                    model: .default,
                    outputStyle: .oneShot,
                    isBuiltIn: true,
                    isPinned: true
                ),
                ToolDefinition(
                    id: ToolDefinition.builtInTextSummarizeID,
                    name: L10n.t("tools.builtin.summarize", "总结"),
                    icon: "list.bullet.rectangle",
                    target: .text,
                    promptTemplate: L10n.t("tools.template.summarize_text", "用{target_language}提炼下面内容的核心要点（3–5 条以内）：\n\n{selection}"),
                    model: .default,
                    outputStyle: .oneShot,
                    isBuiltIn: true,
                    isPinned: true
                ),
                ToolDefinition(
                    id: ToolDefinition.builtInTextPolishID,
                    name: L10n.t("tools.builtin.polish", "润色"),
                    icon: "wand.and.rays",
                    target: .text,
                    promptTemplate: L10n.t("tools.template.polish_text", "润色下面的文字，让表达更自然清晰，保持原意并只输出修改后的正文：\n\n{selection}"),
                    model: .default,
                    outputStyle: .oneShot,
                    isBuiltIn: true,
                    isPinned: false
                ),
                ToolDefinition(
                    id: ToolDefinition.builtInTextVisualizeID,
                    name: L10n.t("common.visualize", "可视化"),
                    icon: "chart.bar.xaxis",
                    target: .text,
                    promptTemplate: L10n.t("tools.template.visualize_text",
                                           "请可视化下面的内容:适合数据或结构就生成可视化图表(信息图/流程图/对比表等),更适合画面就用 nano banana 生成一张图片:\n\n{selection}"),
                    model: .default,
                    outputStyle: .aiMode,
                    isBuiltIn: true,
                    isPinned: true
                ),
            ]
        case .image:
            base = [
                ToolDefinition(
                    id: ToolDefinition.builtInImageTranslateID,
                    name: L10n.t("common.translate", "翻译"),
                    icon: "translate",
                    target: .image,
                    promptTemplate: L10n.t("tools.template.translate_image",
                                           "请把这张图片里的所有文字翻译成{target_language},按原文的结构和顺序输出译文。"),
                    model: .default,
                    outputStyle: .aiMode,
                    isBuiltIn: true,
                    isPinned: true
                ),
                ToolDefinition(
                    id: ToolDefinition.builtInImageVisualizeID,
                    name: L10n.t("common.visualize", "可视化"),
                    icon: "chart.bar.xaxis",
                    target: .image,
                    promptTemplate: L10n.t("tools.template.visualize_image",
                                           "请可视化这张图片的内容:适合数据或结构就生成可视化图表(信息图/流程图/对比表等),更适合画面就用 nano banana 生成一张新图片来呈现。"),
                    model: .default,
                    outputStyle: .aiMode,
                    isBuiltIn: true,
                    isPinned: true
                ),
                ToolDefinition(
                    id: ToolDefinition.builtInImageEditID,
                    name: L10n.t("common.edit", "编辑"),
                    icon: "wand.and.stars",
                    target: .image,
                    promptTemplate: L10n.t("tools.template.edit_image",
                                           "请用 nano banana 编辑这张图片,直接生成编辑后的图片。编辑要求:{selection}"),
                    model: .default,
                    outputStyle: .aiMode,
                    isBuiltIn: true,
                    isPinned: true
                ),
            ]
        }
        return base.map { item in
            guard let override = builtInOverrides[item.id] else { return item }
            var copy = item
            copy.model = override.model
            copy.isPinned = override.isPinned
            return copy
        }
    }

    public func setModel(_ model: AIModeModel, for id: String) {
        if let idx = customTools.firstIndex(where: { $0.id == id }) {
            customTools[idx].model = model
            saveCustomTools()
            return
        }
        var current = builtInOverrides[id] ?? BuiltInOverride(model: .default, isPinned: true)
        current.model = model
        builtInOverrides[id] = current
        saveBuiltInOverrides()
    }

    public func setPinned(_ pinned: Bool, for id: String) {
        if let idx = customTools.firstIndex(where: { $0.id == id }) {
            customTools[idx].isPinned = pinned
            saveCustomTools()
            return
        }
        var current = builtInOverrides[id] ?? BuiltInOverride(model: .default, isPinned: true)
        current.isPinned = pinned
        builtInOverrides[id] = current
        saveBuiltInOverrides()
    }

    public func addCustomTool(_ tool: ToolDefinition) {
        var custom = tool
        if custom.isBuiltIn {
            custom = custom.duplicateAsCustom(copySuffix: "")
        }
        customTools.append(custom)
        saveCustomTools()
    }

    public func updateCustomTool(_ tool: ToolDefinition) {
        guard !tool.isBuiltIn,
              let idx = customTools.firstIndex(where: { $0.id == tool.id }) else { return }
        customTools[idx] = tool
        saveCustomTools()
    }

    public func deleteCustomTool(id: String) {
        customTools.removeAll { $0.id == id && !$0.isBuiltIn }
        saveCustomTools()
    }

    @discardableResult
    public func duplicateAsCustom(id: String) -> ToolDefinition? {
        guard let source = tool(id: id) else { return nil }
        let suffix = L10n.t("tools.copy_suffix", "（副本）")
        let duplicate = source.duplicateAsCustom(copySuffix: suffix)
        customTools.append(duplicate)
        saveCustomTools()
        return duplicate
    }

    private func load() {
        if let data = defaults.data(forKey: Keys.customTools),
           let decoded = try? JSONDecoder().decode([ToolDefinition].self, from: data) {
            customTools = decoded.filter { !$0.isBuiltIn }
        }
        if let data = defaults.data(forKey: Keys.builtInOverrides),
           let decoded = try? JSONDecoder().decode([String: BuiltInOverride].self, from: data) {
            builtInOverrides = decoded
        }
    }

    private func saveCustomTools() {
        if let data = try? JSONEncoder().encode(customTools) {
            defaults.set(data, forKey: Keys.customTools)
        }
    }

    private func saveBuiltInOverrides() {
        if let data = try? JSONEncoder().encode(builtInOverrides) {
            defaults.set(data, forKey: Keys.builtInOverrides)
        }
    }
}

public extension ToolDefinition {
    /// 设置列表里展示给用户的精简说明（内置工具显示直白人话，不再裸露 `{selection}` 模板代码）。
    var humanSubtitle: String {
        switch id {
        case ToolDefinition.builtInTextTranslateID:
            return L10n.t("tools.subtitle.translate_text", "将选中文字译为默认目标语言")
        case ToolDefinition.builtInTextExplainID:
            return L10n.t("tools.subtitle.explain_text", "直奔要点，简明解释选中内容")
        case ToolDefinition.builtInTextSummarizeID:
            return L10n.t("tools.subtitle.summarize_text", "用 3–5 条概括核心内容")
        case ToolDefinition.builtInTextPolishID:
            return L10n.t("tools.subtitle.polish_text", "保持原意，让表达更自然清晰")
        case ToolDefinition.builtInTextVisualizeID:
            return L10n.t("tools.subtitle.visualize_text", "生成图表、流程图或配图")
        case ToolDefinition.builtInImageTranslateID:
            return L10n.t("tools.subtitle.translate_image", "按原结构翻译图片中的文字")
        case ToolDefinition.builtInImageVisualizeID:
            return L10n.t("tools.subtitle.visualize_image", "将图片内容重绘为图表或新画面")
        case ToolDefinition.builtInImageEditID:
            return L10n.t("tools.subtitle.edit_image", "用一句话指令直接修改图片")
        default:
            return promptTemplate
        }
    }
}

public extension ToolOutputStyle {
    var displayName: String {
        switch self {
        case .oneShot: return L10n.t("tools.output.one_shot", "一次性结果框")
        case .aiMode: return L10n.t("tools.output.ai_mode", "AI Mode 讨论")
        }
    }
}

public extension AIModeModel {
    var displayName: String {
        switch self {
        case .default: return L10n.t("tools.model.default", "默认（4 Hydrogen）")
        case .hydrogen: return L10n.t("tools.model.hydrogen", "4 Hydrogen（日常）")
        case .neon: return L10n.t("tools.model.neon", "4 Neon（深入分析）")
        case .carbon: return L10n.t("tools.model.carbon", "4 Carbon（复杂任务）")
        }
    }

    var shortLabel: String {
        switch self {
        case .default: return "Hydrogen"
        case .hydrogen: return "Hydrogen"
        case .neon: return "Neon"
        case .carbon: return "Carbon"
        }
    }
}
