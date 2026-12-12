import AppKit
import ApplicationServices
import Carbon
import os

let lookupLog = Logger(subsystem: "dev.ringgo.Ringgo", category: "lookup")

/// 从前台 App 读到的选中文字。
struct SelectedText {
    enum Origin: Equatable {
        /// 辅助功能 kAXSelectedTextAttribute。
        case accessibility
        /// ⌘C 兜底(读完已还原剪贴板)。
        case copy
    }

    let text: String
    let origin: Origin
    /// 焦点元素(可写回时用于「替换选中文字」)。
    let element: AXUIElement?
    /// 选区可经 AX 直接写回(kAXSelectedTextAttribute 可设置)。
    let canSetSelectedText: Bool
    /// 来源是可编辑文本(AX 值或选区可设置)→ 翻译卡提供「替换选中文字」。
    let isEditable: Bool
    let app: NSRunningApplication?
}

/// ⌥S 取词:先 AX,读不到再 ⌘C 兜底(可关),剪贴板原样还原。
/// AX 调用是同步 IPC,对卡死的 App 会阻塞 —— 一律加消息超时并放到后台线程。
@MainActor
final class SelectionReader {

    var pasteboard: PasteboardAccess = NSPasteboard.general
    /// ⌘C 后等剪贴板变化的上限。多数 App 20–60ms 内写好;Electron/网页偶尔 >150ms。
    var copyTimeout: Duration = .milliseconds(350)

    static var isAccessibilityTrusted: Bool { AXIsProcessTrusted() }

    /// 弹系统「辅助功能」授权提示(只在用户确认后调用)。
    static func requestAccessibilityTrust() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    func read(allowCopyFallback: Bool) async -> SelectedText? {
        let app = NSWorkspace.shared.frontmostApplication
        guard Self.isAccessibilityTrusted else { return nil } // 没权限:AX 读不到,⌘C 也发不出去
        let pid = app?.processIdentifier
        let axResult = await Task.detached(priority: .userInitiated) {
            Self.readViaAccessibility(pid: pid)
        }.value

        if let axResult, let text = axResult.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return SelectedText(text: text, origin: .accessibility, element: axResult.element,
                                canSetSelectedText: axResult.canSetSelectedText,
                                isEditable: axResult.isEditable, app: app)
        }
        guard allowCopyFallback else { return nil }
        guard let text = await readViaCopy(),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return SelectedText(text: text, origin: .copy, element: axResult?.element,
                            canSetSelectedText: false,
                            isEditable: axResult?.isEditable ?? false, app: app)
    }

    // MARK: - AX

    struct AXRead {
        let element: AXUIElement
        let text: String?
        let canSetSelectedText: Bool
        let isEditable: Bool
    }

    nonisolated static func readViaAccessibility(pid: pid_t?) -> AXRead? {
        guard let element = focusedElement(pid: pid) else { return nil }
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &value)
        let text = status == .success ? value as? String : nil
        let canSetSelected = isSettable(element, kAXSelectedTextAttribute)
        let editable = canSetSelected || isSettable(element, kAXValueAttribute)
        return AXRead(element: element, text: text, canSetSelectedText: canSetSelected, isEditable: editable)
    }

    nonisolated private static func focusedElement(pid: pid_t?) -> AXUIElement? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.3)
        if let element = copyElement(system, kAXFocusedUIElementAttribute) { return element }
        // 部分 App 系统级查询失败,退到「前台 App 的焦点元素」
        guard let pid else { return nil }
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.3)
        return copyElement(appElement, kAXFocusedUIElementAttribute)
    }

    nonisolated private static func copyElement(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    nonisolated private static func isSettable(_ element: AXUIElement, _ attribute: String) -> Bool {
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, attribute as CFString, &settable) == .success else { return false }
        return settable.boolValue
    }

    // MARK: - ⌘C 兜底

    /// 模拟 ⌘C → 读剪贴板 → 原样还原。剪贴板没变化 = 没有选中内容(大多数 App 无选区时 ⌘C 不写剪贴板)。
    func readViaCopy() async -> String? {
        let before = pasteboard.changeCount
        let snapshot = PasteboardSnapshot.capture(pasteboard)
        Self.postKeyStroke(keyCode: CGKeyCode(kVK_ANSI_C), flags: .maskCommand)

        let clock = ContinuousClock()
        let deadline = clock.now + copyTimeout
        while pasteboard.changeCount == before, clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(8))
        }
        guard pasteboard.changeCount != before else { return nil }
        let text = pasteboard.string(forType: .string)
        snapshot.restore(to: pasteboard)
        return text
    }

    /// 合成按键。显式只带 flags:用户此刻多半还按着 ⌥(⌥S 刚按下),
    /// 不能让它混成 ⌥⌘C(很多 App 里是「拷贝样式」)。
    nonisolated static func postKeyStroke(keyCode: CGKeyCode, flags: CGEventFlags) {
        let source = CGEventSource(stateID: .privateState)
        let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        down?.flags = flags
        up?.flags = flags
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }

    // MARK: - 替换选中文字

    enum ReplaceResult: Equatable { case accessibility, paste, failed }

    /// 先 AX 直接写回选区;不行就「临时写剪贴板 → 激活来源 App → ⌘V → 还原剪贴板」。
    /// 调用方应先收起浮窗(粘贴需要来源 App 的窗口拿回键盘焦点)。
    func replace(_ selection: SelectedText, with replacement: String) async -> ReplaceResult {
        if let element = selection.element, selection.canSetSelectedText {
            let status = await Task.detached(priority: .userInitiated) {
                AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, replacement as CFTypeRef)
            }.value
            if status == .success { return .accessibility }
            lookupLog.info("replace: AX write failed (\(status.rawValue)), falling back to paste")
        }
        guard Self.isAccessibilityTrusted else { return .failed }
        let snapshot = PasteboardSnapshot.capture(pasteboard)
        let written = PasteboardSnapshot.writeTransientString(replacement, to: pasteboard)
        selection.app?.activate()
        try? await Task.sleep(for: .milliseconds(120))
        Self.postKeyStroke(keyCode: CGKeyCode(kVK_ANSI_V), flags: .maskCommand)
        // 目标 App 异步读剪贴板,留足时间再还原;期间用户若自己复制了新内容(changeCount 变了)就不覆盖
        try? await Task.sleep(for: .milliseconds(450))
        if pasteboard.changeCount == written { snapshot.restore(to: pasteboard) }
        return .paste
    }
}
