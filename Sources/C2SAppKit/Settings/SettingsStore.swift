import AppKit
import SwiftUI
import Combine
import ServiceManagement

/// F13 设置持久化(UserDefaults,键统一前缀 "c2s.")。
/// 登录项不进 UserDefaults:以 SMAppService 系统状态为真源,避免两处状态打架。
@MainActor
public final class SettingsStore: ObservableObject {

    public enum Appearance: String, CaseIterable, Identifiable {
        case system, dark, light
        public var id: String { rawValue }

        public var label: String {
            switch self {
            case .system: return L10n.t("appearance.system", "跟随系统")
            case .dark: return L10n.t("appearance.dark", "深色")
            case .light: return L10n.t("appearance.light", "浅色")
            }
        }
    }

    /// F20 截图落盘格式(窗口截图强制 PNG 留 alpha,此设置只管区域/全屏)。
    public enum ShotFormat: String, CaseIterable, Identifiable {
        case png, jpg
        public var id: String { rawValue }
        public var label: String { rawValue.uppercased() }
    }

    /// F21 托盘停靠角(spec §6:默认左下,可选右下)。
    public enum ShotTrayCorner: String, CaseIterable, Identifiable {
        case bottomLeft, bottomRight
        public var id: String { rawValue }
        public var label: String {
            switch self {
            case .bottomLeft: return L10n.t("settings.shot.tray_bottom_left", "左下角")
            case .bottomRight: return L10n.t("settings.shot.tray_bottom_right", "右下角")
            }
        }
    }

    /// F25 录制格式(控制条上选,记住上次的选择)。
    public enum RecordFormat: String, CaseIterable, Identifiable {
        case video, gif, livePhoto
        public var id: String { rawValue }
        public var label: String {
            switch self {
            case .video: return L10n.t("record.format.video", "视频")
            case .gif: return "GIF"
            case .livePhoto: return L10n.t("record.format.live", "实况")
            }
        }
        public var symbol: String {
            switch self {
            case .video: return "video"
            case .gif: return "photo.stack"
            case .livePhoto: return "livephoto"
            }
        }
        /// GIF 天生没有声音;实况照片按 iPhone 习惯保留声音。
        public var supportsAudio: Bool { self != .gif }
    }

    /// F25 视频编码:H.264 到处都能播(长边硬上限 4096);HEVC 同画质更小、支持 5K 原尺寸。
    public enum RecordVideoCodec: String, CaseIterable, Identifiable {
        case h264, hevc
        public var id: String { rawValue }
        public var label: String {
            switch self {
            case .h264: return L10n.t("settings.record.codec_h264", "H.264(兼容)")
            case .hevc: return L10n.t("settings.record.codec_hevc", "HEVC(更小)")
            }
        }
    }

    /// F25 GIF 尺寸:标准 = 按点尺寸(1x,体积小);高清 = Retina 像素(2x)。
    public enum RecordGIFScale: String, CaseIterable, Identifiable {
        case standard, retina
        public var id: String { rawValue }
        public var label: String {
            switch self {
            case .standard: return L10n.t("settings.record.gif_scale_standard", "标准(1x)")
            case .retina: return L10n.t("settings.record.gif_scale_retina", "高清(2x)")
            }
        }
    }

    /// F25 实况照片导出去向(用户拍板:设置里可选)。
    public enum LivePhotoTarget: String, CaseIterable, Identifiable {
        /// 苹果实况照片(JPEG + MOV 配对)存进「照片」App。
        case photosLibrary
        /// 单文件 Motion Photo(JPEG 末尾内嵌 MP4,Google 格式)。
        case motionPhoto
        case both
        public var id: String { rawValue }
        public var label: String {
            switch self {
            case .photosLibrary: return L10n.t("settings.record.live_photos", "存进「照片」App")
            case .motionPhoto: return L10n.t("settings.record.live_motion", "单文件 Motion Photo")
            case .both: return L10n.t("settings.record.live_both", "两者都要")
            }
        }
        public var savesToPhotos: Bool { self != .motionPhoto }
        public var writesMotionPhoto: Bool { self != .photosLibrary }
    }

