import AppKit
import ApplicationServices
import AVFoundation
import Combine
import SwiftUI

/// Ringgo 设置分区（左侧边栏 + 右侧内容，对齐 macOS 系统设置，彻底避免顶栏 Tab 折叠进 `>>`）。
public enum SettingsSection: String, CaseIterable, Identifiable {
    case generalHotkeys
    case selectionTranslate
    case tools
    case screenshotTray
    case recording
    case appearancePermissions

    public var id: String { rawValue }

    var title: String {
        switch self {
        case .generalHotkeys: return L10n.t("settings.tab.general_hotkeys", "通用")
        case .selectionTranslate: return L10n.t("settings.tab.selection_translate", "划词与翻译")
        case .tools: return L10n.t("settings.tab.tools", "工具")
        case .screenshotTray: return L10n.t("settings.tab.screenshot_tray", "截图")
        case .recording: return L10n.t("settings.tab.recording", "录屏")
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

/// 设置窗口的当前分区导航状态（支持外部一键直达指定分区，例如错误卡片直达「划词与翻译」）。
@MainActor
public final class SettingsNavigationState: ObservableObject {
    @Published public var selectedSection: SettingsSection

    public init(initialSection: SettingsSection = .generalHotkeys) {
        self.selectedSection = initialSection
    }
}

/// Ringgo 设置内容：原生 macOS 左侧边栏 + 右侧 grouped Form，宿主为 SettingsWindowController
/// 显式持有的 AppKit 窗口(macOS 26/27 上 Settings 场景对 accessory 应用不可靠，
/// 且顶部 TabView 在 6 个中文标签下会被工具栏整排折进 `>>`)。
public struct SettingsView: View {
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var coordinator: AppCoordinator
    @EnvironmentObject private var welcome: WelcomeWindowController
    @ObservedObject private var navigation: SettingsNavigationState

    @MainActor
    public init(navigation: SettingsNavigationState) {
        self.navigation = navigation
    }

    @MainActor
    public init() {
        self.navigation = SettingsNavigationState()
    }

    public var body: some View {
        HStack(spacing: 0) {
            List(SettingsSection.allCases, selection: $navigation.selectedSection) { section in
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
        switch navigation.selectedSection {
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
            Section(L10n.t("settings.general.section.hotkeys", "快捷键")) {
                HotkeyRecorderRow(
                    label: L10n.t("hotkey.label", "圈选热键"),
                    helperIdle: L10n.t("hotkey.helper_idle", "在任意应用里按下，直接圈选屏幕上的文字或图片。"),
                    keyCode: $settings.hotkeyKeyCode,
                    modifiers: $settings.hotkeyModifiers,
                    defaultKeyCode: 1,
                    defaultModifiers: 768,
                    resetHelp: L10n.t("hotkey.reset_help", "还原为 ⌘⇧S"),
                    conflictCheck: { keyCode, modifiers in
                        if keyCode == settings.shotHotkeyKeyCode && modifiers == settings.shotHotkeyModifiers {
                            return L10n.t("settings.shot.hotkey_conflict_reverse", "与截图热键重复，请更换。")
                        }
                        if keyCode == settings.recordHotkeyKeyCode && modifiers == settings.recordHotkeyModifiers {
                            return L10n.t("settings.hotkey_conflict_record", "与录屏热键重复，请更换。")
                        }
                        if SelectionTranslateSettings.shared.hotkeyEnabled,
                           keyCode == SelectionTranslateSettings.shared.hotkeyKeyCode,
                           modifiers == SelectionTranslateSettings.shared.hotkeyModifiers {
                            return L10n.t("settings.hotkey_conflict_lookup", "与划词热键重复，请更换。")
                        }
                        return nil
                    })

                HotkeyRecorderRow(
                    label: L10n.t("settings.shot.hotkey_label", "快速截图热键"),
                    helperIdle: L10n.t("settings.shot.hotkey_caption",
                                       "拖选区域、点击窗口，或按 ⏎ 截全屏。"),
                    keyCode: $settings.shotHotkeyKeyCode,
                    modifiers: $settings.shotHotkeyModifiers,
                    defaultKeyCode: 7,
                    defaultModifiers: 768,
                    resetHelp: L10n.t("settings.shot.hotkey_reset", "还原为 ⌘⇧X"),
                    conflictCheck: { keyCode, modifiers in
                        if keyCode == settings.hotkeyKeyCode && modifiers == settings.hotkeyModifiers {
                            return L10n.t("settings.shot.hotkey_conflict", "与圈选热键重复，请更换。")
                        }
                        if keyCode == settings.recordHotkeyKeyCode && modifiers == settings.recordHotkeyModifiers {
                            return L10n.t("settings.hotkey_conflict_record", "与录屏热键重复，请更换。")
                        }
                        if SelectionTranslateSettings.shared.hotkeyEnabled,
                           keyCode == SelectionTranslateSettings.shared.hotkeyKeyCode,
                           modifiers == SelectionTranslateSettings.shared.hotkeyModifiers {
                            return L10n.t("settings.hotkey_conflict_lookup", "与划词热键重复，请更换。")
                        }
                        return nil
                    })

                HotkeyRecorderRow(
                    label: L10n.t("settings.record.hotkey_label", "录屏热键"),
                    helperIdle: L10n.t("settings.record.hotkey_caption",
                                       "框选区域后开始录制，再按一次停止。"),
                    keyCode: $settings.recordHotkeyKeyCode,
                    modifiers: $settings.recordHotkeyModifiers,
                    defaultKeyCode: 22,
                    defaultModifiers: 768,
                    resetHelp: L10n.t("settings.record.hotkey_reset", "还原为 ⌘⇧6"),
                    conflictCheck: { keyCode, modifiers in
                        if keyCode == settings.hotkeyKeyCode && modifiers == settings.hotkeyModifiers {
                            return L10n.t("settings.shot.hotkey_conflict", "与圈选热键重复，请更换。")
                        }
                        if keyCode == settings.shotHotkeyKeyCode && modifiers == settings.shotHotkeyModifiers {
                            return L10n.t("settings.shot.hotkey_conflict_reverse", "与截图热键重复，请更换。")
                        }
                        if SelectionTranslateSettings.shared.hotkeyEnabled,
                           keyCode == SelectionTranslateSettings.shared.hotkeyKeyCode,
                           modifiers == SelectionTranslateSettings.shared.hotkeyModifiers {
                            return L10n.t("settings.hotkey_conflict_lookup", "与划词热键重复，请更换。")
                        }
                        return nil
                    })

                VStack(alignment: .leading, spacing: 3) {
                    Toggle(L10n.t("settings.right_click_exit.toggle", "右键退出"), isOn: $settings.rightClickExitsOverlay)
                    Text(L10n.t("settings.right_click_exit.caption", "圈选、截图或录屏时，点右键直接退出（与 Esc 相同）。"))
                        .settingsCaption()
                }
            }

            Section(L10n.t("settings.general.section.more_triggers", "其他唤起方式")) {
                VStack(alignment: .leading, spacing: 3) {
                    Toggle(L10n.t("settings.charge.toggle", "长按 ⌘⇧ 唤起"), isOn: $settings.chargeEnabled)
                    Text(L10n.t("settings.charge.caption", "按住 ⌘⇧ 约 0.25 秒即可唤起，提前松开取消。"))
                        .settingsCaption()
                }

                VStack(alignment: .leading, spacing: 5) {
                    Toggle(L10n.t("settings.double_shift.toggle", "双击 Shift 唤起"), isOn: $settings.doubleShiftEnabled)
                    Text(L10n.t("settings.double_shift.caption", "需要「辅助功能」权限，开启时再申请。"))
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
                    Text(L10n.t("settings.pointer_shake.caption", "指着目标快速晃动鼠标即可就地圈选，不影响系统自带的「晃动指针定位」。"))
                        .settingsCaption()
                }

                VStack(alignment: .leading, spacing: 5) {
                    Toggle(L10n.t("settings.multitouch.toggle", "三指轻点两下触控板（实验性）"), isOn: $settings.multitouchEnabled)
                    Text(L10n.t("settings.multitouch.caption", "在触控板上三指轻点两下唤起，可能与系统三指手势冲突。"))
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
                    Text(L10n.t("settings.launch_at_login.caption", "开机自动启动，常驻菜单栏。"))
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
            Section(L10n.t("settings.shot.section.output", "保存与剪贴板")) {
                VStack(alignment: .leading, spacing: 3) {
                    Toggle(L10n.t("settings.shot.copy_toggle", "截图后复制到剪贴板"),
                           isOn: $settings.shotCopyToClipboard)
                    Text(L10n.t("settings.shot.copy_caption", "拍完自动写入剪贴板，方便直接粘贴。"))
                        .settingsCaption()
                }

                VStack(alignment: .leading, spacing: 5) {
                    Toggle(L10n.t("settings.shot.save_toggle", "自动保存截图"),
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
                                    "保存到桌面、文稿或下载文件夹时，首次需要系统授权。"))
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
                            "支持 {date}（日期）和 {time}（时间），重名时自动编号。"))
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
                    Text(L10n.t("settings.shot.format_caption", "窗口截图固定保存为 PNG，以保留透明圆角。"))
                        .settingsCaption()
                }

                Toggle(L10n.t("settings.shot.shadow_toggle", "窗口截图带阴影"),
                       isOn: $settings.shotWindowShadow)
                Toggle(L10n.t("settings.shot.sound_toggle", "快门声"),
                       isOn: $settings.shotShutterSound)
            }

            Section(L10n.t("settings.shot.section.editor", "标注编辑器")) {
                VStack(alignment: .leading, spacing: 3) {
                    Toggle(L10n.t("settings.shot.editor_panel_toggle", "打开编辑器时默认展开右侧面板"),
                           isOn: $settings.editorShowSearchPanelByDefault)
                    Text(L10n.t("settings.shot.editor_panel_caption",
                                "在标注编辑器右侧同步显示搜索与工具面板，可随时折叠。"))
                        .settingsCaption()
                }
            }

            Section(L10n.t("settings.shot.section.tray", "截图预览")) {
                Picker(L10n.t("settings.shot.tray_corner_label", "出现位置"),
                       selection: $settings.shotTrayCorner) {
                    ForEach(SettingsStore.ShotTrayCorner.allCases) { corner in
                        Text(corner.label).tag(corner)
                    }
                }
                VStack(alignment: .leading, spacing: 5) {
                    Toggle(L10n.t("settings.shot.tray_dismiss_toggle", "自动收起预览"),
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
                                "自动收起不会删除图片；鼠标悬停时暂停计时。"))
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
            Section(L10n.t("settings.record.section.trigger", "录屏")) {
                Toggle(L10n.t("record.cursor", "显示光标"), isOn: $settings.recordShowCursor)
                Text(L10n.t("settings.record.output_caption",
                            "录屏热键可在「通用」中修改；文件默认保存到截图文件夹。"))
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
                                "H.264 兼容性最好；HEVC 文件更小，支持 5K 原分辨率录制。"))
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
                                "自动合并静止帧以减小体积（GIF 不含声音）。"))
                        .settingsCaption()
                }
            }

            Section(L10n.t("settings.record.section.live", "实况照片")) {
                VStack(alignment: .leading, spacing: 3) {
                    Picker(L10n.t("settings.record.live_label", "保存到"),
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
                          "保存到「照片」并随 iCloud 同步，首次使用需要「照片」权限。")
        case .motionPhoto:
            return L10n.t("settings.record.live_motion_caption",
                          "生成内嵌视频的 .jpg 文件，可在 Google 相册与安卓设备上动态播放。")
        case .both:
            return L10n.t("settings.record.live_both_caption",
                          "同时存入「照片」，并在截图文件夹中保留一份 Motion Photo。")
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
    @State private var micGranted = false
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
                    Text(L10n.t("settings.reduce_effects.caption", "关闭光晕与涟漪动画，面板改为淡入淡出。"))
                        .settingsCaption()
                }
            }

            Section(L10n.t("settings.tab.permissions", "权限")) {
                PermissionRow(
                    icon: "rectangle.dashed.badge.record",
                    title: L10n.t("settings.perm.screen_title", "屏幕录制"),
                    detail: L10n.t("settings.perm.screen_detail", "用于圈选、截图和录屏，画面仅在需要时于本机读取，不会自动上传。"),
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
                    detail: L10n.t("settings.perm.ax_detail_unified", "用于划词翻译和双击 Shift 唤起；使用圈选热键不需要此权限。"),
                    granted: axTrusted,
                    actionTitle: L10n.t("common.go_authorize", "前往授权…")
                ) {
                    openSystemSettings(
                        "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
                    )
                }

                PermissionRow(
                    icon: "mic.fill",
                    title: L10n.t("settings.perm.mic_title", "麦克风"),
                    detail: L10n.t("settings.perm.mic_detail", "用于录屏时录下你的声音，只在你开启麦克风时启用。"),
                    granted: micGranted,
                    actionTitle: L10n.t("common.go_authorize", "前往授权…")
                ) {
                    requestOrOpenMicrophonePermission()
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
        micGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    private func requestOrOpenMicrophonePermission() {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                Task { @MainActor in refresh() }
            }
        default:
            openSystemSettings(
                "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
            )
        }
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
