import AppKit
import Carbon
import SwiftUI

/// System Settings / Raycast 风格的全局热键录制器。
///
/// 录制期间会暂停 Carbon 热键与蓄力监听，否则按下当前组合时事件会先被全局
/// 热键消费，反而唤起覆盖层，设置窗口收不到这次 keyDown。
/// F20 起参数化:圈选热键与截图热键复用同一录制器(binding + 默认值 + 撞车检查)。
@MainActor
struct HotkeyRecorderRow: View {
    @EnvironmentObject private var coordinator: AppCoordinator

    let label: String
    let helperIdle: String
    @Binding var keyCode: UInt32
    @Binding var modifiers: UInt32
    let defaultKeyCode: UInt32
    let defaultModifiers: UInt32
    let resetHelp: String
    /// 与另一枚热键撞车检查(返回提示 = 拒绝该组合)。
    var conflictCheck: (UInt32, UInt32) -> String? = { _, _ in nil }

    @State private var isRecording = false
    @State private var modifierPreview: NSEvent.ModifierFlags = []
    @State private var monitor: Any?
    @State private var validationMessage: String?
    @State private var validationTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent(label) {
                HStack(spacing: 8) {
                    Button(action: toggleRecording) {
                        recorderWell
                    }
                    .buttonStyle(.plain)
                    .help(isRecording ? L10n.t("hotkey.help_recording", "按 Esc 取消录制")
                                      : L10n.t("hotkey.help_idle", "点按以更改快捷键"))
                    .accessibilityLabel(label)
                    .accessibilityValue(isRecording
                                        ? L10n.t("hotkey.recording", "正在录制")
                                        : HotkeySymbols.spokenDescription(
                                            keyCode: keyCode,
                                            carbonModifiers: modifiers))
                    .accessibilityHint(isRecording ? L10n.t("hotkey.hint_recording", "按下新的组合键")
                                                   : L10n.t("hotkey.hint_idle", "按下以录制新快捷键"))

                    if !isDefault {
                        Button {
                            keyCode = defaultKeyCode
                            modifiers = defaultModifiers
                        } label: {
                            Image(systemName: "arrow.counterclockwise")
                        }
                        .buttonStyle(.borderless)
                        .help(resetHelp)
                        .transition(.opacity)
                    }
                }
            }

            Text(helperText)
                .font(.caption)
                .foregroundStyle(validationMessage == nil ? AnyShapeStyle(.secondary)
                                                          : AnyShapeStyle(Color.red))
        }
        .animation(.easeOut(duration: 0.15), value: isDefault)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            stopRecording()
        }
        .onDisappear { stopRecording() }
    }

    private var recorderWell: some View {
        Group {
            if isRecording {
                if modifierPreview.intersection(.deviceIndependentFlagsMask).isEmpty {
                    Text(L10n.t("hotkey.enter_new", "输入新快捷键…"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 112, minHeight: 26)
                } else {
                    HotkeyKeycaps(parts: HotkeySymbols.modifierParts(from: modifierPreview),
                                  pressed: true)
                        .frame(minWidth: 112, minHeight: 26)
                }
            } else {
                HotkeyKeycaps(
                    parts: HotkeySymbols.parts(keyCode: keyCode,
                                               carbonModifiers: modifiers)
                )
                .frame(minWidth: 112, minHeight: 26)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(isRecording ? Color.accentColor
                                          : Color(nsColor: .separatorColor),
                              lineWidth: isRecording ? 2 : 0.5)
        )
        .background {
            if isRecording {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(Color.accentColor.opacity(0.28), lineWidth: 3)
                    .padding(-2)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private var helperText: String {
        if let validationMessage { return validationMessage }
        if isRecording { return L10n.t("hotkey.helper_recording", "按下新的组合键；Esc 取消。") }
        return helperIdle
    }

    private var isDefault: Bool {
        keyCode == defaultKeyCode && modifiers == defaultModifiers
    }

    private func toggleRecording() {
        isRecording ? stopRecording() : startRecording()
    }

    private func startRecording() {
        guard monitor == nil else { return }
        validationTask?.cancel()
        validationMessage = nil
        modifierPreview = []
        isRecording = true
        coordinator.beginHotkeyRecording()

        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
            let eventType = event.type
            let eventFlags = event.modifierFlags
            let eventKeyCode = event.keyCode
            MainActor.assumeIsolated {
                switch eventType {
                case .flagsChanged:
                    modifierPreview = eventFlags
                case .keyDown:
                    handleRecorded(keyCode: eventKeyCode, modifierFlags: eventFlags)
                default:
                    break
                }
            }
            // 修饰键状态必须继续交给系统；普通按键在录制期间不再触发窗口控件。
            return eventType == .keyDown ? nil : event
        }
    }

    private func stopRecording() {
        guard isRecording || monitor != nil else { return }
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        modifierPreview = []
        isRecording = false
        coordinator.endHotkeyRecording()
    }

    private func handleRecorded(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) {
        if keyCode == UInt16(kVK_Escape) {
            stopRecording()
            return
        }

        let carbon = HotkeySymbols.carbonModifiers(from: modifierFlags)
        guard carbon != 0 else {
            NSSound.beep()
            showValidation(L10n.t("hotkey.need_modifier", "全局热键需包含至少一个修饰键（⌘⌥⌃⇧）。"))
            return
        }
        if let conflict = conflictCheck(UInt32(keyCode), carbon) {
            NSSound.beep()
            showValidation(conflict)
            return
        }

        self.keyCode = UInt32(keyCode)
        self.modifiers = carbon
        stopRecording()
    }

    private func showValidation(_ message: String) {
        validationTask?.cancel()
        validationMessage = message
        validationTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled else { return }
            validationMessage = nil
        }
    }
}

/// 可在设置页与欢迎页复用的只读键帽组。
struct HotkeyKeycaps: View {
    let parts: [String]
    var pressed = false

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                Text(part)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .frame(minWidth: 22, minHeight: 22)
                    .padding(.horizontal, part.count > 2 ? 4 : 0)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(pressed ? Color.accentColor.opacity(0.14)
                                          : Color(nsColor: .controlColor))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
                    )
                    .shadow(color: .black.opacity(0.08), radius: 1, y: 1)
            }
        }
        .fixedSize()
    }
}

