import AppKit
import ApplicationServices
import Combine
import SwiftUI

/// Ringgo 设置分区（左侧边栏 + 右侧内容，对齐 macOS 系统设置，彻底避免顶栏 Tab 折叠进 `>>`）。
private enum SettingsSection: String, CaseIterable, Identifiable {
    case generalHotkeys
    case selectionTranslate
    case tools
    case screenshotTray
    case recording
    case appearancePermissions

    var id: String { rawValue }

    var title: String {
        switch self {
        case .generalHotkeys: return L10n.t("settings.tab.general_hotkeys", "通用与热键")
        case .selectionTranslate: return L10n.t("settings.tab.selection_translate", "划词与翻译")
        case .tools: return L10n.t("settings.tab.tools", "工具与 Prompt")
        case .screenshotTray: return L10n.t("settings.tab.screenshot_tray", "截图与托盘")
        case .recording: return L10n.t("settings.tab.recording", "录制")
        case .appearancePermissions: return L10n.t("settings.tab.appearance_permissions", "外观与权限")
        }
    }

    var symbol: String {
        switch self {
        case .generalHotkeys: return "gearshape.fill"
        case .selectionTranslate: return "translate"
        case .tools: return "sparkles"
        case .screenshotTray: return "camera.viewfinder"
        case .recording: return "record.circle.fill"
        case .appearancePermissions: return "slider.horizontal.3"
        }
    }

    var badgeColor: Color {
        switch self {
        case .generalHotkeys: return Color(nsColor: .systemGray)
        case .selectionTranslate: return Color(nsColor: .systemBlue)
        case .tools: return Color(nsColor: .systemPurple)
        case .screenshotTray: return Color(nsColor: .systemOrange)
        case .recording: return Color(nsColor: .systemRed)
        case .appearancePermissions: return Color(nsColor: .systemGreen)
        }
    }
}

/// Ringgo 设置内容：原生 macOS 左侧边栏 + 右侧 grouped Form，宿主为 SettingsWindowController
/// 显式持有的 AppKit 窗口(macOS 26/27 上 Settings 场景对 accessory 应用不可靠，
/// 且顶部 TabView 在 6 个中文标签下会被工具栏整排折进 `>>`)。
public struct SettingsView: View {
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var coordinator: AppCoordinator
    @EnvironmentObject private var welcome: WelcomeWindowController

    @State private var selectedSection: SettingsSection = .generalHotkeys

    public init() {}

    public var body: some View {
        HStack(spacing: 0) {
            List(SettingsSection.allCases, selection: $selectedSection) { section in
                HStack(spacing: 9) {
                    Image(systemName: section.symbol)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 22, height: 22)
                        .background(section.badgeColor, in: RoundedRectangle(cornerRadius: 5.5, style: .continuous))
                    Text(section.title)
                        .font(.system(size: 13))
                        .lineLimit(1)
                }
                .padding(.vertical, 2)
                .tag(section)
            }
            .listStyle(.sidebar)
            .frame(width: 186)

            Divider()

            detailView
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 680, idealWidth: 720, minHeight: 460, idealHeight: 520)
    }

    @ViewBuilder
    private var detailView: some View {
        switch selectedSection {
        case .generalHotkeys:
            GeneralTab()
        case .selectionTranslate:
            SelectionTranslateSettingsTab()
        case .tools:
            ToolsSettingsTab(tools: settings.tools)
        case .screenshotTray:
            ScreenshotTab()
        case .recording:
            RecordingTab()
        case .appearancePermissions:
            AppearanceAndPermissionsTab()
        }
    }
}

// MARK: - 1. 通用与热键

@MainActor
private struct GeneralTab: View {
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var coordinator: AppCoordinator
    @State private var axTrusted = AXIsProcessTrusted()