    private enum Keys {
        static let hotkeyKeyCode = "c2s.hotkeyKeyCode"
        static let hotkeyModifiers = "c2s.hotkeyModifiers"
        static let chargeEnabled = "c2s.chargeEnabled"
        static let doubleShiftEnabled = "c2s.doubleShiftEnabled"
        static let multitouchEnabled = "c2s.multitouchEnabled"
        static let pointerShakeEnabled = "c2s.pointerShakeEnabled"
        static let rightClickExitsOverlay = "c2s.rightClickExitsOverlay"
        static let appearance = "c2s.appearance"
        static let reduceEffects = "c2s.reduceEffects"
        static let translationTarget = "c2s.translationTarget"
        static let shotHotkeyKeyCode = "c2s.shotHotkeyKeyCode"
        static let shotHotkeyModifiers = "c2s.shotHotkeyModifiers"
        static let shotCopyToClipboard = "c2s.shotCopyToClipboard"
        static let shotAutoSave = "c2s.shotAutoSave"
        static let shotSaveDirectory = "c2s.shotSaveDirectory"
        static let shotFilenameTemplate = "c2s.shotFilenameTemplate"
        static let shotImageFormat = "c2s.shotImageFormat"
        static let shotWindowShadow = "c2s.shotWindowShadow"
        static let shotShutterSound = "c2s.shotShutterSound"
        static let shotTrayCorner = "c2s.shotTrayCorner"
        static let shotTrayAutoDismiss = "c2s.shotTrayAutoDismiss"
        static let shotTrayAutoDismissSeconds = "c2s.shotTrayAutoDismissSeconds"
        static let editorShowSearchPanelByDefault = "c2s.editorShowSearchPanelByDefault"
        static let recordHotkeyKeyCode = "c2s.recordHotkeyKeyCode"
        static let recordHotkeyModifiers = "c2s.recordHotkeyModifiers"
        static let recordFormat = "c2s.recordFormat"
        static let recordSystemAudio = "c2s.recordSystemAudio"
        static let recordMicrophone = "c2s.recordMicrophone"
        static let recordShowCursor = "c2s.recordShowCursor"
        static let recordVideoFPS = "c2s.recordVideoFPS"
        static let recordVideoCodec = "c2s.recordVideoCodec"
        static let recordGIFFPS = "c2s.recordGIFFPS"
        static let recordGIFScale = "c2s.recordGIFScale"
        static let recordLivePhotoTarget = "c2s.recordLivePhotoTarget"
    }

    @Published public var hotkeyKeyCode: UInt32 = 1 {        // kVK_ANSI_S
        didSet { persist(Int(hotkeyKeyCode), forKey: Keys.hotkeyKeyCode) }
    }
    @Published public var hotkeyModifiers: UInt32 = 768 {    // cmd | shift(Carbon)
        didSet { persist(Int(hotkeyModifiers), forKey: Keys.hotkeyModifiers) }
    }
    // 2026-07-03 默认改关:普通 ⌘⇧ 前缀快捷键按慢即误触发,opt-in 更合理
    @Published public var chargeEnabled: Bool = false {
        didSet { persist(chargeEnabled, forKey: Keys.chargeEnabled) }
    }
    @Published public var doubleShiftEnabled: Bool = false { // 默认关:开启才申请 AX 权限
        didSet { persist(doubleShiftEnabled, forKey: Keys.doubleShiftEnabled) }
    }
    /// Developer ID 直发版实验能力：私有 MultitouchSupport，全局三指双击。
    @Published public var multitouchEnabled: Bool = false {
        didSet { persist(multitouchEnabled, forKey: Keys.multitouchEnabled) }
    }
    /// 晃动指针唤起(对标 Magic Pointer):默认关,免权限;晃哪就地圈选哪。
    @Published public var pointerShakeEnabled: Bool = false {
        didSet { persist(pointerShakeEnabled, forKey: Keys.pointerShakeEnabled) }
    }
    /// 覆盖层画布右键 = 退出(同 Esc);结果面板/输入框里的右键不受影响。默认开。
    @Published public var rightClickExitsOverlay: Bool = true {
        didSet { persist(rightClickExitsOverlay, forKey: Keys.rightClickExitsOverlay) }
    }
    @Published public var appearance: Appearance = .system {
        didSet {
            persist(appearance.rawValue, forKey: Keys.appearance)
            applyAppearance()
        }
    }
    @Published public var reduceEffects: Bool = false {
        didSet { persist(reduceEffects, forKey: Keys.reduceEffects) }
    }

