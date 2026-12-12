import SwiftUI

/// 设置 › 划词与翻译（独立文件，供划词与多引擎翻译模块合流时直接嵌入 `SelectionTranslateSettingsContent()`）。
@MainActor
struct SelectionTranslateSettingsTab: View {
    @EnvironmentObject private var settings: SettingsStore

    private var systemLanguageCode: String {
        TranslationLanguageOption.normalized(Locale.preferredLanguages.first ?? "en")
    }

    private var systemLanguageName: String {
        TranslationLanguageOption.option(for: systemLanguageCode).displayName
    }

    private var languageOptions: [TranslationLanguageOption] {
        var options = TranslationLanguageOption.menuOptions()
        let selected = settings.translationTargetCode
        if !selected.isEmpty, !options.contains(where: { $0.id == selected }) {
            options.append(TranslationLanguageOption.option(for: selected))
        }
        return options
    }

    var body: some View {
        // NOTE: 合入 claude/selection-translate 时，在此接入 SelectionTranslateSettingsContent()
        Form {
            Section(L10n.t("settings.search.translation_section", "翻译")) {
                Picker(L10n.t("settings.search.translate_to", "翻译成"), selection: $settings.translationTargetCode) {
                    Text(L10n.f("settings.search.follow_system", "跟随系统（%@）", systemLanguageName)).tag("")
                    Divider()
                    ForEach(languageOptions) { option in
                        Text(option.displayName).tag(option.id)
                    }
                }

                Text(L10n.t("settings.search.translation_caption",
                            "作为选区与整屏翻译的默认目标语言；在圈选底栏临时切换不会覆写此默认项。整屏离线翻译需要 macOS 15 或更高版本。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section(L10n.t("settings.tab.search", "搜索")) {
                VStack(alignment: .leading, spacing: 3) {
                    LabeledContent(L10n.t("settings.search.default_engine", "默认引擎"), value: "Google")
                    Text(L10n.t("settings.search.engine_caption", "目前支持 Google，更多引擎仍在计划中。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section(L10n.t("settings.search.ocr_section", "文字识别")) {
                VStack(alignment: .leading, spacing: 3) {
                    LabeledContent(L10n.t("settings.search.ocr_language", "OCR 语言"),
                                   value: L10n.t("settings.search.ocr_auto", "自动检测"))
                    Text(L10n.t("settings.search.ocr_caption", "由 Apple Vision 在本机识别，支持中、英、日、韩等语言。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .formStyle(.grouped)
    }
}
