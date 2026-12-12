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

/// 统一「工具（Tool）」数据模型：每个非普通搜索/复制的动作 = 一条预设或自定义 Prompt + 模型配置。
public struct ToolDefinition: Codable, Equatable, Identifiable, Sendable {
    public static let builtInTextTranslateID = "builtin.text.translate"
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
    public let isBuiltIn: Bool
    public var isPinned: Bool

    public init(id: String = UUID().uuidString,
                name: String,
                icon: String = "sparkles",
                target: ToolTargetKind,
                promptTemplate: String,
                model: AIModeModel = .default,
                isBuiltIn: Bool = false,
                isPinned: Bool = true) {
        self.id = id
        self.name = name
        self.icon = icon
        self.target = target
        self.promptTemplate = promptTemplate
        self.model = model
        self.isBuiltIn = isBuiltIn
        self.isPinned = isPinned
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
            isBuiltIn: false,
            isPinned: true
        )
    }
}
