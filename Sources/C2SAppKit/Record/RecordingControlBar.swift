import SwiftUI

/// F25 录制控制条(浮在选区下方的玻璃胶囊;自身不入镜——ScreenRecorder 排除了 Ringgo 全部窗口)。
/// 就绪:格式 · 声音/光标开关 · 开始 · 取消;录制中:计时 · 暂停 · 重录 · 丢弃 · 停止;
/// 收尾:进度提示。
struct RecordingControlBar: View {
    @ObservedObject var controller: RecordingController
    @ObservedObject var settings: SettingsStore

    var body: some View {
        Group {
            switch controller.phase {
            case .ready:
                readyBar
            case .starting, .recording:
                recordingBar
            case .finishing:
                finishingBar
            case .idle:
                EmptyView()
            }
        }
        .padding(5)
        .toolbarGlass(in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
        .fixedSize()
        .padding(18) // 投影留白:面板窗口比胶囊大出投影范围,不被窗口边界裁出硬边
    }

    // MARK: 就绪

    private var readyBar: some View {
        HStack(spacing: 4) {
            formatPicker
            separator
            toggleButton(isOn: audioAvailable && settings.recordSystemAudio,
                         on: "speaker.wave.2.fill", off: "speaker.slash",
                         label: L10n.t("record.system_audio", "系统声音"),
                         disabled: !audioAvailable) {
                settings.recordSystemAudio.toggle()
            }
            toggleButton(isOn: micAvailable && settings.recordMicrophone,
                         on: "mic.fill", off: "mic.slash",
                         label: micAvailable || !audioAvailable
                             ? L10n.t("record.microphone", "麦克风")
                             : L10n.t("record.microphone_requires_15", "录麦克风需要 macOS 15 或更新版本"),
                         disabled: !micAvailable) {
                controller.toggleMicrophone()
            }
            toggleButton(isOn: settings.recordShowCursor,
                         on: "cursorarrow", off: "cursorarrow.slash",
                         label: L10n.t("record.cursor", "显示光标"),
                         disabled: false) {
                settings.recordShowCursor.toggle()
            }
            separator
            Button {
                controller.startRecording()
            } label: {
                HStack(spacing: 6) {
                    Circle().fill(Color.white).frame(width: 8, height: 8)
                    Text(L10n.t("record.start", "开始录制"))
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                }
                .fixedSize()
                .foregroundStyle(.white)
                .padding(.horizontal, 13)
                .frame(height: 30)
                .background(Capsule().fill(Color.red))
                .contentShape(Capsule())
            }
            .buttonStyle(RecordPressStyle())
            .keyboardShortcut(.defaultAction)
            .help(L10n.t("record.start_help", "开始录制(⏎)"))
            iconButton("xmark", label: L10n.t("record.cancel", "取消(Esc)")) {
                controller.cancel()
            }
            .keyboardShortcut(.cancelAction)
        }
    }

    private var audioAvailable: Bool { settings.recordFormat.supportsAudio }

    private var micAvailable: Bool {
        guard audioAvailable else { return false }
        if #available(macOS 15.0, *) { return true }
        return false
    }

    private var formatPicker: some View {
        HStack(spacing: 1) {
            ForEach(SettingsStore.RecordFormat.allCases) { format in
                let selected = settings.recordFormat == format
                Button {
                    settings.recordFormat = format
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: format.symbol)
                            .font(.system(size: 11.5, weight: .medium))
                        Text(format.label)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                    }
                    .fixedSize()
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .foregroundStyle(selected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.primary))
                    .background(Capsule().fill(selected ? Color.accentColor.opacity(0.16) : .clear))
                    .contentShape(Capsule())
                }
                .buttonStyle(RecordPressStyle())
                .help(format == .livePhoto
                      ? L10n.t("record.format.live_help", "实况照片:建议录 3 秒左右,关键帧取正中间")
                      : format.label)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    // MARK: 录制中

    private var recordingBar: some View {
        HStack(spacing: 4) {
            HStack(spacing: 7) {
                RecordingDot(paused: controller.isPaused || controller.phase == .starting)
                Text(verbatim: Self.format(controller.elapsed))
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .frame(minWidth: 44, alignment: .leading)
            }
            .padding(.leading, 10)
            .padding(.trailing, 4)
            separator
            iconButton(controller.isPaused ? "play.fill" : "pause.fill",
                       label: controller.isPaused
                           ? L10n.t("record.resume", "继续")
                           : L10n.t("record.pause", "暂停")) {
                controller.togglePause()
            }
            .disabled(controller.phase != .recording)
            iconButton("arrow.counterclockwise", label: L10n.t("record.restart", "重新录制")) {
                controller.restart()
            }
            .disabled(controller.phase != .recording)
            iconButton("trash", label: L10n.t("record.discard", "丢弃这段录制")) {
                controller.cancel()
            }
            .keyboardShortcut(.cancelAction)
            separator
            Button {
                controller.stop()
            } label: {
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(Color.white)
                        .frame(width: 9, height: 9)
                    Text(L10n.t("record.stop", "停止"))
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                }
                .fixedSize()
                .foregroundStyle(.white)
                .padding(.horizontal, 13)
                .frame(height: 30)
                .background(Capsule().fill(Color.red))
                .contentShape(Capsule())
            }
            .buttonStyle(RecordPressStyle())
            .disabled(controller.phase != .recording)
            .help(L10n.f("record.stop_help_dynamic",
                         "停止录制（也可按 %@ 或点状态栏）",
                         HotkeySymbols.parts(keyCode: settings.recordHotkeyKeyCode,
                                             carbonModifiers: settings.recordHotkeyModifiers).joined()))
        }
    }

