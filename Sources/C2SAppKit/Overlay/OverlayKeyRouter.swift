import AppKit

/// 圈选覆盖层本地键盘事件输入快照（与 `NSEvent` 解耦，便于纯函数单测覆盖所有组合键与输入法边界）。
struct OverlayKeyInput: Equatable {
    let keyCode: UInt16
    let characters: String?
    let charactersIgnoringModifiers: String?
    let modifiers: NSEvent.ModifierFlags
    let isRepeat: Bool

    init(keyCode: UInt16,
         characters: String? = nil,
         charactersIgnoringModifiers: String? = nil,
         modifiers: NSEvent.ModifierFlags = [],
         isRepeat: Bool = false) {
        self.keyCode = keyCode
        self.characters = characters
        self.charactersIgnoringModifiers = charactersIgnoringModifiers
        self.modifiers = modifiers
        self.isRepeat = isRepeat
    }

    init(event: NSEvent) {
        self.keyCode = event.keyCode
        self.characters = event.characters
        self.charactersIgnoringModifiers = event.charactersIgnoringModifiers
        self.modifiers = event.modifierFlags
        self.isRepeat = event.isARepeat
    }
}

/// 圈选覆盖层当前所处的交互与焦点状态。
struct OverlayKeyContext: Equatable {
    let mode: OverlayMode
    /// 是否有可用的命令态目标（未圈选全屏态 OR 已圈选文字/图片态；仅拖拽画笔中为 false）。
    let canRunCommands: Bool
    let imageEditExpanded: Bool
    let voiceActive: Bool
    let voiceEntryEnabled: Bool
    let hasDetailURL: Bool
    let inTextEditor: Bool
    let editorHasMarkedText: Bool
    let editorHasSelection: Bool
    let inWebView: Bool
    let canCopySelection: Bool
}

/// 覆盖层键盘路由结果。
enum OverlayKeyAction: Equatable {
    /// 放行给系统 / 输入框 / WebView（不消费事件）。
    case passthrough
    /// 静默消费（如长按触发的按键重复），避免双次触发或系统蜂鸣。
    case consumeSilent
    /// Esc 分层退场动作。
    case collapseImageEdit
    case stopVoice
    case closeDetail
    case dismiss
    /// 截图模式回车：全屏快门。
    case fireShotFullScreen
    /// ⌘C 复制当前选区文字或图片。
    case copySelection
    /// 选区命令态按空格：开启/停止 AI Mode 语音提问。
    case toggleVoice
    /// 选区命令态按 `1`–`9`（或任意时刻 `⌘1`–`⌘9`）：触发对应序号（0-based）的预设/自定义工具。
    case triggerTool(Int)
    /// 选区命令态按 `Tab` / `Return`：聚焦贴身提问框并消费按键。
    case focusAskBar
    /// 选区命令态直接敲字母或符号：同步聚焦贴身提问框并放行原 `NSEvent`，
    /// 让 AppKit 字段编辑器与中/日文输入法原生接住首键（不吞字、不断拼音）。
    case focusAskBarAndForward
}

/// 覆盖层键盘事件纯路由器：统一管理 Esc 分层、⌘C、空格语音、1–9 预设工具、Tab/回车聚焦与直接打字提问。
enum OverlayKeyRouter {

    private static let keyCodeEscape: UInt16 = 53
    private static let keyCodeReturn: UInt16 = 36
    private static let keyCodeEnter: UInt16 = 76
    private static let keyCodeTab: UInt16 = 48
    private static let keyCodeSpace: UInt16 = 49