enum HotkeySymbols {
    // Carbon 修饰键位：cmd=256、shift=512、option=2048、control=4096。
    static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var bits: UInt32 = 0
        if flags.contains(.command) { bits |= 256 }
        if flags.contains(.shift) { bits |= 512 }
        if flags.contains(.option) { bits |= 2048 }
        if flags.contains(.control) { bits |= 4096 }
        return bits
    }

    static func parts(keyCode: UInt32, carbonModifiers: UInt32) -> [String] {
        var result: [String] = []
        if carbonModifiers & 4096 != 0 { result.append("⌃") }
        if carbonModifiers & 2048 != 0 { result.append("⌥") }
        if carbonModifiers & 512 != 0 { result.append("⇧") }
        if carbonModifiers & 256 != 0 { result.append("⌘") }
        result.append(keyName(keyCode))
        return result
    }

    static func modifierParts(from flags: NSEvent.ModifierFlags) -> [String] {
        var result: [String] = []
        if flags.contains(.control) { result.append("⌃") }
        if flags.contains(.option) { result.append("⌥") }
        if flags.contains(.shift) { result.append("⇧") }
        if flags.contains(.command) { result.append("⌘") }
        return result
    }

    static func spokenDescription(keyCode: UInt32, carbonModifiers: UInt32) -> String {
        var result: [String] = []
        if carbonModifiers & 4096 != 0 { result.append("Control") }
        if carbonModifiers & 2048 != 0 { result.append("Option") }
        if carbonModifiers & 512 != 0 { result.append("Shift") }
        if carbonModifiers & 256 != 0 { result.append("Command") }
        result.append(keyName(keyCode))
        return result.joined(separator: " ")
    }

    private static let names: [UInt32: String] = [
        0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C", 9: "V",
        11: "B", 12: "Q", 13: "W", 14: "E", 15: "R", 16: "Y", 17: "T",
        18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 24: "=", 25: "9", 26: "7",
        27: "-", 28: "8", 29: "0", 30: "]", 31: "O", 32: "U", 33: "[", 34: "I", 35: "P",
        37: "L", 38: "J", 39: "'", 40: "K", 41: ";", 42: "\\", 43: ",", 44: "/", 45: "N",
        46: "M", 47: ".", 50: "`",
        36: "↩", 48: "⇥", 51: "⌫", 53: "⎋", 76: "⌤",
        115: "↖", 116: "⇞", 117: "⌦", 119: "↘", 121: "⇟",
        123: "←", 124: "→", 125: "↓", 126: "↑",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7",
        100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12", 105: "F13",
        107: "F14", 113: "F15",
    ]

    static func keyName(_ code: UInt32) -> String {
        if code == 49 { return L10n.t("key.space", "空格") } // 空格键:随语言显示 Space/スペース
        return names[code] ?? L10n.f("key.generic", "键%d", Int(code))
    }

    /// Carbon 虚拟键码 → SwiftUI KeyEquivalent（用于菜单栏实时展示用户改键后的真实快捷键）。
    static func keyEquivalent(for code: UInt32) -> KeyEquivalent? {
        switch code {
        case 36: return .return
        case 48: return .tab
        case 49: return .space
        case 51: return .delete
        case 53: return .escape
        case 115: return .home
        case 116: return .pageUp
        case 117: return .deleteForward
        case 119: return .end
        case 121: return .pageDown
        case 123: return .leftArrow
        case 124: return .rightArrow
        case 125: return .downArrow
        case 126: return .upArrow
        default:
            guard let name = names[code], name.count == 1, let ch = name.lowercased().first else {
                return nil
            }
            return KeyEquivalent(ch)
        }
    }

    /// Carbon 修饰键位 → SwiftUI.EventModifiers。
    static func eventModifiers(from carbonModifiers: UInt32) -> SwiftUI.EventModifiers {
        var result: SwiftUI.EventModifiers = []
        if carbonModifiers & 256 != 0 { result.insert(.command) }
        if carbonModifiers & 512 != 0 { result.insert(.shift) }
        if carbonModifiers & 2048 != 0 { result.insert(.option) }
        if carbonModifiers & 4096 != 0 { result.insert(.control) }
        return result
    }
}

extension View {
    /// 动态绑定菜单快捷键展示（跟随 SettingsStore 实时变化，不再写死 ⌘⇧S/X/6）。
    @ViewBuilder
    func dynamicKeyboardShortcut(keyCode: UInt32, carbonModifiers: UInt32) -> some View {
        if let key = HotkeySymbols.keyEquivalent(for: keyCode) {
            keyboardShortcut(key, modifiers: HotkeySymbols.eventModifiers(from: carbonModifiers))
        } else {
            self
        }
    }
}