    /// 翻译目标语言(BCP-47;空 = 跟随系统首选语言)。F10。
    @Published public var translationTargetCode: String = "" {
        didSet { persist(translationTargetCode, forKey: Keys.translationTarget) }
    }

    // MARK: - F20/F21 截图(spec §6)

    @Published public var shotHotkeyKeyCode: UInt32 = 7 {     // kVK_ANSI_X
        didSet { persist(Int(shotHotkeyKeyCode), forKey: Keys.shotHotkeyKeyCode) }
    }
    @Published public var shotHotkeyModifiers: UInt32 = 768 { // cmd | shift(Carbon)
        didSet { persist(Int(shotHotkeyModifiers), forKey: Keys.shotHotkeyModifiers) }
    }
    /// 拍后自动复制进剪贴板(PNG + TIFF 双 representation)。
    @Published public var shotCopyToClipboard: Bool = true {
        didSet { persist(shotCopyToClipboard, forKey: Keys.shotCopyToClipboard) }
    }
    /// 拍后自动按模板落盘。
    @Published public var shotAutoSave: Bool = true {
        didSet { persist(shotAutoSave, forKey: Keys.shotAutoSave) }
    }
    /// 落盘目录(空 = 默认 ~/Pictures/Ringgo,避开 Desktop 等 TCC 保护目录,spec §7)。
    @Published public var shotSaveDirectory: String = "" {
        didSet { persist(shotSaveDirectory, forKey: Keys.shotSaveDirectory) }
    }
    @Published public var shotFilenameTemplate: String = "Ringgo {date} at {time}" {
        didSet { persist(shotFilenameTemplate, forKey: Keys.shotFilenameTemplate) }
    }
    @Published public var shotImageFormat: ShotFormat = .png {
        didSet { persist(shotImageFormat.rawValue, forKey: Keys.shotImageFormat) }
    }
    /// 窗口截图合成投影(关 = 仍透明圆角,只去投影)。
    @Published public var shotWindowShadow: Bool = true {
        didSet { persist(shotWindowShadow, forKey: Keys.shotWindowShadow) }
    }
    @Published public var shotShutterSound: Bool = true {
        didSet { persist(shotShutterSound, forKey: Keys.shotShutterSound) }
    }
    @Published public var shotTrayCorner: ShotTrayCorner = .bottomLeft {
        didSet { persist(shotTrayCorner.rawValue, forKey: Keys.shotTrayCorner) }
    }
    /// 托盘自动收起(默认关;开 = N 秒无交互后托盘项消失,悬停暂停计时)。
    @Published public var shotTrayAutoDismiss: Bool = false {
        didSet { persist(shotTrayAutoDismiss, forKey: Keys.shotTrayAutoDismiss) }
    }
    @Published public var shotTrayAutoDismissSeconds: Int = 5 {
        didSet { persist(shotTrayAutoDismissSeconds, forKey: Keys.shotTrayAutoDismissSeconds) }
    }
    /// 打开截图标注编辑器时默认展开右侧搜索/AI 面板（用户拍板：默认开，可一键关闭）。
    @Published public var editorShowSearchPanelByDefault: Bool = true {
        didSet { persist(editorShowSearchPanelByDefault, forKey: Keys.editorShowSearchPanelByDefault) }
    }
    /// 统一「工具（Tools）」清单（文字工具 / 图片工具 + 自定义 Prompt）。
    public let tools = ToolsStore()

