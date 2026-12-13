import SwiftUI
import AppKit

/// 统一菜单栏菜单：圈选屏幕 / 划词直达 / 快速截图 / 截取全屏 / 录制屏幕 / 最近截图文件夹 / 权限警示 / 设置… / 退出。
/// 所有快捷键动态读取用户配置，改键后即时同步，不再写死 ⌘⇧S/X/6。
public struct MenuBarMenu: View {
    @EnvironmentObject var coordinator: AppCoordinator
    @EnvironmentObject var settings: SettingsStore
    @EnvironmentObject var welcome: WelcomeWindowController
    @EnvironmentObject var settingsWindow: SettingsWindowController
    @ObservedObject private var lookupSettings = SelectionTranslateSettings.shared

    /// 划词翻译 / 问 AI 入口回调（留给划词模块接入；nil 时调用 `coordinator.lookupSelectionNow()`）。
    public var onLookupSelection: (() -> Void)?

    public init(onLookupSelection: (() -> Void)? = nil) {
        self.onLookupSelection = onLookupSelection
    }

    public var body: some View {
        // 快捷键仅作菜单展示;真实全局热键由 HotkeyManager(Carbon)注册
        Button(L10n.t("menu.capture_now", "圈选屏幕")) { coordinator.captureNow() }
            .dynamicKeyboardShortcut(keyCode: settings.hotkeyKeyCode,
                                     carbonModifiers: settings.hotkeyModifiers)
            // 菜单一打开就预热抓屏管线(features §F1 hover 预热)
            .onAppear { coordinator.prewarmCapture() }

        Button(L10n.t("menu.lookup_selection", "划词翻译")) {
            if let onLookupSelection {
                onLookupSelection()
            } else {
                coordinator.lookupSelectionNow()
            }
        }
        .modifier(ConditionalDynamicShortcut(enabled: lookupSettings.hotkeyEnabled,
                                             keyCode: lookupSettings.hotkeyKeyCode,
                                             carbonModifiers: lookupSettings.hotkeyModifiers))

        Divider()

        // F20 截图模式(spec S1):同一冻结管线,松手/点击即快门
        Button(L10n.t("menu.shot_now", "快速截图")) { coordinator.shotNow() }
            .dynamicKeyboardShortcut(keyCode: settings.shotHotkeyKeyCode,
                                     carbonModifiers: settings.shotHotkeyModifiers)
        // 菜单触发延迟 ~180ms 等菜单淡出,避免拍到菜单残影(spec S1)
        Button(L10n.t("menu.shot_fullscreen", "截取全屏")) {
            coordinator.shotFullScreenNow(afterMenuFade: true)
        }

        // F25 录制:框选 → 控制条选格式 → 开始;菜单项跟着会话状态变
        Button(recordTitle) { coordinator.recordNow() }
            .dynamicKeyboardShortcut(keyCode: settings.recordHotkeyKeyCode,
                                     carbonModifiers: settings.recordHotkeyModifiers)
            .disabled(coordinator.recordingStatus == .busy)

        Divider()

        Button(L10n.t("menu.open_screenshots_folder", "打开截图文件夹…")) {
            openScreenshotsFolder()
        }

        Divider()

        if !coordinator.capture.hasScreenRecordingPermission {
            Button {
                welcome.show(step: .setup)
            } label: {
                Label(L10n.t("menu.needs_screen_permission", "需要屏幕录制权限…"),
                      systemImage: "exclamationmark.triangle")
            }
        }

        Button(L10n.t("menu.settings", "设置…")) { settingsWindow.show() }
            .keyboardShortcut(",", modifiers: [.command])

        Divider()

        Button(L10n.t("menu.quit", "退出 Ringgo")) { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q", modifiers: [.command])
    }

    private var recordTitle: String {
        switch coordinator.recordingStatus {
        case .idle, .busy: return L10n.t("menu.record", "录制屏幕…")
        case .ready: return L10n.t("record.start", "开始录制")
        case .recording: return L10n.t("menu.record_stop", "停止录制")
        }
    }

    private func openScreenshotsFolder() {
        let dir = settings.shotSaveDirectoryURL
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }
}

private struct ConditionalDynamicShortcut: ViewModifier {
    let enabled: Bool
    let keyCode: UInt32
    let carbonModifiers: UInt32

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.dynamicKeyboardShortcut(keyCode: keyCode, carbonModifiers: carbonModifiers)
        } else {
            content
        }
    }
}
