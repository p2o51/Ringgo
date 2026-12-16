import AppKit
import SwiftUI

/// 圈选完成后的贴身 AI Mode 提问框：出现在选区右下角（空间不够时随工具条整体自动避让），
/// 默认保持命令态不抢焦点（让空格语音、1–9 工具键立即可用）；
/// 用户按 Tab / 回车、点击输入框、或直接敲字母即可原生聚焦并提问（完整支持中/日文输入法首键）。
struct SelectionAskBar: View {
    let kind: MiniToolbarKind
    @ObservedObject var toolbarState: OverlayToolbarState
    var voiceState: ResultVoiceInput.State = .idle
    let reduceEffects: Bool
    var onSubmit: (String) -> Void
    var onVoiceInput: () -> Void

    @State private var question = ""
    @State private var micHovered = false

    static let width: CGFloat = 352
    static let height: CGFloat = 38

    private var isFocused: Bool { toolbarState.askFieldFocused }

    private var placeholder: String {
        switch (kind, isFocused) {
        case (.image, false):
            return L10n.t("selection_ask.placeholder_image_cmd", "对这张图提问（Tab 聚焦）…")
        case (.text, false):
            return L10n.t("selection_ask.placeholder_text_cmd", "对这段文字提问（Tab 聚焦）…")
        case (.image, true):
            return L10n.t("selection_ask.placeholder_image", "对这张图提问…")
        case (.text, true):
            return L10n.t("selection_ask.placeholder_text", "对这段文字提问…")
        }
    }

    private var canSubmit: Bool {
        !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var showSpaceHint: Bool {
        !isFocused && voiceState != .preparing && voiceState != .listening
    }

    private var voiceHelp: String {
        switch voiceState {
        case .preparing:
            return L10n.t("voice.preparing_help", "正在打开语音输入（点按取消）")
        case .listening:
            return L10n.t("voice.listening_help", "正在收音（点按停止）")
        default:
            return showSpaceHint
                ? L10n.t("voice.ask_space_help", "语音提问（按空格开始，AI Mode）")
                : L10n.t("voice.ask_help", "语音提问（AI Mode）")
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkles")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isFocused ? Color.accentColor : .secondary)

            OverlayAskNSTextField(
                text: $question,
                placeholder: placeholder,
                onRegister: { field in
                    toolbarState.askTextField = field
                },
                onUnregister: { field in
                    if toolbarState.askTextField === field {
                        toolbarState.askTextField = nil
                        toolbarState.askFieldFocused = false
                    }
                },
                onFocusChanged: { focused in
                    if toolbarState.askFieldFocused != focused {
                        toolbarState.askFieldFocused = focused
                    }
                },
                onSubmit: submit
            )
            .frame(maxWidth: .infinity)

            if ResultVoiceInput.isUIEnabled {
                Button(action: onVoiceInput) {
                    HStack(spacing: 4) {
                        if voiceState == .preparing {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.62)
                                .frame(width: 14, height: 14)
                        } else {
                            Image(systemName: "mic.fill")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(
                                    voiceState == .listening
                                        ? AnyShapeStyle(Color.red)
                                        : (micHovered ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                                )
                        }
                        if showSpaceHint {
                            Text(L10n.t("voice.space_badge", "空格"))
                                .font(.system(size: 10, weight: .medium, design: .rounded))
                                .foregroundStyle(micHovered ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                        }
                    }
                    .padding(.horizontal, showSpaceHint ? 7 : 0)
                    .frame(minWidth: 24, minHeight: 24)
                    .background(
                        Capsule().fill(
                            voiceState == .listening
                                ? Color.red.opacity(0.16)
                                : (showSpaceHint
                                   ? Color.primary.opacity(micHovered ? 0.11 : 0.06)
                                   : Color.primary.opacity(micHovered ? 0.09 : 0))
                        )
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .onHover { micHovered = $0 }
                .help(voiceHelp)
                .accessibilityLabel(voiceHelp)
            }

            Button(action: submit) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(canSubmit ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.tertiary))
            }
            .buttonStyle(.plain)
            .disabled(!canSubmit)
            .help(L10n.t("selection_ask.submit_help", "发送提问（⏎）"))
            .accessibilityLabel(L10n.t("selection_ask.submit_a11y", "发送提问"))
        }
        .padding(.horizontal, 12)
        .frame(width: Self.width, height: Self.height)
        .toolbarGlass(in: Capsule())
        .overlay(
            Capsule().strokeBorder(
                isFocused ? Color.accentColor.opacity(0.6) : Color(nsColor: .separatorColor),
                lineWidth: isFocused ? 1 : 0.5
            )
        )
        .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
        .animation(reduceEffects ? nil : .easeOut(duration: 0.12), value: isFocused)
        .animation(reduceEffects ? nil : .easeOut(duration: 0.12), value: showSpaceHint)
        .onChange(of: kind) { _, _ in
            question = ""
        }
    }

    private func submit() {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        question = ""
        onSubmit(trimmed)
    }
}

// MARK: - 原生 NSTextField 桥接（支持覆盖层事件监听器同步聚焦 + 中/日文输入法首键直通）

final class AskFocusableTextField: NSTextField {
    var onFocusChanged: ((Bool) -> Void)?

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentEditor() != nil else { return }
                self.onFocusChanged?(true)
            }
        }
        return ok
    }

    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        DispatchQueue.main.async { [weak self] in
            self?.onFocusChanged?(false)
        }
    }
}

