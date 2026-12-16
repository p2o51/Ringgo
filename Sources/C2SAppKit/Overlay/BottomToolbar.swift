import AppKit
import SwiftUI

/// 底部工具条 v3：
/// 左 = 玻璃搜索药丸(放大镜 / 编辑标签 + 原生输入框 + 语音麦克风),右 = 独立圆形整屏翻译按钮。
/// 默认保持命令态不抢焦点，与圈选态规则完全统一：
/// 空格语音问整屏、1–9 跑整屏图片工具、Tab/回车聚焦、直接敲字母即对整屏提问（原生支持中/日文输入法首键）。
struct BottomToolbar: View {
    let containerWidth: CGFloat
    @ObservedObject var toolbarState: OverlayToolbarState
    let languages: [TranslationLanguageOption]
    let currentTarget: TranslationLanguageOption
    let isSessionLanguageOverridden: Bool
    let translationAvailable: Bool
    var voiceState: ResultVoiceInput.State = .idle
    let reduceEffects: Bool
    var onSubmitQuestion: (String) -> Void
    var onSubmitScreenEdit: (String) -> Void
    var onPickTarget: (TranslationLanguageOption) -> Void
    var onSetDefaultTarget: ((TranslationLanguageOption) -> Void)?
    var onTranslate: () -> Void
    var onVoiceInput: () -> Void

    @State private var question = ""
    @State private var micHovered = false
    @State private var menuVisible = false
    @State private var hideTask: Task<Void, Never>?

    private static let barHeight: CGFloat = 52

    private var isFocused: Bool { toolbarState.bottomFieldFocused }
    private var isEditingScreen: Bool { toolbarState.fullScreenEditMode }

    private var pillWidth: CGFloat {
        max(300, min(500, containerWidth - 220))
    }

