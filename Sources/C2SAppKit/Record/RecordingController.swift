import AppKit
import AVFoundation
import SwiftUI
@preconcurrency import ScreenCaptureKit
import C2SCore

/// F25 录制会话状态机:idle → ready(选好区域,控制条等开始)→ starting → recording
/// → finishing(派生 GIF / 实况照片等)→ 进托盘 → idle。
///
/// 界面三件套:全屏透明外框窗(框外压暗 + 选区框,不吃鼠标)、控制条面板
/// (非激活面板,就绪时拿键盘焦点接 ⏎/Esc,录制中不抢焦点)、菜单栏录制钮(点一下停止)。
/// 三者都属于 Ringgo 自己,ScreenRecorder 按应用排除,全都不会入镜。
@MainActor
final class RecordingController: NSObject, ObservableObject {

    enum Phase: Equatable { case idle, ready, starting, recording, finishing }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var isPaused = false
    @Published private(set) var finishingMessage = ""

    /// 产物交给托盘(coordinator 注入:tray.add)。
    var onDeliver: ((TrayShotItem, CGRect) -> Void)?
    /// 状态变化(coordinator 同步菜单栏菜单与热键语义)。
    var onPhaseChange: ((Phase) -> Void)?

    private let settings: SettingsStore

    // 会话参数(prepare 定死)
    private var region: CGRect = .zero            // 本屏点坐标,左上原点
    private var context: DisplayContext?
    private var regionGlobal: CGRect = .zero      // AppKit 全局坐标
    private var format: SettingsStore.RecordFormat = .video

    // 会话资源
    private var frameWindow: NSWindow?
    private var controlPanel: RecordingPanel?
    private var controlHosting: NSHostingView<RecordingControlBar>?
    private var statusItem: NSStatusItem?
    private var recorder: ScreenRecorder?
    private var workDirectory: URL?
    private var masterURL: URL?
    private var tick: Timer?
    private var startedAt: Date?
    private var pausedTotal: TimeInterval = 0
    private var pauseBegan: Date?
    private var finishTask: Task<Void, Never>?

    init(settings: SettingsStore) {
        self.settings = settings
        super.init() // NSObject:菜单栏录制钮走 target-action
    }

    // MARK: - 对外动作

    /// 开始录制 / 取消后把焦点还给它(框选前用户正在用的应用)。
    private var returnFocusTo: NSRunningApplication?

    /// 覆盖层选好区域 → 就绪(外框 + 控制条)。
    func prepare(region: CGRect, context: DisplayContext, returnFocusTo: NSRunningApplication?) {
        guard phase == .idle else { return }
        self.returnFocusTo = returnFocusTo
        let clipped = region.intersection(CGRect(origin: .zero, size: context.pointSize))
        guard clipped.width >= 8, clipped.height >= 8 else { return }
        self.region = clipped.integral
        self.context = context
        self.regionGlobal = context.globalRect(fromOverlay: self.region)
        setPhase(.ready)
        showFrameWindow()
        showControlPanel(takeKeyFocus: true)
    }

    /// 热键 / 菜单统一入口:就绪 = 开始,录制中 = 停止。
    func primaryAction() {
        switch phase {
        case .ready: startRecording()
        case .recording: stop()
        default: break
        }
    }

    func startRecording() {
        guard phase == .ready, let context else { return }
        setPhase(.starting)
        format = settings.recordFormat
        // 录制中不抢键盘:面板退出 key,焦点回到用户正在用的应用
        controlPanel?.orderOut(nil)
        showControlPanel(takeKeyFocus: false)
        returnFocus()
        Task { @MainActor [weak self] in
            await self?.beginCapture(context: context)
        }
    }

    func togglePause() {
        guard phase == .recording, let recorder else { return }
        if isPaused {
            recorder.resume()
            if let began = pauseBegan { pausedTotal += Date().timeIntervalSince(began) }
            pauseBegan = nil
            isPaused = false
        } else {
            recorder.pause()
            pauseBegan = Date()
            isPaused = true
        }
        updateElapsed()
        updateStatusItem()
    }

