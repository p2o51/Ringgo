import AppKit
import ApplicationServices
import SwiftUI

/// 设置 › 划词与翻译 的内容(一组 `Section`,由宿主放进自己的 `Form { … }.formStyle(.grouped)`)。
/// 需要环境对象:SettingsStore(热键撞车检查)、AppCoordinator(热键录制时暂停全局热键)。
/// API key 用 SecureField 编辑,只写钥匙串(KeychainSecretStore),不进 UserDefaults。
@MainActor
struct SelectionTranslateSettingsContent: View {
    @EnvironmentObject private var appSettings: SettingsStore
    @ObservedObject private var store = SelectionTranslateSettings.shared

    @State private var axTrusted = AXIsProcessTrusted()
    @State private var googleKey = ""
    @State private var deeplKey = ""
    @State private var llmKey = ""
    @State private var keysLoaded = false

    var body: some View {
        Group {
            triggerSection
            languageSection
            engineSection
            cardsSection
        }
        .onAppear(perform: loadKeys)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            axTrusted = AXIsProcessTrusted()
        }
    }

    // MARK: - 划词

    private var triggerSection: some View {
        Section(L10n.t("lookup.settings.section.trigger", "划词")) {
            Toggle(L10n.t("lookup.settings.hotkey_enabled", "启用划词热键"), isOn: $store.hotkeyEnabled)
            if store.hotkeyEnabled {
                HotkeyRecorderRow(
                    label: L10n.t("lookup.settings.hotkey_label", "划词热键"),
                    helperIdle: L10n.t("lookup.settings.hotkey_caption",
                                       "读取当前 App 里选中的文字,不冻结屏幕;没有选中文字时改为圈选。"),
                    keyCode: $store.hotkeyKeyCode,
                    modifiers: $store.hotkeyModifiers,
                    defaultKeyCode: SelectionTranslateSettings.defaultKeyCode,
                    defaultModifiers: SelectionTranslateSettings.defaultModifiers,
                    resetHelp: L10n.t("lookup.settings.hotkey_reset", "还原为 ⌥S"),
                    conflictCheck: { keyCode, modifiers in
                        if keyCode == appSettings.hotkeyKeyCode && modifiers == appSettings.hotkeyModifiers {
                            return L10n.t("lookup.settings.conflict_capture", "和圈选热键撞了,换一个。")
                        }
                        if keyCode == appSettings.shotHotkeyKeyCode && modifiers == appSettings.shotHotkeyModifiers {
                            return L10n.t("lookup.settings.conflict_shot", "和截图热键撞了,换一个。")
                        }
                        if keyCode == appSettings.recordHotkeyKeyCode && modifiers == appSettings.recordHotkeyModifiers {
                            return L10n.t("settings.hotkey_conflict_record", "和录制热键撞了,换一个。")
                        }
                        return nil
                    })
            }
            VStack(alignment: .leading, spacing: 3) {
                Toggle(L10n.t("lookup.settings.copy_fallback", "读不到时模拟 ⌘C"), isOn: $store.copyFallbackEnabled)
                caption(L10n.t("lookup.settings.copy_fallback_caption",
                               "部分 App(如 Chrome、Electron 应用)不通过辅助功能提供选中文字。开启后会模拟一次 ⌘C 读取,读完立即把剪贴板原样还原。"))
            }
            LabeledContent(L10n.t("lookup.settings.ax_label", "辅助功能权限")) {
                if axTrusted {
                    Label(L10n.t("common.granted", "已授权"), systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else {
                    Button(L10n.t("common.go_authorize", "前往授权…")) {
                        SelectionReader.requestAccessibilityTrust()
                    }
                }
            }
        }
    }

    // MARK: - 语言

    private var languageSection: some View {
        Section(L10n.t("lookup.settings.section.languages", "语言")) {
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.t("lookup.settings.read_languages", "我能读的语言"))
                ForEach(Array(store.readLanguages.enumerated()), id: \.element) { index, code in
                    HStack(spacing: 8) {
                        Text(LanguageCodes.localizedName(code))
                        if index == 0 {
                            Text(L10n.t("lookup.settings.primary", "首选"))
                                .font(.caption2)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.accentColor.opacity(0.18)))
                        }
                        Spacer()
                        if index > 0 {
                            Button {
                                store.readLanguages.move(fromOffsets: IndexSet(integer: index), toOffset: index - 1)
                            } label: { Image(systemName: "arrow.up") }
                                .buttonStyle(.borderless)
                                .help(L10n.t("lookup.settings.move_up", "上移"))
                        }
                        Button {
                            store.readLanguages.remove(at: index)
                        } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                            .disabled(store.readLanguages.count <= 1)
                            .help(L10n.t("lookup.settings.remove", "移除"))
                    }
                }
                Menu(L10n.t("lookup.settings.add_language", "添加语言…")) {
                    ForEach(addableLanguages) { option in
                        Button(option.displayName) { store.readLanguages.append(option.id) }
                    }
                }
                .fixedSize()
                caption(L10n.t("lookup.settings.read_caption",
                               "选中的文字是这些语言时不翻译,只显示搜索;其他语言会在上方多一张翻译卡。"))
            }
            Picker(L10n.t("lookup.settings.target", "翻译成"), selection: $store.targetLanguageOverride) {
                Text(L10n.f("lookup.settings.target_follow", "我能读的第一种语言(%@)",
                            LanguageCodes.localizedName(store.readLanguages.first ?? "en"))).tag("")
                Divider()
                ForEach(targetOptions) { option in
                    Text(option.displayName).tag(option.id)
                }
            }
        }
    }

    private var addableLanguages: [TranslationLanguageOption] {
        let present = Set(store.readLanguages.map(LanguageCodes.normalized))
        return TranslationLanguageOption.menuOptions().filter { !present.contains(LanguageCodes.normalized($0.id)) }
    }

    private var targetOptions: [TranslationLanguageOption] {
        var options = TranslationLanguageOption.menuOptions()
        let selected = store.targetLanguageOverride
        if !selected.isEmpty, !options.contains(where: { $0.id == selected }) {
            options.append(TranslationLanguageOption.option(for: selected))
        }
        return options
    }

    // MARK: - 引擎

    private var engineSection: some View {
        Section(L10n.t("lookup.settings.section.engine", "翻译引擎")) {
            Picker(L10n.t("lookup.settings.engine", "引擎"), selection: $store.engine) {
                ForEach(TranslationEngineKind.allCases) { kind in
                    Text(kind.displayName).tag(kind)
                }
            }
            switch store.engine {
            case .apple:
                if #available(macOS 15.0, *) {
                    caption(L10n.t("lookup.settings.apple_caption",
                                   "在本机离线翻译。某个语言对第一次使用时需要下载模型(卡片里会出现「下载模型」按钮)。"))
                } else {
                    caption(L10n.t("lookup.settings.apple_unavailable",
                                   "Apple 本机翻译需要 macOS 15 或更高版本;当前系统会改用 Google 翻译。"))
                }
            case .google:
                secureKeyField(L10n.t("lookup.settings.google_key", "API Key(可选)"), text: $googleKey, kind: .google)
                caption(L10n.t("lookup.settings.google_caption",
                               "留空 = 使用免费的网页翻译端点;填写 = 使用 Google Cloud Translation 官方 API。"))
            case .deepl:
                secureKeyField("API Key", text: $deeplKey, kind: .deepl)
                caption(L10n.t("lookup.settings.deepl_caption",
                               "以 :fx 结尾的 Key 自动使用 DeepL API Free,其余使用 Pro 端点。"))
            case .llm:
                TextField("Base URL", text: $store.llmBaseURL, prompt: Text(LLMTranslationEngine.defaultBaseURL))
                secureKeyField(L10n.t("lookup.settings.llm_key", "API Key(本地模型可留空)"), text: $llmKey, kind: .llm)
                TextField(L10n.t("lookup.settings.llm_model", "模型"), text: $store.llmModel,
                          prompt: Text(LLMTranslationEngine.defaultModel))
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(L10n.t("lookup.settings.llm_prompt", "提示词"))
                        Spacer()
                        Button(L10n.t("lookup.settings.reset_prompt", "恢复默认")) {
                            store.llmPrompt = LLMTranslationEngine.defaultPrompt
                        }
                        .buttonStyle(.borderless)
                        .disabled(store.llmPrompt == LLMTranslationEngine.defaultPrompt)
                    }
                    TextEditor(text: $store.llmPrompt)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(minHeight: 90, maxHeight: 140)
                        .scrollContentBackground(.hidden)
                        .padding(4)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                    caption(L10n.t("lookup.settings.llm_caption",
                                   "支持任何 OpenAI 兼容接口(OpenAI、DeepSeek、OpenRouter、Ollama、LM Studio…)。{text} = 选中的文字,{target_language} = 目标语言。"))
                }
            case .googleAIMode:
                caption(L10n.t("lookup.settings.ai_mode_caption",
                               "顶部是一张只显示 Google AI 模式回答的翻译卡(约半个窗口高);页面结构认不出时会显示整页。"))
            }
        }
    }

    private func secureKeyField(_ title: String, text: Binding<String>, kind: TranslationEngineKind) -> some View {
        SecureField(title, text: text)
            .textContentType(.password)
            .onChange(of: text.wrappedValue) { _, newValue in
                guard keysLoaded else { return }
                store.setAPIKey(newValue, for: kind)
            }
    }

    private func loadKeys() {
        guard !keysLoaded else { return }
        googleKey = store.apiKey(for: .google)
        deeplKey = store.apiKey(for: .deepl)
        llmKey = store.apiKey(for: .llm)
        DispatchQueue.main.async { keysLoaded = true } // 首次赋值触发的 onChange 不回写钥匙串
    }

    // MARK: - 卡片

    private var cardsSection: some View {
        Section(L10n.t("lookup.settings.section.cards", "结果卡片")) {
            Picker(L10n.t("lookup.settings.search_card", "搜索卡"), selection: $store.searchCard) {
                ForEach(SelectionTranslateSettings.SearchCardKind.allCases) { kind in
                    Text(kind.label).tag(kind)
                }
            }
            Picker(L10n.t("lookup.settings.card_order", "卡片顺序"), selection: $store.cardOrder) {
                ForEach(SelectionTranslateSettings.CardOrder.allCases) { order in
                    Text(order.label).tag(order)
                }
            }
            caption(L10n.t("lookup.settings.cards_caption",
                           "单击卡片标题折叠,双击让它填满窗口;⌘P 钉住,Esc 关闭,⌘C 复制译文。"))
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