    static func route(input: OverlayKeyInput, context: OverlayKeyContext) -> OverlayKeyAction {
        // 1. Esc：若输入框正在中文/日文输入法拼字，优先放行给输入法取消候选栏，不直接关覆盖层。
        if input.keyCode == keyCodeEscape {
            if context.inTextEditor && context.editorHasMarkedText {
                return .passthrough
            }
            if context.mode == .search {
                if context.imageEditExpanded { return .collapseImageEdit }
                if context.voiceActive { return .stopVoice }
                if context.hasDetailURL { return .closeDetail }
            }
            return .dismiss
        }

        // 2. 截图模式：仅回车触发全屏快门，其余放行。
        if context.mode == .shot {
            if input.keyCode == keyCodeReturn || input.keyCode == keyCodeEnter {
                return input.isRepeat ? .consumeSilent : .fireShotFullScreen
            }
            return .passthrough
        }

        let significantMods = input.modifiers.intersection([.command, .control, .option])
        let hasShift = input.modifiers.contains(.shift)

        // 3. ⌘C：输入框有选中文本或焦点在结果网页时归系统复制，否则复制当前圈选文字/图片。
        if significantMods == .command, !hasShift,
           input.charactersIgnoringModifiers?.lowercased() == "c" {
            if context.inTextEditor && context.editorHasSelection {
                return .passthrough
            }
            if context.inWebView {
                return .passthrough
            }
            if context.canCopySelection {
                return .copySelection
            }
            return .passthrough
        }

        // 4. 以下在整屏待命态与选区态均生效（仅正在拖拽画笔中暂停命令路由）。
        guard context.canRunCommands else {
            return .passthrough
        }

        // 4a. ⌘1–⌘9：与 ⌥S 划词浮窗保持一致，即便光标已在提问框内也可直接切工具。
        if significantMods == .command, !hasShift, !context.imageEditExpanded,
           let toolIndex = digitToolIndex(input.charactersIgnoringModifiers) {
            return input.isRepeat ? .consumeSilent : .triggerTool(toolIndex)
        }

        // 4b. 输入框 / 网页 / 图片编辑框聚焦时，一切非命令按键照常输入，绝不拦截。
        guard !context.inTextEditor, !context.inWebView, !context.imageEditExpanded else {
            return .passthrough
        }

        // 带 ⌘ / ⌃ / ⌥ 的系统命令一律放行，不误跳输入框。
        guard significantMods.isEmpty else {
            return .passthrough
        }

        // 5. 选区命令态单键路由：
        // - Space → 语音提问（仅语音入口开启时响应；隐藏时放行，避免误触）
        if context.voiceEntryEnabled, input.keyCode == keyCodeSpace, !hasShift {
            return input.isRepeat ? .consumeSilent : .toggleVoice
        }

        // - 1–9（不带 Shift，Shift+1 = `!` 走直接打字）→ 对应序号的预设/自定义工具
        if !hasShift, let toolIndex = digitToolIndex(input.charactersIgnoringModifiers) {
            return input.isRepeat ? .consumeSilent : .triggerTool(toolIndex)
        }

        // - Tab / Return / Enter → 聚焦贴身提问框（方便输入以数字开头的问题）
        if input.keyCode == keyCodeTab || input.keyCode == keyCodeReturn || input.keyCode == keyCodeEnter {
            return .focusAskBar
        }

        // - 字母 / 符号 / 标点（含 Shift 大写与中文/日文输入法首键）→ 同步聚焦并原样转发给输入框
        let candidateChars = (input.characters?.isEmpty == false)
            ? input.characters
            : input.charactersIgnoringModifiers
        if isTypeToAskCharacter(candidateChars) {
            return .focusAskBarAndForward
        }

        return .passthrough
    }

    /// 将 `"1"`…`"9"` 映射为 0-based 工具下标 `0...8`；其余返回 `nil`。
    static func digitToolIndex(_ characters: String?) -> Int? {
        guard let characters, characters.unicodeScalars.count == 1,
              let scalar = characters.unicodeScalars.first,
              scalar.value >= 0x31, scalar.value <= 0x39 else {
            return nil
        }
        return Int(scalar.value - 0x31)
    }

    /// 判断按键字符是否应触发「直接打字提问」（排除控制字符、空格、以及 AppKit 方向键/功能键私用区）。
    static func isTypeToAskCharacter(_ characters: String?) -> Bool {
        guard let characters, !characters.isEmpty else { return false }
        return characters.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            if v <= 0x20 || v == 0x7F { return false }
            if (0xF700...0xF8FF).contains(v) { return false }
            return true
        }
    }
}