    // MARK: 收尾

    private var finishingBar: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(controller.finishingMessage)
                .font(.system(size: 12.5, weight: .medium))
        }
        .padding(.horizontal, 12)
        .frame(height: 30)
    }

    // MARK: 零件

    private var separator: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.14))
            .frame(width: 0.5, height: 18)
            .padding(.horizontal, 3)
    }

    private func iconButton(_ symbol: String, label: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12.5, weight: .medium))
                .frame(width: 30, height: 30)
                .contentShape(Circle())
        }
        .buttonStyle(RecordIconStyle())
        .help(label)
        .accessibilityLabel(label)
    }

    private func toggleButton(isOn: Bool, on: String, off: String, label: String,
                              disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: isOn ? on : off)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(isOn ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                .frame(width: 30, height: 30)
                .background(Circle().fill(isOn ? Color.accentColor.opacity(0.14) : .clear))
                .contentShape(Circle())
        }
        .buttonStyle(RecordIconStyle())
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityValue(isOn ? L10n.t("common.on", "开") : L10n.t("common.off", "关"))
    }

    static func format(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded(.down))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}

/// 录制中的红点:呼吸闪烁;暂停/启动中静止变灰。
private struct RecordingDot: View {
    let paused: Bool
    @State private var dim = false

    var body: some View {
        Circle()
            .fill(paused ? Color.secondary : Color.red)
            .frame(width: 9, height: 9)
            .opacity(paused ? 1 : (dim ? 0.35 : 1))
            .onAppear { restart() }
            .onChange(of: paused) { _, _ in restart() }
    }

    private func restart() {
        dim = false
        guard !paused else { return }
        withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { dim = true }
    }
}

private struct RecordPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// 图标钮:悬停淡底、按下微缩。
private struct RecordIconStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        RecordIconBody(configuration: configuration)
    }

    private struct RecordIconBody: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovered = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .background(Circle().fill(Color.primary.opacity(hovered && isEnabled ? 0.09 : 0)))
                .scaleEffect(configuration.isPressed ? 0.9 : 1)
                .opacity(isEnabled ? 1 : 0.4)
                .onHover { hovered = $0 }
                .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
        }
    }
}

/// 选区外框(全屏透明窗,不吃鼠标):就绪时框外压暗 + 白色虚线框;录制中只留一圈红框。
struct RecordingFrameView: View {
    /// 选区(本屏点坐标,左上原点)。
    let region: CGRect
    @ObservedObject var controller: RecordingController

    var body: some View {
        let recording = controller.phase != .ready
        ZStack(alignment: .topLeading) {
            if !recording {
                Canvas { ctx, size in
                    var path = Path(CGRect(origin: .zero, size: size))
                    path.addRect(region)
                    ctx.fill(path, with: .color(.black.opacity(0.32)), style: FillStyle(eoFill: true))
                }
            }
            // 框画在选区外侧 2pt,永远不压住被录的内容
            let frame = region.insetBy(dx: -2, dy: -2)
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .strokeBorder(recording ? Color.red.opacity(0.9) : Color.white,
                              style: StrokeStyle(lineWidth: recording ? 2 : 1.5,
                                                 dash: recording ? [] : [6, 4]))
                .frame(width: frame.width, height: frame.height)
                .offset(x: frame.minX, y: frame.minY)
                .shadow(color: .black.opacity(recording ? 0 : 0.35), radius: 6)
        }
        .animation(.easeOut(duration: 0.2), value: recording)
        .allowsHitTesting(false)
    }
}
