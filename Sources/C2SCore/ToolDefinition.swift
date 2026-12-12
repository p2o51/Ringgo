import Foundation

/// 统一「工具」适用内容类型：文字与图片严格隔离。
public enum ToolTargetKind: String, Codable, CaseIterable, Sendable, Identifiable {
    case text
    case image

    public var id: String { rawValue }
}

/// Google AI Mode 模型档位。
public enum AIModeModel: String, Codable, CaseIterable, Sendable, Identifiable {
    case `default`
    case hydrogen
    case neon
    case carbon

    public var id: String { rawValue }
}

/// 工具结果呈现方式：
/// - `oneShot`：一次性结果框（翻译、解释、总结、润色等无需多轮追问的 Prompt 型工具，无 AI Mode 杂音）
/// - `aiMode`：完整 AI Mode（可视化图表、Nano Banana 改图、或需要继续讨论的任务）
public enum ToolOutputStyle: String, Codable, CaseIterable, Sendable, Identifiable {
    case oneShot
    case aiMode

    public var id: String { rawValue }
}

/// 统一「工具（Tool）」数据模型：每个非普通搜索/复制的动作 = 一条预设或自定义指令 + 呈现方式 + 模型配置。
public struct ToolDefinition: Codable, Equatable, Identifiable, Sendable {
    public static let builtInTextTranslateID = "builtin.text.translate"
    public static let builtInTextExplainID = "builtin.text.explain"
    public static let builtInTextSummarizeID = "builtin.text.summarize"
    public static let builtInTextPolishID = "builtin.text.polish"
    public static let builtInTextVisualizeID = "builtin.text.visualize"
    public static let builtInImageTranslateID = "builtin.image.translate"
    public static let builtInImageVisualizeID = "builtin.image.visualize"
    public static let builtInImageEditID = "builtin.image.edit"

    public let id: String
    public var name: String
    public var icon: String
    public var target: ToolTargetKind
    public var promptTemplate: String
    public var model: AIModeModel
    public var outputStyle: ToolOutputStyle
    public let isBuiltIn: Bool
    public var isPinned: Bool

    public init(id: String = UUID().uuidString,
                name: String,
                icon: String = "sparkles",
                target: ToolTargetKind,
                promptTemplate: String,
                model: AIModeModel = .default,
                outputStyle: ToolOutputStyle? = nil,
                isBuiltIn: Bool = false,
                isPinned: Bool = true) {
        self.id = id
        self.name = name
        self.icon = icon
        self.target = target
        self.promptTemplate = promptTemplate
        self.model = model
        self.outputStyle = outputStyle ?? (target == .text ? .oneShot : .aiMode)
        self.isBuiltIn = isBuiltIn
        self.isPinned = isPinned
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, icon, target, promptTemplate, model, outputStyle, isBuiltIn, isPinned
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        icon = try c.decode(String.self, forKey: .icon)
        target = try c.decode(ToolTargetKind.self, forKey: .target)
        promptTemplate = try c.decode(String.self, forKey: .promptTemplate)
        model = try c.decodeIfPresent(AIModeModel.self, forKey: .model) ?? .default
        outputStyle = try c.decodeIfPresent(ToolOutputStyle.self, forKey: .outputStyle)
            ?? (target == .text ? .oneShot : .aiMode)
        isBuiltIn = try c.decodeIfPresent(Bool.self, forKey: .isBuiltIn) ?? false
        isPinned = try c.decodeIfPresent(Bool.self, forKey: .isPinned) ?? true
    }

    /// 展开 Prompt 模板：支持 `{selection}` 和 `{target_language}` 变量。
    /// 若文字工具模板未显式包含 `{selection}` 且存在选中文字，则自动附在文末，避免用户忘写占位符导致上下文丢失。
    public func renderPrompt(selection: String, targetLanguage: String) -> String {
        let trimmedSelection = selection.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSelectionPlaceholder = promptTemplate.contains("{selection}")
        var rendered = promptTemplate
            .replacingOccurrences(of: "{target_language}", with: targetLanguage)
            .replacingOccurrences(of: "{selection}", with: trimmedSelection)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if target == .text, !hasSelectionPlaceholder, !trimmedSelection.isEmpty {
            rendered = rendered.isEmpty ? trimmedSelection : "\(rendered)\n\n\(trimmedSelection)"
        }
        return rendered
    }

    /// 基于当前工具（含内置工具）派生一份可自由编辑的自定义副本。
    public func duplicateAsCustom(id: String = UUID().uuidString,
                                  copySuffix: String = " Copy") -> ToolDefinition {
        ToolDefinition(
            id: id,
            name: name + copySuffix,
            icon: icon,
            target: target,
            promptTemplate: promptTemplate,
            model: model,
            outputStyle: outputStyle,
            isBuiltIn: false,
            isPinned: true
        )
    }
}