    func stop() {
        guard phase == .recording, let recorder, let workDirectory, let masterURL else { return }
        if isPaused, let began = pauseBegan { pausedTotal += Date().timeIntervalSince(began) }
        stopTicking()
        removeStatusItem()
        frameWindow?.orderOut(nil)
        finishingMessage = Self.finishingMessage(for: format)
        setPhase(.finishing)
        showControlPanel(takeKeyFocus: false)

        let format = self.format
        let region = self.region
        let context = self.context
        finishTask = Task { @MainActor [weak self] in
            do {
                let duration = try await recorder.stop()
                guard let self else { return }
                try await self.deliver(master: masterURL, workDirectory: workDirectory,
                                       format: format, duration: duration,
                                       region: region, context: context)
                Haptics.confirm()
            } catch {
                self?.present(error)
                try? FileManager.default.removeItem(at: workDirectory)
            }
            self?.teardown(removeWorkDirectory: false)
        }
    }

    /// 重录:丢掉这一段,同一区域同一格式立刻再开一段。
    func restart() {
        guard phase == .recording, let recorder, let context else { return }
        stopTicking()
        removeStatusItem()
        let oldWork = workDirectory
        self.recorder = nil
        setPhase(.starting)
        Task { @MainActor [weak self] in
            await recorder.cancel()
            if let oldWork { try? FileManager.default.removeItem(at: oldWork) }
            await self?.beginCapture(context: context)
        }
    }

    /// 取消:就绪时收起;录制中 = 丢弃这一段(不产出任何文件)。
    func cancel() {
        switch phase {
        case .ready:
            teardown(removeWorkDirectory: true)
            returnFocus()
        case .starting, .recording:
            let recorder = self.recorder
            // 先取目录再 teardown(teardown 会清空引用)
            let work = workDirectoryForCleanup
            self.recorder = nil
            teardown(removeWorkDirectory: false)
            Task {
                await recorder?.cancel()
                if let work { try? FileManager.default.removeItem(at: work) }
            }
        default:
            break
        }
    }