    // MARK: - F25 录制(GIF / 视频 / 实况照片)

    @Published public var recordHotkeyKeyCode: UInt32 = 22 {    // kVK_ANSI_6
        didSet { persist(Int(recordHotkeyKeyCode), forKey: Keys.recordHotkeyKeyCode) }
    }
    @Published public var recordHotkeyModifiers: UInt32 = 768 { // cmd | shift(Carbon)
        didSet { persist(Int(recordHotkeyModifiers), forKey: Keys.recordHotkeyModifiers) }
    }
    /// 上次在控制条上选的格式(下次框选沿用)。
    @Published public var recordFormat: RecordFormat = .video {
        didSet { persist(recordFormat.rawValue, forKey: Keys.recordFormat) }
    }
    @Published public var recordSystemAudio: Bool = false {
        didSet { persist(recordSystemAudio, forKey: Keys.recordSystemAudio) }
    }
    @Published public var recordMicrophone: Bool = false {
        didSet { persist(recordMicrophone, forKey: Keys.recordMicrophone) }
    }
    @Published public var recordShowCursor: Bool = true {
        didSet { persist(recordShowCursor, forKey: Keys.recordShowCursor) }
    }
    @Published public var recordVideoFPS: Int = 60 {
        didSet { persist(recordVideoFPS, forKey: Keys.recordVideoFPS) }
    }
    @Published public var recordVideoCodec: RecordVideoCodec = .h264 {
        didSet { persist(recordVideoCodec.rawValue, forKey: Keys.recordVideoCodec) }
    }
    @Published public var recordGIFFPS: Int = 15 {
        didSet { persist(recordGIFFPS, forKey: Keys.recordGIFFPS) }
    }
    @Published public var recordGIFScale: RecordGIFScale = .standard {
        didSet { persist(recordGIFScale.rawValue, forKey: Keys.recordGIFScale) }
    }
    @Published public var recordLivePhotoTarget: LivePhotoTarget = .photosLibrary {
        didSet { persist(recordLivePhotoTarget.rawValue, forKey: Keys.recordLivePhotoTarget) }
    }

    /// 落盘目录真源:设置为空时回落 ~/Pictures/Ringgo。
    public var shotSaveDirectoryURL: URL {
        if !shotSaveDirectory.isEmpty {
            return URL(fileURLWithPath: (shotSaveDirectory as NSString).expandingTildeInPath,
                       isDirectory: true)
        }
        let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures")
        return pictures.appendingPathComponent("Ringgo", isDirectory: true)
    }

    /// 登录时启动(SMAppService)。注册/注销失败会自动拨回开关,
    /// 并把原因写进 `launchAtLoginError` 供界面展示——绝不静默吞错。
    @Published public var launchAtLogin: Bool = false {
        didSet {
            guard !isLoading, !isRevertingLaunchAtLogin, launchAtLogin != oldValue else { return }
            applyLaunchAtLogin(enable: launchAtLogin, revertTo: oldValue)
        }
    }
    /// 登录项操作的用户可见提示(nil = 无异常)。
    @Published public var launchAtLoginError: String?

    private let defaults = UserDefaults.standard
    /// init 读取期间抑制 didSet 回写与登录项副作用。
    private var isLoading = true
    private var isRevertingLaunchAtLogin = false