struct OverlayAskNSTextField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    var fontSize: CGFloat = 13.5
    let onRegister: (NSTextField) -> Void
    let onUnregister: (NSTextField) -> Void
    let onFocusChanged: (Bool) -> Void
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> AskFocusableTextField {
        let field = AskFocusableTextField()
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: fontSize)
        field.textColor = .labelColor
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.lineBreakMode = .byTruncatingHead
        field.setContentHuggingPriority(.defaultHigh, for: .vertical)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        field.onFocusChanged = { [weak coordinator = context.coordinator] focused in
            coordinator?.parent.onFocusChanged(focused)
        }
        applyPlaceholder(placeholder, to: field)
        field.stringValue = text
        onRegister(field)
        return field
    }

    func updateNSView(_ nsView: AskFocusableTextField, context: Context) {
        context.coordinator.parent = self
        nsView.onFocusChanged = { [weak coordinator = context.coordinator] focused in
            coordinator?.parent.onFocusChanged(focused)
        }
        if nsView.font?.pointSize != fontSize {
            nsView.font = .systemFont(ofSize: fontSize)
        }
        onRegister(nsView)
        applyPlaceholder(placeholder, to: nsView)

        // 若输入法正在拼字（marked text），绝不覆写非空 stringValue，避免打断中文/日文候选词；
        // 但提交或切换选区类型将 text 置空时仍需同步清空输入框。
        let editor = nsView.currentEditor() as? NSTextView
        let isComposing = editor?.hasMarkedText() == true
        if text.isEmpty {
            if !nsView.stringValue.isEmpty {
                editor?.unmarkText()
                nsView.stringValue = ""
            }
        } else if !isComposing, nsView.stringValue != text {
            nsView.stringValue = text
        }
    }

    static func dismantleNSView(_ nsView: AskFocusableTextField, coordinator: Coordinator) {
        coordinator.parent.onUnregister(nsView)
    }

    private func applyPlaceholder(_ string: String, to field: NSTextField) {
        if field.placeholderAttributedString?.string == string { return }
        field.placeholderAttributedString = NSAttributedString(
            string: string,
            attributes: [
                .font: NSFont.systemFont(ofSize: fontSize),
                .foregroundColor: NSColor.placeholderTextColor
            ]
        )
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: OverlayAskNSTextField

        init(parent: OverlayAskNSTextField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            let value = field.stringValue
            if parent.text != value {
                parent.text = value
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                guard !textView.hasMarkedText() else { return false }
                parent.onSubmit()
                return true
            }
            return false
        }
    }
}