    /// 麦克风开关:第一次打开时申请权限;被拒就保持关闭并说明去哪开。
    func toggleMicrophone() {
        if settings.recordMicrophone {
            settings.recordMicrophone = false
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            settings.recordMicrophone = true
        case .notDetermined:
            // 权限弹窗是系统级窗口,面板会失去 key;批准后再回到面板
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self.settings.recordMicrophone = granted
                        if self.phase == .ready { self.controlPanel?.makeKeyAndOrderFront(nil) }
                    }
                }
            }
        default:
            presentMessage(L10n.t("record.mic_denied",
                                  "Ringgo 没有麦克风权限。可以在「系统设置 → 隐私与安全性 → 麦克风」里打开。"))
        }
    }

    private func returnFocus() {
        returnFocusTo?.activate()
        returnFocusTo = nil
    }

    // MARK: - 录制

    private var workDirectoryForCleanup: URL?

    private func beginCapture(context: DisplayContext) async {
        do {
            let work = FileManager.default.temporaryDirectory
                .appendingPathComponent("RinggoRecording", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            workDirectory = work
            workDirectoryForCleanup = work

            let content = try await SCShareableContent.excludingDesktopWindows(false,
                                                                               onScreenWindowsOnly: false)
            guard let display = content.displays.first(where: { $0.displayID == context.displayID }) else {
                throw CaptureService.CaptureError.noDisplay
            }
            let pid = ProcessInfo.processInfo.processIdentifier
            let ownApps = content.applications.filter { $0.processID == pid }

            let isVideo = format == .video
            let codec: AVVideoCodecType = isVideo && settings.recordVideoCodec == .hevc ? .hevc : .h264
            let maxDimension: CGFloat = codec == .hevc ? 8192 : 4096
            let scale = max(context.effectiveScaleX, context.effectiveScaleY)
            let outputSize = RecordingMath.outputPixelSize(regionPoints: region.size, scale: scale,
                                                           maxDimension: maxDimension)
            let wantsAudio = format.supportsAudio
            var microphone = false
            if #available(macOS 15.0, *) {
                microphone = wantsAudio && settings.recordMicrophone
                    && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            }
            let master = work.appendingPathComponent(isVideo ? "master.mp4" : "master.mov")
            masterURL = master

            let recorder = try ScreenRecorder(configuration: .init(
                display: display,
                excludedApplications: ownApps,
                sourceRect: region,
                outputSize: outputSize,
                fps: isVideo ? settings.recordVideoFPS : 30,
                showsCursor: settings.recordShowCursor,
                showsClicks: true,
                systemAudio: wantsAudio && settings.recordSystemAudio,
                microphone: microphone,
                codec: codec,
                fileType: isVideo ? .mp4 : .mov,
                outputURL: master))
            recorder.onUnexpectedStop = { [weak self] _ in
                // 流被系统中断(显示器断开等):按正常停止收尾,已录下的部分照常交付;
                // 写入器真坏了的话 stop() 会抛错并在那里统一报告,这里不重复弹窗
                guard let self, self.phase == .recording else { return }
                self.stop()
            }
            // 用户可能在启动的这一小段时间里按了取消
            guard phase == .starting else {
                try? FileManager.default.removeItem(at: work)
                return
            }
            try await recorder.start()
            guard phase == .starting else {
                await recorder.cancel()
                try? FileManager.default.removeItem(at: work)
                return
            }
            self.recorder = recorder
            startedAt = Date()
            pausedTotal = 0
            pauseBegan = nil
            isPaused = false
            elapsed = 0
            setPhase(.recording)
            showStatusItem()
            startTicking()
        } catch {
            present(error)
            teardown(removeWorkDirectory: true)
        }
    }

    // MARK: - 交付

    private func deliver(master: URL, workDirectory: URL, format: SettingsStore.RecordFormat,
                         duration: Double, region: CGRect, context: DisplayContext?) async throws {
        let base = FilenameTemplate.expand(settings.shotFilenameTemplate, date: Date())
        let screenFrame = context?.screenFrame ?? NSScreen.main?.frame ?? .zero
        let origin = regionGlobal

        switch format {
        case .video:
            let out = workDirectory.appendingPathComponent("\(base).mp4")
            try await RecordingExporter.finalizeVideo(master: master, to: out)
            let poster = await RecordingExporter.poster(of: out)
            try finishDelivery(file: out, ext: "mp4", poster: poster, format: .video,
                               duration: duration, savedToPhotos: false,
                               workDirectory: workDirectory, screenFrame: screenFrame, origin: origin)

        case .gif:
            let out = workDirectory.appendingPathComponent("\(base).gif")
            let scale = settings.recordGIFScale == .retina
                ? max(context?.effectiveScaleX ?? 2, 1) : 1
            var size = CGSize(width: region.width * scale, height: region.height * scale)
            let longest = max(size.width, size.height)
            if longest > 1600 { size = CGSize(width: size.width * 1600 / longest,
                                              height: size.height * 1600 / longest) }
            let first = try await RecordingExporter.makeGIF(from: master, to: out,
                                                            fps: settings.recordGIFFPS,
                                                            maxPixelSize: size)
            try? FileManager.default.removeItem(at: master)
            let poster = first.flatMap { LensService.downscaled($0, maxDimension: 480) }
            try finishDelivery(file: out, ext: "gif", poster: poster, format: .gif,
                               duration: duration, savedToPhotos: false,
                               workDirectory: workDirectory, screenFrame: screenFrame, origin: origin)

        case .livePhoto:
            let target = settings.recordLivePhotoTarget
            let motionURL = target.writesMotionPhoto
                ? workDirectory.appendingPathComponent("\(base).jpg") : nil
            var output: RecordingExporter.LivePhotoOutput?
            var photosError: Error?
            do {
                output = try await RecordingExporter.makeLivePhoto(
                    from: master, workDirectory: workDirectory,
                    savesToPhotos: target.savesToPhotos, motionPhotoDestination: motionURL)
            } catch let error as RecordingExporter.ExportError {
                // 「照片」权限被拒 / 写入失败:退回单文件 Motion Photo,至少不丢这一段
                switch error {
                case .photosDenied, .photosFailed:
                    photosError = error
                    let fallback = motionURL ?? workDirectory.appendingPathComponent("\(base).jpg")
                    output = try await RecordingExporter.makeLivePhoto(
                        from: master, workDirectory: workDirectory,
                        savesToPhotos: false, motionPhotoDestination: fallback)
                default:
                    throw error
                }
            }
            guard let output else { return }
            let poster = LensService.downscaled(output.still, maxDimension: 480) ?? output.still
            // 托盘里能拖出/另存的是 Motion Photo 单文件;只存进「照片」时,托盘项只作预览
            if let motion = output.motionPhoto {
                try finishDelivery(file: motion, ext: "jpg", poster: poster, format: .livePhoto,
                                   duration: duration, savedToPhotos: output.savedToPhotos,
                                   workDirectory: workDirectory, screenFrame: screenFrame,
                                   origin: origin,
                                   previewURL: output.pairedFiles.last ?? master)
            } else {
                let preview = output.pairedFiles.last ?? master
                let item = TrayShotItem(thumbnail: poster, pointSize: region.size, data: Data(),
                                        ext: "mov", fileURL: nil, originGlobal: origin)
                item.recording = .init(format: .livePhoto, duration: duration,
                                       savedToPhotos: output.savedToPhotos,
                                       workDirectory: workDirectory,
                                       mediaURL: preview, exportable: false)
                onDeliver?(item, screenFrame)
            }
            if let photosError { present(photosError) }
        }
    }

    /// 文件型产物:自动保存开 → 按模板挪进截图文件夹;关 → 留在临时目录,托盘 💾 再存。
    /// 剪贴板开 → 写文件 URL(Finder / 聊天软件粘贴即文件)。
    private func finishDelivery(file: URL, ext: String, poster: CGImage?,
                                format: SettingsStore.RecordFormat, duration: Double,
                                savedToPhotos: Bool, workDirectory: URL,
                                screenFrame: CGRect, origin: CGRect,
                                previewURL: URL? = nil) throws {
        var current = file
        var savedURL: URL?
        if settings.shotAutoSave {
            let destination = try Self.uniqueDestination(ext: ext, in: settings.shotSaveDirectoryURL,
                                                         template: settings.shotFilenameTemplate)
            try RecordingExporter.moveReplacing(file, to: destination)
            current = destination
            savedURL = destination
        }
        if settings.shotCopyToClipboard {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.writeObjects([current as NSURL])
        }
        let thumbnail = poster ?? Self.placeholderThumbnail()
        let item = TrayShotItem(thumbnail: thumbnail, pointSize: region.size, data: Data(),
                                ext: ext, fileURL: savedURL, originGlobal: origin)
        item.recording = .init(format: format, duration: duration, savedToPhotos: savedToPhotos,
                               workDirectory: workDirectory, mediaURL: current,
                               exportable: true, previewURL: previewURL)
        onDeliver?(item, screenFrame)
    }

    static func uniqueDestination(ext: String, in directory: URL, template: String) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let base = FilenameTemplate.expand(template, date: Date())
        let name = FilenameTemplate.resolveCollision(base: base, ext: ext) { candidate in
            fm.fileExists(atPath: directory.appendingPathComponent(candidate).path)
        }
        return directory.appendingPathComponent(name)
    }

    private static func placeholderThumbnail() -> CGImage {
        let ctx = CGContext(data: nil, width: 16, height: 10, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(gray: 0.2, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 10))
        return ctx.makeImage()!
    }

    private static func finishingMessage(for format: SettingsStore.RecordFormat) -> String {
        switch format {
        case .video: return L10n.t("record.finishing_video", "正在保存视频…")
        case .gif: return L10n.t("record.finishing_gif", "正在生成 GIF…")
        case .livePhoto: return L10n.t("record.finishing_live", "正在生成实况照片…")
        }
    }

    // MARK: - 界面:外框窗

    private func showFrameWindow() {
        guard let context else { return }
        let window = frameWindow ?? {
            let w = NSWindow(contentRect: context.screenFrame, styleMask: [.borderless],
                             backing: .buffered, defer: false)
            w.isOpaque = false
            w.backgroundColor = .clear
            w.hasShadow = false
            w.ignoresMouseEvents = true // 只是个框:录制中照常点框里框外的应用
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            w.isReleasedWhenClosed = false
            w.animationBehavior = .none
            w.level = .screenSaver
            return w
        }()
        frameWindow = window
        window.setFrame(context.screenFrame, display: false)
        window.contentView = NSHostingView(rootView: RecordingFrameView(region: region, controller: self))
        window.orderFrontRegardless()
    }

    // MARK: - 界面:控制条面板

    private func showControlPanel(takeKeyFocus: Bool) {
        let panel = controlPanel ?? {
            let p = RecordingPanel(contentRect: .zero,
                                   styleMask: [.nonactivatingPanel, .borderless],
                                   backing: .buffered, defer: false)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.hidesOnDeactivate = false
            p.becomesKeyOnlyIfNeeded = true // 录制中点按钮不抢键盘焦点
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            p.isReleasedWhenClosed = false
            p.animationBehavior = .none
            // 同托盘:必须最后设 level、不碰 isFloatingPanel(会被重置)
            p.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
            p.onCancel = { [weak self] in self?.cancel() }
            return p
        }()
        controlPanel = panel
        if controlHosting == nil {
            let hosting = NSHostingView(rootView: RecordingControlBar(controller: self, settings: settings))
            controlHosting = hosting
            panel.contentView = hosting
        }
        layoutControlPanel()
        if takeKeyFocus {
            panel.makeKeyAndOrderFront(nil) // 非激活面板:拿键盘但不激活 Ringgo
        } else {
            panel.orderFrontRegardless()
        }
    }

    /// 控制条宽度随状态变(就绪/录制中/收尾),每次重新摆位。
    private func layoutControlPanel() {
        guard let panel = controlPanel, let hosting = controlHosting, let context else { return }
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize
        let visible = NSScreen.screens.first(where: { $0.frame == context.screenFrame })?.visibleFrame
            ?? context.screenFrame
        // 摆位算的是胶囊本身;面板四周有 18pt 投影留白
        let inset: CGFloat = 18
        let bar = CGSize(width: size.width - inset * 2, height: size.height - inset * 2)
        let origin = RecordingMath.controlBarOrigin(barSize: bar, region: regionGlobal, visible: visible)
        panel.setFrame(CGRect(x: origin.x - inset, y: origin.y - inset,
                              width: size.width, height: size.height), display: true)
    }

    // MARK: - 界面:菜单栏录制钮

    private func showStatusItem() {
        let item = statusItem ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        if let button = item.button {
            button.target = self
            button.action = #selector(statusItemClicked)
            button.imagePosition = .imageLeading
            let image = NSImage(systemSymbolName: "stop.circle.fill",
                                accessibilityDescription: L10n.t("record.stop", "停止"))
            image?.isTemplate = true
            button.image = image
            button.contentTintColor = .systemRed
            button.toolTip = L10n.t("record.status_tooltip", "正在录制 · 点一下停止")
        }
        updateStatusItem()
    }

    private func updateStatusItem() {
        guard let button = statusItem?.button else { return }
        let text = " " + RecordingControlBar.format(elapsed)
        button.attributedTitle = NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
        ])
        button.contentTintColor = isPaused ? .secondaryLabelColor : .systemRed
    }

    @objc private func statusItemClicked() {
        stop()
    }

    private func removeStatusItem() {
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        statusItem = nil
    }

    // MARK: - 计时

    private func startTicking() {
        tick?.invalidate()
        tick = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateElapsed()
                self?.updateStatusItem()
            }
        }
    }

    private func stopTicking() {
        tick?.invalidate()
        tick = nil
    }

    private func updateElapsed() {
        guard let startedAt else { return }
        var paused = pausedTotal
        if let pauseBegan { paused += Date().timeIntervalSince(pauseBegan) }
        elapsed = max(0, Date().timeIntervalSince(startedAt) - paused)
    }

    // MARK: - 收场

    private func teardown(removeWorkDirectory: Bool) {
        stopTicking()
        removeStatusItem()
        frameWindow?.orderOut(nil)
        frameWindow?.contentView = nil
        controlPanel?.orderOut(nil)
        if removeWorkDirectory, let workDirectoryForCleanup {
            try? FileManager.default.removeItem(at: workDirectoryForCleanup)
        }
        recorder = nil
        workDirectory = nil
        workDirectoryForCleanup = nil
        masterURL = nil
        startedAt = nil
        pauseBegan = nil
        pausedTotal = 0
        isPaused = false
        elapsed = 0
        context = nil
        finishTask = nil
        setPhase(.idle)
    }

    private func setPhase(_ newPhase: Phase) {
        guard phase != newPhase else { return }
        phase = newPhase
        if newPhase != .idle {
            // 宽度随状态变:下一拍 SwiftUI 布局完成后重新摆位
            DispatchQueue.main.async { [weak self] in self?.layoutControlPanel() }
        }
        onPhaseChange?(newPhase)
    }

    // MARK: - 报错

    private func present(_ error: Error) {
        presentMessage(error.localizedDescription)
    }

    private func presentMessage(_ message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = L10n.t("record.err.title", "录制出了点问题")
        alert.informativeText = message
        alert.alertStyle = .warning
        // 压在控制条 / 外框之上(它们在 .screenSaver 级别)
        alert.window.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 3)
        alert.runModal()
    }
}

/// 控制条面板:borderless 默认拿不到 key,就绪/焦点落在控制条时接 ⏎ / Esc。
final class RecordingPanel: NSPanel {
    var onCancel: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}
