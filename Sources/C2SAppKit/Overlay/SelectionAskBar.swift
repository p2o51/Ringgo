import AppKit
import SwiftUI

/// 圈选完成后的贴身 AI Mode 提问框：出现在选区右下角（空间不够时随工具条整体自动避让），
/// 提交后直接带当前圈选的图片或文字向 Google AI Mode 提问。
struct SelectionAskBar: View {
    let kind: MiniToolbarKind
    var voiceState: ResultVoiceInput.State = .idle
    let reduceEffects: Bool
    var onSubmit: (String) -> Void
    var onVoiceInput: () -> Void

    @State private var question = ""
    @State private var micHovered = false
    @FocusState private var fieldFocused: Bool

    static let width: CGFloat = 316
    static let height: CGFloat = 38

    private var placeholder: String {
        switch kind {
        case .image:
            return L10n.t("selection_ask.placeholder_image", "对这张图提问…")
        case .text:
            return L10n.t("selection_ask.placeholder_text", "对这段文字提问…")
        }
    }

    private var canSubmit: Bool {
        !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var voiceHelp: String {
        switch voiceState {
        case .preparing:
            return L10n.t("voice.preparing_help", "正在打开语音输入（点按取消）")
        case .listening:
            return L10n.t("voice.listening_help", "正在收音（点按停止）")
        default:
            return L10n.t("voice.ask_help", "语音提问（AI Mode）")
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkles")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(fieldFocused ? Color.accentColor : .secondary)

            TextField(placeholder, text: $question)
                .textFieldStyle(.plain)
                .font(.system(size: 13.5))
                .focused($fieldFocused)
                .onSubmit(submit)

            Button(action: onVoiceInput) {
                Group {
                    if voiceState == .preparing {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.62)
                    } else {
                        Image(systemName: "mic.fill")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(
                                voiceState == .listening
                                    ? AnyShapeStyle(Color.red)
                                    : (micHovered ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                            )
                    }
                }
                .frame(width: 24, height: 24)
                .background(
                    Circle().fill(
                        voiceState == .listening
                            ? Color.red.opacity(0.16)
                            : Color.primary.opacity(micHovered ? 0.09 : 0)
                    )
                )
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .onHover { micHovered = $0 }
            .help(voiceHelp)
            .accessibilityLabel(voiceHelp)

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
                fieldFocused ? Color.accentColor.opacity(0.6) : Color(nsColor: .separatorColor),
                lineWidth: fieldFocused ? 1 : 0.5
            )
        )
        .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
        .animation(reduceEffects ? nil : .easeOut(duration: 0.12), value: fieldFocused)
        .onChange(of: kind) { _, _ in
            question = ""
        }
        .onAppear {
            DispatchQueue.main.async { fieldFocused = true }
        }
    }

    private func submit() {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        question = ""
        onSubmit(trimmed)
    }
}
