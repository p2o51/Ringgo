import Foundation
import SwiftUI
import C2SAppKit

/// 可执行统一入口:
/// - 带 `--ocr-worker` 参数启动时作为无头 OCR 子进程运行（不进 NSApplication/SwiftUI，
///   无菜单栏、无 Dock 图标），用于打破 Apple Vision 进程级串行锁，实现多核 GPU 真并行。
/// - 正常启动进入菜单栏主应用 `C2SApp`。
@main
enum C2SEntry {
    static func main() {
        if CommandLine.arguments.contains("--ocr-worker") {
            OCRWorkerMain.run()
            return
        }
        C2SApp.main()
    }
}

struct C2SApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // 设置窗口不用 Settings 场景:macOS 26 上 accessory 应用的
        // SettingsLink/openSettings 会静默失败,由 SettingsWindowController 显式持有。
        MenuBarExtra {
            MenuBarMenu()
                .environmentObject(appDelegate.coordinator)
                .environmentObject(appDelegate.settings)
                .environmentObject(appDelegate.welcome)
                .environmentObject(appDelegate.settingsWindow)
        } label: {
            Image(nsImage: C2SMenuBarIcon.image)
        }
    }
}
