import AppKit

/// ⌥S 划词入口(放独立文件,AppCoordinator 本体只加了一个 case 与配置合并,便于合并分支)。
extension AppCoordinator {

    /// SettingsStore 的触发配置 + 划词热键配置(独立 store)。
    var effectiveTriggerConfig: TriggerConfig {
        var config = settings.triggerConfig
        SelectionTranslateSettings.shared.apply(to: &config)
        return config
    }

    /// 「查词 / 划词」唯一公开入口:⌥S 热键、菜单栏 `onLookupSelection` 等都走这里。
    /// 读前台 App 的选中文字(不冻结屏幕);读不到 → 退回圈选(同 ⌘⇧S)。
    public func lookUpSelection() {
        let pressedAt = ContinuousClock.now
        // 圈选/截图会话进行中:前台是自家覆盖层,没有可读的选区
        guard phase == .idle else { return }
        SelectionLookupController.shared.toolsStore = settings.tools
        SelectionLookupController.shared.lookUp(pressedAt: pressedAt) { [weak self] in
            self?.captureNow()
        }
    }
}
