import AppKit
import CoreGraphics
import Foundation
import C2SCore

/// 触发事件(HotkeyManager → AppCoordinator)。
public enum TriggerEvent: Sendable, Equatable {
    case hotkey
    case menuBar
    case doubleShift
    case threeFingerDoubleTap
    /// 晃动指针唤起;参数 = 晃动中心(AppKit 全局坐标),覆盖层出来后在这一点落一次轻点。
    case pointerShake(CGPoint)
    /// 按住 ⌘⇧ 开始蓄力(coordinator 借这 ~250ms 并行预抓屏,松手即冻结零空窗)。
    case chargeBegan
    case chargeFired
    case chargeCancelled
    /// F20 截图模式:全局热键(默认 ⌘⇧X)。
    case shotHotkey
    /// F20 截图模式:菜单栏「截图」。
    case shotMenu
    /// F20 截图模式:直拍当前屏全屏(菜单栏「截取全屏」/ c2s://shot?mode=full,不进覆盖层)。
    case shotFullScreen
    /// F25 录制:全局热键(默认 ⌘⇧6)。框选前 = 进框选;就绪 = 开始;录制中 = 停止。
    case recordHotkey
    /// F25 录制:菜单栏「录制屏幕」/ c2s://record。
    case recordMenu
    /// 划词:全局热键(默认 ⌥S)读前台 App 的选中文字,不冻结屏幕。
    case selectionHotkey
}

/// 覆盖层模式(spec §1/§8):热键定意图,共享底座、平行模式。
/// search = 圈选即搜(选区常驻);shot = 松手/点击即快门,覆盖层立刻退场。
public enum OverlayMode: Sendable, Equatable {
    case search
    case shot
    /// F25 录制框选:复用截图覆盖层的拖拽/点窗/⏎ 全屏,选完不拍照而是进录制就绪。
    case record
}

/// 触发配置(SettingsStore → HotkeyManager)。
public struct TriggerConfig: Equatable, Sendable {
    /// Carbon 虚拟键码(默认 1 = kVK_ANSI_S)。
    public var keyCode: UInt32
    /// Carbon 修饰键(默认 768 = cmdKey(256) | shiftKey(512))。
    public var carbonModifiers: UInt32
    public var chargeEnabled: Bool
    public var chargeThresholdMs: Int
    /// 双击 Shift:默认关(需要辅助功能权限,开启才申请)。
    public var doubleShiftEnabled: Bool
    /// F20 截图热键(默认 7 = kVK_ANSI_X)。
    public var shotKeyCode: UInt32
    /// F20 截图热键修饰键(默认 ⌘⇧,避开系统占用的 ⌘⇧3/4/5)。
    public var shotCarbonModifiers: UInt32
    /// F25 录制热键(默认 22 = kVK_ANSI_6,紧挨系统 ⌘⇧5 录屏)。
    public var recordKeyCode: UInt32
    public var recordCarbonModifiers: UInt32
    /// 划词热键(默认关;由 SelectionTranslateSettings 开启并填 ⌥S = 1 / optionKey 2048)。
    public var selectionEnabled: Bool = false
    public var selectionKeyCode: UInt32 = 1
    public var selectionCarbonModifiers: UInt32 = 2048

    public init(keyCode: UInt32 = 1,
                carbonModifiers: UInt32 = 768,
                chargeEnabled: Bool = false,
                chargeThresholdMs: Int = 250,
                doubleShiftEnabled: Bool = false,
                shotKeyCode: UInt32 = 7,
                shotCarbonModifiers: UInt32 = 768,
                recordKeyCode: UInt32 = 22,
                recordCarbonModifiers: UInt32 = 768) {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers
        self.chargeEnabled = chargeEnabled
        self.chargeThresholdMs = chargeThresholdMs
        self.doubleShiftEnabled = doubleShiftEnabled
        self.shotKeyCode = shotKeyCode
        self.shotCarbonModifiers = shotCarbonModifiers
        self.recordKeyCode = recordKeyCode
        self.recordCarbonModifiers = recordCarbonModifiers
    }
}