    public init() {
        if defaults.object(forKey: Keys.hotkeyKeyCode) != nil {
            hotkeyKeyCode = UInt32(clamping: defaults.integer(forKey: Keys.hotkeyKeyCode))
        }
        if defaults.object(forKey: Keys.hotkeyModifiers) != nil {
            hotkeyModifiers = UInt32(clamping: defaults.integer(forKey: Keys.hotkeyModifiers))
        }
        if defaults.object(forKey: Keys.chargeEnabled) != nil {
            chargeEnabled = defaults.bool(forKey: Keys.chargeEnabled)
        }
        if defaults.object(forKey: Keys.doubleShiftEnabled) != nil {
            doubleShiftEnabled = defaults.bool(forKey: Keys.doubleShiftEnabled)
        }
        if defaults.object(forKey: Keys.multitouchEnabled) != nil {
            multitouchEnabled = defaults.bool(forKey: Keys.multitouchEnabled)
        }
        if defaults.object(forKey: Keys.pointerShakeEnabled) != nil {
            pointerShakeEnabled = defaults.bool(forKey: Keys.pointerShakeEnabled)
        }
        if defaults.object(forKey: Keys.rightClickExitsOverlay) != nil {
            rightClickExitsOverlay = defaults.bool(forKey: Keys.rightClickExitsOverlay)
        }
        if let raw = defaults.string(forKey: Keys.appearance),
           let restored = Appearance(rawValue: raw) {
            appearance = restored
        }
        if defaults.object(forKey: Keys.reduceEffects) != nil {
            reduceEffects = defaults.bool(forKey: Keys.reduceEffects)
        }
        if let code = defaults.string(forKey: Keys.translationTarget) {
            translationTargetCode = code
        }
        if defaults.object(forKey: Keys.shotHotkeyKeyCode) != nil {
            shotHotkeyKeyCode = UInt32(clamping: defaults.integer(forKey: Keys.shotHotkeyKeyCode))
        }
        if defaults.object(forKey: Keys.shotHotkeyModifiers) != nil {
            shotHotkeyModifiers = UInt32(clamping: defaults.integer(forKey: Keys.shotHotkeyModifiers))
        }
        if defaults.object(forKey: Keys.shotCopyToClipboard) != nil {
            shotCopyToClipboard = defaults.bool(forKey: Keys.shotCopyToClipboard)
        }
        if defaults.object(forKey: Keys.shotAutoSave) != nil {
            shotAutoSave = defaults.bool(forKey: Keys.shotAutoSave)
        }
        if let dir = defaults.string(forKey: Keys.shotSaveDirectory) {
            shotSaveDirectory = dir
        }
        if let template = defaults.string(forKey: Keys.shotFilenameTemplate), !template.isEmpty {
            shotFilenameTemplate = template
        }
        if let raw = defaults.string(forKey: Keys.shotImageFormat),
           let restored = ShotFormat(rawValue: raw) {
            shotImageFormat = restored
        }
        if defaults.object(forKey: Keys.shotWindowShadow) != nil {
            shotWindowShadow = defaults.bool(forKey: Keys.shotWindowShadow)
        }
        if defaults.object(forKey: Keys.shotShutterSound) != nil {
            shotShutterSound = defaults.bool(forKey: Keys.shotShutterSound)
        }
        if let raw = defaults.string(forKey: Keys.shotTrayCorner),
           let restored = ShotTrayCorner(rawValue: raw) {
            shotTrayCorner = restored
        }
        if defaults.object(forKey: Keys.shotTrayAutoDismiss) != nil {
            shotTrayAutoDismiss = defaults.bool(forKey: Keys.shotTrayAutoDismiss)
        }
        if defaults.object(forKey: Keys.shotTrayAutoDismissSeconds) != nil {
            shotTrayAutoDismissSeconds = defaults.integer(forKey: Keys.shotTrayAutoDismissSeconds)
        }
        if defaults.object(forKey: Keys.editorShowSearchPanelByDefault) != nil {
            editorShowSearchPanelByDefault = defaults.bool(forKey: Keys.editorShowSearchPanelByDefault)
        }
        if defaults.object(forKey: Keys.recordHotkeyKeyCode) != nil {
            recordHotkeyKeyCode = UInt32(clamping: defaults.integer(forKey: Keys.recordHotkeyKeyCode))
        }
        if defaults.object(forKey: Keys.recordHotkeyModifiers) != nil {
            recordHotkeyModifiers = UInt32(clamping: defaults.integer(forKey: Keys.recordHotkeyModifiers))
        }
        if let raw = defaults.string(forKey: Keys.recordFormat),
           let restored = RecordFormat(rawValue: raw) {
            recordFormat = restored
        }
        if defaults.object(forKey: Keys.recordSystemAudio) != nil {
            recordSystemAudio = defaults.bool(forKey: Keys.recordSystemAudio)
        }
        if defaults.object(forKey: Keys.recordMicrophone) != nil {
            recordMicrophone = defaults.bool(forKey: Keys.recordMicrophone)
        }
        if defaults.object(forKey: Keys.recordShowCursor) != nil {
            recordShowCursor = defaults.bool(forKey: Keys.recordShowCursor)
        }
        if defaults.object(forKey: Keys.recordVideoFPS) != nil {
            let fps = defaults.integer(forKey: Keys.recordVideoFPS)
            recordVideoFPS = [30, 60].contains(fps) ? fps : 60
        }
        if let raw = defaults.string(forKey: Keys.recordVideoCodec),
           let restored = RecordVideoCodec(rawValue: raw) {
            recordVideoCodec = restored
        }
        if defaults.object(forKey: Keys.recordGIFFPS) != nil {
            let fps = defaults.integer(forKey: Keys.recordGIFFPS)
            recordGIFFPS = [10, 15, 20, 30].contains(fps) ? fps : 15
        }
        if let raw = defaults.string(forKey: Keys.recordGIFScale),
           let restored = RecordGIFScale(rawValue: raw) {
            recordGIFScale = restored
        }
        if let raw = defaults.string(forKey: Keys.recordLivePhotoTarget),
           let restored = LivePhotoTarget(rawValue: raw) {
            recordLivePhotoTarget = restored
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
        isLoading = false
        applyAppearance()
    }

    var triggerConfig: TriggerConfig {
        TriggerConfig(keyCode: hotkeyKeyCode,
                      carbonModifiers: hotkeyModifiers,
                      chargeEnabled: chargeEnabled,
                      chargeThresholdMs: 250,
                      doubleShiftEnabled: doubleShiftEnabled,
                      shotKeyCode: shotHotkeyKeyCode,
                      shotCarbonModifiers: shotHotkeyModifiers,
                      recordKeyCode: recordHotkeyKeyCode,
                      recordCarbonModifiers: recordHotkeyModifiers)
    }

    /// 跟随系统 = 置回 nil(还原系统外观)。
    public func applyAppearance() {
        switch appearance {
        case .system: NSApplication.shared.appearance = nil
        case .dark: NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        case .light: NSApplication.shared.appearance = NSAppearance(named: .aqua)
        }
    }

    private func persist(_ value: Any, forKey key: String) {
        guard !isLoading else { return }
        defaults.set(value, forKey: key)
    }

    private func applyLaunchAtLogin(enable: Bool, revertTo previous: Bool) {
        launchAtLoginError = nil
        let service = SMAppService.mainApp
        do {
            if enable {
                guard service.status != .enabled else { return }
                try service.register()
                // 注册成功但被系统拦在「登录项」待批状态时,给出指引而不拨回。
                if service.status == .requiresApproval {
                    launchAtLoginError = L10n.t("settings.launch.requires_approval",
                                                "已申请，请在「系统设置 → 通用 → 登录项」中允许 Ringgo。")
                }
            } else {
                guard service.status == .enabled else { return }
                try service.unregister()
            }
        } catch {
            isRevertingLaunchAtLogin = true
            launchAtLogin = previous
            isRevertingLaunchAtLogin = false
            launchAtLoginError = enable
                ? L10n.f("settings.launch.enable_failed", "无法开启「登录时启动」:%@", error.localizedDescription)
                : L10n.f("settings.launch.disable_failed", "无法关闭「登录时启动」:%@", error.localizedDescription)
        }
    }
}
