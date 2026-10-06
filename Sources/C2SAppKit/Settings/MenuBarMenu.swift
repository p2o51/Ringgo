import SwiftUI
import AppKit

/// 菜单栏菜单(ui-style §4.7):立即圈选 / 截图 / 录制 / 权限警示 / 设置… / 退出。
public struct MenuBarMenu: View {
    @EnvironmentObject var coordinator: AppCoordinator
    @EnvironmentObject var settings: SettingsStore
    @EnvironmentObject var welcome: WelcomeWindowController
    @EnvironmentObject var settingsWindow: SettingsWindowController

    public init() {}

    public var body: some View {
        // 快捷键仅作菜单展示;真实全局热键由 HotkeyManager(Carbon)注册
        Button(L10n.t("menu.capture_now", "立即圈选")) { coordinator.captureNow() }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            // 菜单一打开就预热抓屏管线(features §F1 hover 预热)
            .onAppear { coordinator.prewarmCapture() }

        // F20 截图模式(spec S1):同一冻结管线,松手/点击即快门
        Button(L10n.t("menu.shot_now", "截图")) { coordinator.shotNow() }
            .keyboardShortcut("x", modifiers: [.command, .shift])
        // 菜单触发延迟 ~180ms 等菜单淡出,避免拍到菜单残影(spec S1)
        Button(L10n.t("menu.shot_fullscreen", "截取全屏")) {
            coordinator.shotFullScreenNow(afterMenuFade: true)
        }

        // F25 录制:框选 → 控制条选格式 → 开始;菜单项跟着会话状态变
        Button(recordTitle) { coordinator.recordNow() }
            .keyboardShortcut("6", modifiers: [.command, .shift])
            .disabled(coordinator.recordingStatus == .busy)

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
        Button(L10n.t("menu.welcome_guide", "欢迎引导…")) { welcome.show() }

        Divider()

        Button(L10n.t("menu.quit", "退出 Ringgo")) { NSApplication.shared.terminate(nil) }
    }

    private var recordTitle: String {
        switch coordinator.recordingStatus {
        case .idle, .busy: return L10n.t("menu.record", "录制屏幕…")
        case .ready: return L10n.t("record.start", "开始录制")
        case .recording: return L10n.t("menu.record_stop", "停止录制")
        }
    }
}