/// 一次抓屏结果:静帧 + 唯一坐标真源(P0)。
public struct CaptureResult: @unchecked Sendable {
    public let image: CGImage
    public let context: DisplayContext
    public init(image: CGImage, context: DisplayContext) {
        self.image = image
        self.context = context
    }
}

/// Lens 图搜的「面板内表单上传」载荷。
///
/// 为什么不是 URL:实测(2026-07-02)Lens 结果页与**上传会话绑定**
/// (跨会话打开显示 "Image not found … not associated with your account"),
/// 且风控网络下匿名客户端一律 403。所以上传必须发生在展示它的同一个
/// WKWebView 会话里 —— 用自动提交的 multipart 表单做顶层 POST 导航(免 CORS),
/// WebView 跟随 303 直接落在结果页。
public struct LensUploadPayload {
    /// 自动提交的上传表单(内嵌 base64 图片)。
    public let html: String
    /// loadHTMLString 的 baseURL(决定 Referer/Origin 语义)。
    public let baseURL: URL
    /// 重试计数:变化时 WebView 重新提交同一张图。
    public let attempt: Int

    public init(html: String, baseURL: URL, attempt: Int) {
        self.html = html
        self.baseURL = baseURL
        self.attempt = attempt
    }
}

/// prompt 包装型查询的模式(F10 选区翻译 / F15 可视化与图片编辑):
/// 真实查询 = prompt 包装 + Google AI Mode,药丸显示用户可编辑的原文/指令,
/// 提交时由 coordinator 按模式重新包装;新普通搜索一律退出模式。
public enum QueryPromptMode: Equatable, Sendable {
    case translate
    case visualize
    case editImage
    case custom(String)
}

/// 结果面板药丸里的模式 chip(nil = 普通搜索,无 chip)。
public struct QueryModeChip: Equatable, Sendable {
    public let mode: QueryPromptMode
    /// SF Symbol 名。
    public let icon: String
    public let label: String

    public init(mode: QueryPromptMode, icon: String, label: String) {
        self.mode = mode
        self.icon = icon
        self.label = label
    }
}

/// 一次性结果框内容（翻译 / 解释 / 总结 / 润色等无需多轮追问的 Prompt 型工具，无 AI Mode 网页杂音）。
public struct OneShotResultContent {
    public enum Body {
        case loading(String)
        /// 还在写:先显示已有的部分,不能复制(半截译文)。
        case partial(String)
        /// `note` = 正文下面的一行小字,不会被复制。
        case text(String, note: String? = nil)
        case error(message: String, actions: [Action])
        /// 要用户处理的网页(Google 人机验证)。
        case page(NSView, actions: [Action])
        /// 未配置 OpenAI 兼容接口时的答案隔离兜底（剥离 AI Mode 顶栏/提问气泡/底部追问框，仅保留正文）。
        case isolatedWeb(URL)
    }

    /// 提示下面的按钮;第一个是主要动作。
    public struct Action {
        public let title: String
        public let handler: () -> Void
    }

    public let title: String
    public let icon: String
    public let subtitle: String?
    public let body: Body

    public init(title: String, icon: String, subtitle: String? = nil, body: Body) {
        self.title = title
        self.icon = icon
        self.subtitle = subtitle
        self.body = body
    }
}

/// 底部结果面板内容状态(ui-style §4.6)。
public enum ResultContent {
    case hidden
    /// 骨架 +(可选)乐观预填的 query。
    case loading(query: String?)
    case web(URL)
    /// Lens 图搜:面板 WebView 内表单上传(见 LensUploadPayload 注释)。
    case lensUpload(LensUploadPayload)
    /// 一次性纯文本 / 隔离答案结果框（翻译、解释、总结、润色等无需后续讨论的工具）。
    case oneShot(OneShotResultContent)
    /// 原生错误卡;绝不把错误串当搜索词(features §8)。
    /// login:被 Google 风控(403)时的恢复动作 —— 在面板里登录 Google 一次。
    case error(message: String, retry: (() -> Void)?, login: (() -> Void)?)
}
