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
                                       "选中文字后按，弹出结果框；没选文字时直接进入圈选。"),
                    keyCode: $store.hotkeyKeyCode,
                    modifiers: $store.hotkeyModifiers,
                    defaultKeyCode: SelectionTranslateSettings.defaultKeyCode,
                    defaultModifiers: SelectionTranslateSettings.defaultModifiers,
                    resetHelp: L10n.t("lookup.settings.hotkey_reset", "还原为 ⌥S"),
                    conflictCheck: { keyCode, modifiers in
                        if keyCode == appSettings.hotkeyKeyCode && modifiers == appSettings.hotkeyModifiers {
                            return L10n.t("lookup.settings.conflict_capture", "与圈选热键重复，请更换。")
                        }
                        if keyCode == appSettings.shotHotkeyKeyCode && modifiers == appSettings.shotHotkeyModifiers {
                            return L10n.t("lookup.settings.conflict_shot", "与截图热键重复，请更换。")
                        }
                        if keyCode == appSettings.recordHotkeyKeyCode && modifiers == appSettings.recordHotkeyModifiers {
                            return L10n.t("settings.hotkey_conflict_record", "与录屏热键重复，请更换。")
                        }
                        return nil
                    })
            }
            VStack(alignment: .leading, spacing: 3) {
                Toggle(L10n.t("lookup.settings.copy_fallback", "读不到选中文字时，临时复制一下"), isOn: $store.copyFallbackEnabled)
                caption(L10n.t("lookup.settings.copy_fallback_caption",
                               "有些应用（如 Chrome）不直接提供选中的文字。打开后 Ringgo 会模拟一次 ⌘C，读完马上还原剪贴板。"))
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
            Picker(L10n.t("lookup.settings.default_target", "默认的目标语言"), selection: $store.defaultTargetLanguage) {
                ForEach(targetOptions) { option in
                    Text(option.displayName).tag(option.id)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.t("lookup.settings.translate_languages", "需要翻译的语言"))
                if store.languagesToTranslate.isEmpty {
                    caption(L10n.t("lookup.settings.translate_languages_empty",
                                   "未添加语言；划词时不会自动翻译，可随时在结果框里手动点「翻译」。"))
                } else {
                    ForEach(Array(store.languagesToTranslate.enumerated()), id: \.element) { index, code in
                        HStack(spacing: 8) {
                            Text(LanguageCodes.localizedName(code))
                            Spacer()
                            Button {
                                store.languagesToTranslate.remove(at: index)
                            } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless)
                                .help(L10n.t("lookup.settings.remove", "移除"))
                        }
                    }
                }
                Menu(L10n.t("lookup.settings.add_language", "添加语言…")) {
                    ForEach(addableLanguages) { option in
                        Button(option.displayName) { store.languagesToTranslate.append(option.id) }
                    }
                }
                .fixedSize()
                caption(L10n.t("lookup.settings.translate_languages_caption",
                               "选中这些语言的文字时，自动显示翻译结果。"))
            }
        }
    }

    private var addableLanguages: [TranslationLanguageOption] {
        let present = Set(store.languagesToTranslate.map(LanguageCodes.normalized))
        let targetBase = LanguageCodes.base(store.defaultTargetLanguage)
        return TranslationLanguageOption.menuOptions().filter {
            !present.contains(LanguageCodes.normalized($0.id)) && LanguageCodes.base($0.id) != targetBase
        }
    }

    private var targetOptions: [TranslationLanguageOption] {
        var options = TranslationLanguageOption.menuOptions()
        let selected = store.defaultTargetLanguage
        if !selected.isEmpty, !options.contains(where: { $0.id == selected }) {
            options.append(TranslationLanguageOption.option(for: selected))
        }
        return options
    }

    // MARK: - 引擎

    private var engineSection: some View {
        Section(L10n.t("lookup.settings.section.engine", "翻译")) {
            Picker(L10n.t("lookup.settings.engine_picker", "翻译服务"), selection: $store.engine) {
                ForEach(TranslationEngineKind.allCases) { kind in
                    Text(kind.displayName).tag(kind)
                }
            }
            switch store.engine {
            case .googleAIMode:
                caption(L10n.t("lookup.settings.ai_mode_caption",
                               "选中的文字会发给 Google 翻译，需要联网，不用 Key。一般一两秒开始出字，比本机翻译慢一点。"))
            case .apple:
                if #available(macOS 15.0, *) {
                    caption(L10n.t("lookup.settings.apple_caption_v2",
                                   "在本机离线翻译，文字不出这台 Mac。第一次翻译某种语言时，在结果框里点「下载语言包」。"))
                } else {
                    caption(L10n.t("lookup.settings.apple_unavailable",
                                   "Apple 本机翻译需要 macOS 15 或更高版本，当前将自动改用 Google 翻译。"))
                }
            case .google:
                secureKeyField(L10n.t("lookup.settings.google_key", "API Key（可选）"), text: $googleKey, kind: .google,
                               prompt: L10n.t("lookup.settings.google_key_prompt", "留空即可免费使用"))
                caption(L10n.t("lookup.settings.google_caption_v2",
                               "不填也能用。填了 Google Cloud 的 Key 会改走官方接口，更稳定。"))
            case .deepl:
                secureKeyField("API Key", text: $deeplKey, kind: .deepl,
                               prompt: L10n.t("lookup.settings.deepl_key_prompt", "必填"))
                caption(L10n.t("lookup.settings.deepl_caption_v2",
                               "以 :fx 结尾的是免费版 Key，其余按专业版使用。"))
            case .llm:
                TextField(L10n.t("lookup.settings.llm_base_url", "接口地址"), text: $store.llmBaseURL,
                          prompt: Text(LLMTranslationEngine.defaultBaseURL))
                secureKeyField("API Key", text: $llmKey, kind: .llm,
                               prompt: L10n.t("lookup.settings.llm_key_prompt", "本地模型可以不填"))
                TextField(L10n.t("lookup.settings.llm_model", "模型"), text: $store.llmModel,
                          prompt: Text(LLMTranslationEngine.defaultModel))
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(L10n.t("lookup.settings.llm_prompt", "翻译指令"))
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
                    caption(L10n.t("lookup.settings.llm_caption_v2",
                                   "支持 OpenAI 兼容接口（OpenAI、DeepSeek、Ollama 等）。指令里 {text} 是选中的文字，{target_language} 是目标语言。填好后，解释、总结、润色也直接用它出结果。"))
                }
            }
            if store.engine.keychainAccount != nil {
                caption(L10n.t("lookup.settings.keys_local", "Key 只存在这台 Mac 的钥匙串里。"))
            }
        }
    }

    private func secureKeyField(_ title: String, text: Binding<String>, kind: TranslationEngineKind,
                                prompt: String) -> some View {
        SecureField(title, text: text, prompt: Text(prompt))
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

    // MARK: - 结果框

    private var cardsSection: some View {
        Section(L10n.t("lookup.settings.section.cards", "结果框")) {
            Toggle(L10n.t("lookup.settings.search_card_toggle", "结果下面附上 Google 搜索"), isOn: Binding(
                get: { store.searchCard == .googleSearch },
                set: { store.searchCard = $0 ? .googleSearch : .none }))
            if store.searchCard == .googleSearch {
                Picker(L10n.t("lookup.settings.card_order", "排列顺序"), selection: $store.cardOrder) {
                    ForEach(SelectionTranslateSettings.CardOrder.allCases) { order in
                        Text(order.label).tag(order)
                    }
                }
            }
            caption(L10n.t("lookup.settings.cards_caption_v2",
                           "⌘C 复制结果，⌘↩ 替换原文，⌘1–9 切换工具，⌘P 固定窗口，Esc 关闭。"))
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