    private var canSubmit: Bool {
        !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var showSpaceHint: Bool {
        !isFocused && !isEditingScreen && voiceState != .preparing && voiceState != .listening
    }

    private var placeholder: String {
        if isEditingScreen {
            return L10n.t("bottombar.edit_placeholder", "描述要怎么改这张全屏截图…")
        }
        return isFocused
            ? L10n.t("bottombar.search_placeholder", "搜索屏幕内容，或直接提问…")
            : L10n.t("bottombar.search_placeholder_cmd", "直接打字对整屏提问（Tab 聚焦）…")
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
        // 菜单挂在工具条整体的右上方(ZStack 底对齐 + 底部内边距把它顶上去);
        // alignmentGuide 方案在 transition 下会失效朝下开,弃用。
        ZStack(alignment: .bottomTrailing) {
            HStack(alignment: .center, spacing: 14) {
                searchPill
                translateButton
            }
            if menuVisible {
                languageMenu
                    .padding(.bottom, Self.barHeight + 8)
                    .transition(reduceEffects
                                ? .opacity
                                : .opacity.combined(with: .scale(scale: 0.96, anchor: .bottom)))
            }
        }
        .animation(reduceEffects ? .easeInOut(duration: 0.15)
                                 : .spring(response: 0.28, dampingFraction: 0.82),
                   value: menuVisible)
        .onDisappear { hideTask?.cancel() }
    }

    // MARK: - 搜索药丸

    private var searchPill: some View {
        HStack(spacing: 10) {
            if isEditingScreen {
                Button {
                    toolbarState.fullScreenEditMode = false
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "wand.and.stars")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text(L10n.t("common.edit", "编辑"))
                            .font(.system(size: 12, weight: .semibold))
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .opacity(0.75)
                    }
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
                .help(L10n.t("common.cancel", "取消"))
            } else {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(isFocused ? Color.accentColor : .secondary)
            }

            OverlayAskNSTextField(
                text: $question,
                placeholder: placeholder,
                fontSize: 15,
                onRegister: { field in
                    toolbarState.bottomAskTextField = field
                },
                onUnregister: { field in
                    if toolbarState.bottomAskTextField === field {
                        toolbarState.bottomAskTextField = nil
                        toolbarState.bottomFieldFocused = false
                    }
                },
                onFocusChanged: { focused in
                    if toolbarState.bottomFieldFocused != focused {
                        toolbarState.bottomFieldFocused = focused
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
                                .scaleEffect(0.7)
                                .frame(width: 16, height: 16)
                        } else {
                            Image(systemName: "mic.fill")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(
                                    voiceState == .listening
                                        ? AnyShapeStyle(Color.red)
                                        : (micHovered ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                                )
                        }
                        if showSpaceHint {
                            Text(L10n.t("voice.space_badge", "空格"))
                                .font(.system(size: 10.5, weight: .medium, design: .rounded))
                                .foregroundStyle(micHovered ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                        }
                    }
                    .padding(.horizontal, showSpaceHint ? 8 : 0)
                    .frame(minWidth: 28, minHeight: 28)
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
            if canSubmit {
                Button(action: submit) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
                .help(L10n.t("selection_ask.submit_help", "发送提问（⏎）"))
                .accessibilityLabel(L10n.t("selection_ask.submit_a11y", "发送提问"))
                .transition(.scale(scale: 0.85).combined(with: .opacity))
            }
        }
        .padding(.horizontal, 16)
        .frame(width: pillWidth, height: Self.barHeight)
        .toolbarGlass(in: Capsule())
        .overlay(
            Capsule().strokeBorder(
                isFocused ? Color.accentColor.opacity(0.6) : Color(nsColor: .separatorColor),
                lineWidth: isFocused ? 1 : 0.5
            )
        )
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
        .animation(reduceEffects ? nil : .easeOut(duration: 0.14), value: canSubmit)
        .animation(reduceEffects ? nil : .easeOut(duration: 0.12), value: isFocused)
        .animation(reduceEffects ? nil : .easeOut(duration: 0.12), value: isEditingScreen)
    }

    private func submit() {
        let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let editing = isEditingScreen
        question = ""
        if editing {
            toolbarState.fullScreenEditMode = false
            onSubmitScreenEdit(text)
        } else {
            onSubmitQuestion(text)
        }
    }

    // MARK: - 圆形翻译按钮(参考图的独立圆钮形态)

    private var translateButton: some View {
        Button(action: onTranslate) {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: "translate")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(translationAvailable ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
                    .frame(width: Self.barHeight, height: Self.barHeight)
                if translationAvailable {
                    Text("1")
                        .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 15, minHeight: 15)
                        .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .offset(x: -7, y: -6)
                        .opacity(isFocused ? 0.25 : 0.9)
                }
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .toolbarGlass(in: Circle())
        .overlay(Circle().strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
        .disabled(!translationAvailable)
        .help(translationAvailable
              ? L10n.f("bottombar.translate_help_key", "翻译整屏（%@，按 1）；悬停可切换目标语言", currentTarget.displayName)
              : L10n.t("common.needs_macos15", "需要 macOS 15 或更高版本"))
        .accessibilityLabel(L10n.f("bottombar.translate_a11y", "翻译整屏为%@", currentTarget.displayName))
        .onHover(perform: hoverChanged)
    }

    // MARK: - 语言菜单(hover 弹出)

    private var languageMenu: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(languages.prefix(8)) { option in
                languageRow(option)
            }
            if languages.count > 8 {
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(languages.dropFirst(8))) { option in
                            languageRow(option)
                        }
                    }
                }
                .frame(maxHeight: 120)
            }
            if isSessionLanguageOverridden, let onSetDefaultTarget {
                Divider()
                BottomToolbarMenuRow(action: {
                    onSetDefaultTarget(currentTarget)
                    menuVisible = false
                }) {
                    HStack(spacing: 6) {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                        Text(L10n.f("bottombar.set_default_lang", "将「%@」设为默认", currentTarget.displayName))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                }
            }
        }
        .padding(6)
        .frame(width: 200)
        .toolbarGlass(in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.2), radius: 14, y: 6)
        .onHover(perform: hoverChanged)
    }

    private func languageRow(_ option: TranslationLanguageOption) -> some View {
        BottomToolbarMenuRow(action: {
            onPickTarget(option)
            menuVisible = false
        }) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .semibold))
                    .opacity(option.id == currentTarget.id ? 1 : 0)
                Text(option.displayName)
                    .font(.system(size: 13))
                Spacer(minLength: 0)
            }
        }
    }

    private func hoverChanged(_ hovering: Bool) {
        guard translationAvailable else { return }
        hideTask?.cancel()
        if hovering {
            menuVisible = true
        } else {
            // 离开宽限:给指针跨过按钮与菜单之间的空隙留时间
            hideTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 180_000_000)
                guard !Task.isCancelled else { return }
                menuVisible = false
            }
        }
    }
}

private struct BottomToolbarMenuRow<Content: View>: View {
    let action: () -> Void
    @ViewBuilder let content: () -> Content
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            content()
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(hovered ? 0.09 : 0)))
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}