    var body: some View {
        Form {
            Section(L10n.t("settings.general.section.hotkeys", "全局热键")) {
                HotkeyRecorderRow(
                    label: L10n.t("hotkey.label", "圈选热键"),
                    helperIdle: L10n.t("hotkey.helper_idle", "在任何应用中按下即可冻屏圈选文字或图片。"),
                    keyCode: $settings.hotkeyKeyCode,
                    modifiers: $settings.hotkeyModifiers,
                    defaultKeyCode: 1,
                    defaultModifiers: 768,
                    resetHelp: L10n.t("hotkey.reset_help", "还原为 ⌘⇧S"),
                    conflictCheck: { keyCode, modifiers in
                        if keyCode == settings.shotHotkeyKeyCode && modifiers == settings.shotHotkeyModifiers {
                            return L10n.t("settings.shot.hotkey_conflict_reverse", "和截图热键撞了,换一个。")
                        }
                        if keyCode == settings.recordHotkeyKeyCode && modifiers == settings.recordHotkeyModifiers {
                            return L10n.t("settings.hotkey_conflict_record", "和录制热键撞了,换一个。")
                        }
                        if SelectionTranslateSettings.shared.hotkeyEnabled,
                           keyCode == SelectionTranslateSettings.shared.hotkeyKeyCode,
                           modifiers == SelectionTranslateSettings.shared.hotkeyModifiers {
                            return L10n.t("settings.hotkey_conflict_lookup", "和划词热键撞了,换一个。")
                        }
                        return nil
                    })

                HotkeyRecorderRow(
                    label: L10n.t("settings.shot.hotkey_label", "快速截图热键"),
                    helperIdle: L10n.t("settings.shot.hotkey_caption",
                                       "拖拽 = 区域、点击 = 整窗、⏎ = 全屏，松手即拍进托盘，不弹搜索。"),
                    keyCode: $settings.shotHotkeyKeyCode,
                    modifiers: $settings.shotHotkeyModifiers,
                    defaultKeyCode: 7,
                    defaultModifiers: 768,
                    resetHelp: L10n.t("settings.shot.hotkey_reset", "还原为 ⌘⇧X"),
                    conflictCheck: { keyCode, modifiers in
                        if keyCode == settings.hotkeyKeyCode && modifiers == settings.hotkeyModifiers {
                            return L10n.t("settings.shot.hotkey_conflict", "和圈选热键撞了,换一个。")
                        }
                        if keyCode == settings.recordHotkeyKeyCode && modifiers == settings.recordHotkeyModifiers {
                            return L10n.t("settings.hotkey_conflict_record", "和录制热键撞了,换一个。")
                        }
                        if SelectionTranslateSettings.shared.hotkeyEnabled,
                           keyCode == SelectionTranslateSettings.shared.hotkeyKeyCode,
                           modifiers == SelectionTranslateSettings.shared.hotkeyModifiers {
                            return L10n.t("settings.hotkey_conflict_lookup", "和划词热键撞了,换一个。")
                        }
                        return nil
                    })

                HotkeyRecorderRow(
                    label: L10n.t("settings.record.hotkey_label", "录制热键"),
                    helperIdle: L10n.t("settings.record.hotkey_caption",
                                       "框选区域后在控制条上选格式；录制中再按一次即停止。"),
                    keyCode: $settings.recordHotkeyKeyCode,
                    modifiers: $settings.recordHotkeyModifiers,
                    defaultKeyCode: 22,
                    defaultModifiers: 768,
                    resetHelp: L10n.t("settings.record.hotkey_reset", "还原为 ⌘⇧6"),
                    conflictCheck: { keyCode, modifiers in
                        if keyCode == settings.hotkeyKeyCode && modifiers == settings.hotkeyModifiers {
                            return L10n.t("settings.shot.hotkey_conflict", "和圈选热键撞了,换一个。")
                        }
                        if keyCode == settings.shotHotkeyKeyCode && modifiers == settings.shotHotkeyModifiers {
                            return L10n.t("settings.shot.hotkey_conflict_reverse", "和截图热键撞了,换一个。")
                        }
                        if SelectionTranslateSettings.shared.hotkeyEnabled,
                           keyCode == SelectionTranslateSettings.shared.hotkeyKeyCode,
                           modifiers == SelectionTranslateSettings.shared.hotkeyModifiers {
                            return L10n.t("settings.hotkey_conflict_lookup", "和划词热键撞了,换一个。")
                        }
                        return nil
                    })

                VStack(alignment: .leading, spacing: 3) {
                    Toggle(L10n.t("settings.right_click_exit.toggle", "右键退出"), isOn: $settings.rightClickExitsOverlay)
                    Text(L10n.t("settings.right_click_exit.caption", "在圈选、截图、录制的画面上点右键直接退出，和按 Esc 一样。结果面板和输入框里的右键照常弹出菜单。"))
                        .settingsCaption()
                }
            }

            Section(L10n.t("settings.general.section.more_triggers", "更多唤起方式")) {
                VStack(alignment: .leading, spacing: 3) {
                    Toggle(L10n.t("settings.charge.toggle", "蓄力唤起"), isOn: $settings.chargeEnabled)
                    Text(L10n.t("settings.charge.caption", "按住 ⌘⇧ 约 250 毫秒唤起；阈值前松开即取消。"))
                        .settingsCaption()
                }

                VStack(alignment: .leading, spacing: 5) {
                    Toggle(L10n.t("settings.double_shift.toggle", "双击 Shift 唤起"), isOn: $settings.doubleShiftEnabled)
                    Text(L10n.t("settings.double_shift.caption", "可选能力，需要辅助功能权限；开启时才会向系统申请。"))
                        .settingsCaption()

                    if settings.doubleShiftEnabled && !axTrusted {
                        HStack(spacing: 7) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(Color(nsColor: .systemYellow))
                            Text(L10n.t("settings.double_shift.no_ax", "尚未授予辅助功能权限"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button(L10n.t("common.go_authorize", "前往授权…")) {
                                openSystemSettings(
                                    "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
                                )
                            }
                            .controlSize(.small)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 3) {
                    Toggle(L10n.t("settings.pointer_shake.toggle", "晃动指针唤起"), isOn: $settings.pointerShakeEnabled)
                    Text(L10n.t("settings.pointer_shake.caption", "指着想搜的东西，快速晃几下鼠标，就地圈选。不需要任何权限，可以和系统的「晃动鼠标指针以定位」同时开着。"))
                        .settingsCaption()
                }

                VStack(alignment: .leading, spacing: 5) {
                    Toggle(L10n.t("settings.multitouch.toggle", "三指双击触控板（实验性）"), isOn: $settings.multitouchEnabled)
                    Text(L10n.t("settings.multitouch.caption", "在任意 App 前台连续三指轻点两次。无需辅助功能权限；可能与系统三指手势冲突。"))
                        .settingsCaption()

                    if settings.multitouchEnabled {
                        MultitouchStatusRow(status: coordinator.multitouchStatus) {
                            coordinator.retryMultitouch()
                        }
                    }
                }
            }

            Section(L10n.t("settings.general.section.launch", "启动")) {
                VStack(alignment: .leading, spacing: 3) {
                    Toggle(L10n.t("settings.launch_at_login.toggle", "登录时启动 Ringgo"), isOn: $settings.launchAtLogin)
                    Text(L10n.t("settings.launch_at_login.caption", "登录 Mac 时在菜单栏静默启动。"))
                        .settingsCaption()
                    if let hint = settings.launchAtLoginError {
                        Text(hint)
                            .font(.caption)
                            .foregroundStyle(Color.red)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: settings.doubleShiftEnabled) { _, enabled in
            if enabled { requestAccessibilityPrompt() }
            axTrusted = AXIsProcessTrusted()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            axTrusted = AXIsProcessTrusted()
        }
    }

    private func requestAccessibilityPrompt() {
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
    }
}

private struct MultitouchStatusRow: View {
    let status: MultitouchTriggerStatus
    let retry: () -> Void

    var body: some View {
        HStack(spacing: 7) {
            switch status {
            case .disabled:
                EmptyView()
            case .active(let deviceCount):
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Color.green)
                Text(L10n.f("settings.multitouch.connected", "已连接 %d 个触控板", deviceCount))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .sleeping:
                ProgressView()
                    .controlSize(.small)
                Text(L10n.t("settings.multitouch.sleeping", "睡眠中，唤醒后自动重连"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .unavailable(let message):
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color(nsColor: .systemYellow))
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer()
                Button(L10n.t("common.retry", "重试"), action: retry)
                    .controlSize(.small)
            }
        }
    }
}

// MARK: - 4. 截图与托盘(F20/F21,spec §6)

@MainActor
private struct ScreenshotTab: View {
    @EnvironmentObject private var settings: SettingsStore

    var body: some View {
        Form {
            Section(L10n.t("settings.shot.section.output", "产物")) {
                VStack(alignment: .leading, spacing: 3) {
                    Toggle(L10n.t("settings.shot.copy_toggle", "拍后复制到剪贴板"),
                           isOn: $settings.shotCopyToClipboard)
                    Text(L10n.t("settings.shot.copy_caption", "PNG、TIFF 各写一份,贴到老应用里也认。"))
                        .settingsCaption()
                }

                VStack(alignment: .leading, spacing: 5) {
                    Toggle(L10n.t("settings.shot.save_toggle", "自动保存到磁盘"),
                           isOn: $settings.shotAutoSave)
                    HStack(spacing: 8) {
                        Text(displayDirectory)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        if !settings.shotSaveDirectory.isEmpty {
                            Button(L10n.t("settings.shot.dir_reset", "还原默认")) {
                                settings.shotSaveDirectory = ""
                            }
                            .controlSize(.small)
                        }
                        Button(L10n.t("settings.shot.dir_choose", "选择…")) { chooseDirectory() }
                            .controlSize(.small)
                    }
                    .disabled(!settings.shotAutoSave)
                    if isTCCProtectedDirectory {
                        Text(L10n.t("settings.shot.dir_tcc_caption",
                                    "存到桌面/文稿/下载的话,系统第一次会弹窗要权限。"))
                            .settingsCaption()
                    }
                }

                LabeledContent(L10n.t("settings.shot.template_label", "文件名模板")) {
                    TextField("", text: $settings.shotFilenameTemplate)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 240)
                        .disabled(!settings.shotAutoSave)
                }
                Text(L10n.t("settings.shot.template_caption",
                            "{date} = 2026-07-16,{time} = 14.22.33;同名自动追加 (2)。"))
                    .settingsCaption()

                VStack(alignment: .leading, spacing: 3) {
                    Picker(L10n.t("settings.shot.format_label", "图片格式"),
                           selection: $settings.shotImageFormat) {
                        ForEach(SettingsStore.ShotFormat.allCases) { format in
                            Text(format.label).tag(format)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 220)
                    Text(L10n.t("settings.shot.format_caption", "窗口截图一律 PNG,不然圆角就不透明了。"))
                        .settingsCaption()
                }

                Toggle(L10n.t("settings.shot.shadow_toggle", "窗口截图带阴影"),
                       isOn: $settings.shotWindowShadow)
                Toggle(L10n.t("settings.shot.sound_toggle", "快门声"),
                       isOn: $settings.shotShutterSound)
            }

            Section(L10n.t("settings.shot.section.editor", "标注编辑器")) {
                VStack(alignment: .leading, spacing: 3) {
                    Toggle(L10n.t("settings.shot.editor_panel_toggle", "打开编辑器时默认展开右侧搜索/AI 面板"),
                           isOn: $settings.editorShowSearchPanelByDefault)
                    Text(L10n.t("settings.shot.editor_panel_caption",
                                "开启后，点左下角预览进入标注编辑器时，右侧会直接展示与圈选同款的搜索与 AI 工具面板；随时可在工具栏折叠。"))
                        .settingsCaption()
                }
            }

            Section(L10n.t("settings.shot.section.tray", "托盘")) {
                Picker(L10n.t("settings.shot.tray_corner_label", "托盘位置"),
                       selection: $settings.shotTrayCorner) {
                    ForEach(SettingsStore.ShotTrayCorner.allCases) { corner in
                        Text(corner.label).tag(corner)
                    }
                }
                VStack(alignment: .leading, spacing: 5) {
                    Toggle(L10n.t("settings.shot.tray_dismiss_toggle", "自动收起托盘"),
                           isOn: $settings.shotTrayAutoDismiss)
                    if settings.shotTrayAutoDismiss {
                        Picker(L10n.t("settings.shot.tray_dismiss_seconds", "收起延时"),
                               selection: $settings.shotTrayAutoDismissSeconds) {
                            ForEach([5, 10, 30, 60, 300], id: \.self) { seconds in
                                Text(seconds < 60
                                     ? L10n.f("settings.shot.tray_seconds", "%d 秒", seconds)
                                     : L10n.f("settings.shot.tray_minutes", "%d 分钟", seconds / 60))
                                    .tag(seconds)
                            }
                        }
                        .frame(maxWidth: 220)
                    }
                    Text(L10n.t("settings.shot.tray_dismiss_caption",
                                "收起不删图:文件和剪贴板里的都还在。鼠标放在托盘上时不计时。"))
                        .settingsCaption()
                }
            }
        }
        .formStyle(.grouped)
    }

    private var displayDirectory: String {
        (settings.shotSaveDirectoryURL.path as NSString).abbreviatingWithTildeInPath
    }

    /// Desktop/Documents/Downloads 受 TCC 文件夹保护(spec §7:如实告知)。
    private var isTCCProtectedDirectory: Bool {
        let path = settings.shotSaveDirectoryURL.standardizedFileURL.path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["\(home)/Desktop", "\(home)/Documents", "\(home)/Downloads"]
            .contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = settings.shotSaveDirectoryURL
        if panel.runModal() == .OK, let url = panel.url {
            settings.shotSaveDirectory = url.path
        }
    }
}

// MARK: - 5. 录制(F25)

@MainActor
private struct RecordingTab: View {
    @EnvironmentObject private var settings: SettingsStore

    var body: some View {
        Form {
            Section(L10n.t("settings.record.section.trigger", "录制")) {
                Toggle(L10n.t("record.cursor", "显示光标"), isOn: $settings.recordShowCursor)
                Text(L10n.t("settings.record.output_caption",
                            "录制热键在「通用与热键」中设置。录好的文件和截图存在同一个文件夹，文件名模板、自动保存与剪贴板设置与「截图与托盘」一致。"))
                    .settingsCaption()
            }

            Section(L10n.t("record.format.video", "视频")) {
                VStack(alignment: .leading, spacing: 3) {
                    Picker(L10n.t("settings.record.codec_label", "编码"),
                           selection: $settings.recordVideoCodec) {
                        ForEach(SettingsStore.RecordVideoCodec.allCases) { codec in
                            Text(codec.label).tag(codec)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 300)
                    Text(L10n.t("settings.record.codec_caption",
                                "H.264 哪儿都能播,长边最大 4096 像素;HEVC 体积更小,5K 屏也能按原尺寸录。"))
                        .settingsCaption()
                }
                Picker(L10n.t("settings.record.fps_label", "帧率"), selection: $settings.recordVideoFPS) {
                    Text(verbatim: "30 fps").tag(30)
                    Text(verbatim: "60 fps").tag(60)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 220)
            }

            Section("GIF") {
                Picker(L10n.t("settings.record.fps_label", "帧率"), selection: $settings.recordGIFFPS) {
                    ForEach([10, 15, 20, 30], id: \.self) { fps in
                        Text(verbatim: "\(fps) fps").tag(fps)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 300)
                VStack(alignment: .leading, spacing: 3) {
                    Picker(L10n.t("settings.record.gif_scale_label", "尺寸"),
                           selection: $settings.recordGIFScale) {
                        ForEach(SettingsStore.RecordGIFScale.allCases) { scale in
                            Text(scale.label).tag(scale)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 300)
                    Text(L10n.t("settings.record.gif_caption",
                                "画面没变化的帧会自动合并,静止多的录屏能小很多。GIF 不带声音。"))
                        .settingsCaption()
                }
            }

            Section(L10n.t("settings.record.section.live", "实况照片")) {
                VStack(alignment: .leading, spacing: 3) {
                    Picker(L10n.t("settings.record.live_label", "存到"),
                           selection: $settings.recordLivePhotoTarget) {
                        ForEach(SettingsStore.LivePhotoTarget.allCases) { target in
                            Text(target.label).tag(target)
                        }
                    }
                    Text(liveCaption)
                        .settingsCaption()
                }
            }
        }
        .formStyle(.grouped)
    }

    private var liveCaption: String {
        switch settings.recordLivePhotoTarget {
        case .photosLibrary:
            return L10n.t("settings.record.live_photos_caption",
                          "在苹果设备上按住就能播放,会随 iCloud 同步到 iPhone。第一次会问你要「照片」的添加权限。")
        case .motionPhoto:
            return L10n.t("settings.record.live_motion_caption",
                          "一个 .jpg 文件里内嵌一段视频,方便发给别人;Google 相册、安卓能播放,苹果「照片」只显示静态图。")
        case .both:
            return L10n.t("settings.record.live_both_caption",
                          "存进「照片」的同时,在截图文件夹里再放一个单文件 Motion Photo。")
        }
    }
}

// MARK: - 6. 外观与权限（合并原外观 / 权限 / 关于）

@MainActor
private struct AppearanceAndPermissionsTab: View {
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var coordinator: AppCoordinator
    @EnvironmentObject private var welcome: WelcomeWindowController
    @State private var screenGranted = false
    @State private var axTrusted = false
    @AppStorage(WelcomeStateKeys.screenPromptShown) private var screenPromptShown = false

    private var version: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            ?? L10n.t("settings.about.dev_build", "开发构建")
    }

    var body: some View {
        Form {
            Section(L10n.t("settings.tab.appearance", "外观")) {
                HStack(spacing: 22) {
                    ForEach(SettingsStore.Appearance.allCases) { appearance in
                        Button {
                            settings.appearance = appearance
                        } label: {
                            VStack(spacing: 7) {
                                AppearancePreview(appearance: appearance,
                                                  selected: settings.appearance == appearance)
                                Text(appearance.label)
                                    .font(.system(size: 11,
                                                  weight: settings.appearance == appearance
                                                    ? .medium : .regular))
                                    .foregroundStyle(settings.appearance == appearance
                                                        ? AnyShapeStyle(Color.accentColor)
                                                        : AnyShapeStyle(.secondary))
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(appearance.label)
                        .accessibilityAddTraits(settings.appearance == appearance
                                                    ? .isSelected : [])
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)

                VStack(alignment: .leading, spacing: 3) {
                    Toggle(L10n.t("settings.reduce_effects.toggle", "减弱动态效果"), isOn: $settings.reduceEffects)
                    Text(L10n.t("settings.reduce_effects.caption", "关闭微光游走、涟漪等装饰性动画，面板改用淡入淡出。"))
                        .settingsCaption()
                }
            }

            Section(L10n.t("settings.tab.permissions", "权限")) {
                PermissionRow(
                    icon: "rectangle.dashed.badge.record",
                    title: L10n.t("settings.perm.screen_title", "屏幕录制"),
                    detail: L10n.t("settings.perm.screen_detail", "圈选、截图时只截一帧；只有按下「开始录制」才会录屏。都不会自动上传。"),
                    granted: screenGranted,
                    actionTitle: L10n.t("common.go_authorize", "前往授权…")
                ) {
                    screenPromptShown = true
                    openSystemSettings(
                        "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
                    )
                }

                if !screenGranted && screenPromptShown {
                    HStack(spacing: 7) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Color(nsColor: .systemYellow))
                        Text(L10n.t("settings.perm.screen_restart_hint", "允许后需要重新启动 Ringgo 才会生效。"))
                            .settingsCaption()
                        Spacer()
                        Button(L10n.t("common.restart_ringgo", "重新启动 Ringgo")) {
                            coordinator.relaunch()
                        }
                        .controlSize(.small)
                    }
                }

                PermissionRow(
                    icon: "accessibility",
                    title: L10n.t("settings.perm.ax_title", "辅助功能"),
                    detail: L10n.t("settings.perm.ax_detail_unified", "用于「划词翻译 / 问 AI」读取其他应用选区及「双击 Shift 唤起」；圈选主热键不需要。"),
                    granted: axTrusted,
                    actionTitle: L10n.t("common.go_authorize", "前往授权…")
                ) {
                    openSystemSettings(
                        "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
                    )
                }
            }

            Section(L10n.t("settings.tab.about", "关于")) {
                HStack(spacing: 12) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 40, height: 40)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Ringgo")
                            .font(.system(size: 14, weight: .semibold))
                        Text(L10n.f("settings.about.version", "版本 %@", version))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Button(L10n.t("settings.about.show_welcome", "查看欢迎引导")) {
                        welcome.show()
                    }
                    .controlSize(.small)
                }
                .padding(.vertical, 2)
            }
        }
        .formStyle(.grouped)
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
    }

    private func refresh() {
        screenGranted = coordinator.capture.hasScreenRecordingPermission
        axTrusted = AXIsProcessTrusted()
    }
}

private struct AppearancePreview: View {
    let appearance: SettingsStore.Appearance
    let selected: Bool

    private var background: AnyShapeStyle {
        switch appearance {
        case .light:
            return AnyShapeStyle(Color.white)
        case .dark:
            return AnyShapeStyle(Color(red: 0.11, green: 0.12, blue: 0.15))
        case .system:
            return AnyShapeStyle(
                LinearGradient(colors: [.white, Color(red: 0.11, green: 0.12, blue: 0.15)],
                               startPoint: .topLeading,
                               endPoint: .bottomTrailing)
            )
        }
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(background)
            VStack(alignment: .leading, spacing: 4) {
                Capsule().fill(rowColor.opacity(0.8)).frame(width: 36, height: 4)
                Capsule().fill(rowColor.opacity(0.55)).frame(width: 45, height: 4)
                Capsule().fill(rowColor.opacity(0.35)).frame(width: 28, height: 4)
            }
        }
        .frame(width: 68, height: 46)
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(selected ? Color.accentColor : Color.clear, lineWidth: 2)
                .padding(-4)
        )
    }

    private var rowColor: Color {
        appearance == .dark ? .white : .black
    }
}

private struct PermissionRow: View {
    let icon: String
    let title: String
    let detail: String
    let granted: Bool
    let actionTitle: String
    let action: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 11) {
            SettingsPermissionIcon(systemName: icon)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 12)

            if granted {
                Label(L10n.t("common.granted", "已授权"), systemImage: "checkmark.circle.fill")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.green)
            } else {
                Button(actionTitle, action: action)
                    .controlSize(.small)
            }
        }
        .padding(.vertical, 2)
    }
}

private extension Text {
    func settingsCaption() -> some View {
        font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private func openSystemSettings(_ urlString: String) {
    guard let url = URL(string: urlString) else { return }
    NSWorkspace.shared.open(url)
}
