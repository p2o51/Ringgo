import SwiftUI

/// 设置 › 划词与翻译：承载 `SelectionTranslateSettingsContent`（划词热键、我能读的语言、多引擎翻译、结果卡片），
/// 并把「翻译成」单一真源同步至 `SettingsStore.translationTargetCode`，消除圈选与划词两套目标语言割裂。
@MainActor
struct SelectionTranslateSettingsTab: View {
    @EnvironmentObject private var settings: SettingsStore
    @ObservedObject private var lookupSettings = SelectionTranslateSettings.shared

    var body: some View {
        Form {
            SelectionTranslateSettingsContent()
        }
        .formStyle(.grouped)
        .onChange(of: lookupSettings.targetLanguageOverride) { _, newValue in
            if settings.translationTargetCode != newValue {
                settings.translationTargetCode = newValue
            }
        }
    }
}
