import SwiftUI

/// 设置 › 划词与翻译：承载 `SelectionTranslateSettingsContent`（划词热键、需要翻译的语言、默认目标语言、翻译引擎），
/// 并把「默认的目标语言」单一真源同步至 `SettingsStore.translationTargetCode`，消除圈选与划词两套目标语言割裂。
@MainActor
struct SelectionTranslateSettingsTab: View {
    @EnvironmentObject private var settings: SettingsStore
    @ObservedObject private var lookupSettings = SelectionTranslateSettings.shared

    var body: some View {
        Form {
            SelectionTranslateSettingsContent()
        }
        .formStyle(.grouped)
        .onChange(of: lookupSettings.defaultTargetLanguage) { _, newValue in
            if settings.translationTargetCode != newValue {
                settings.translationTargetCode = newValue
            }
        }
    }
}
