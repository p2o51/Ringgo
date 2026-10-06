import AppKit
import AVFoundation
import AVKit
import SwiftUI

/// F25 录制预览窗(托盘录制卡片点击进入):视频 / 实况照片用 AVPlayerView 播放,
/// 视频支持系统自带的剪辑条(QuickTime 同款)剪头尾,剪完原地覆盖文件并刷新托盘卡片;
/// GIF 用动图方式播放。每个托盘项一个窗口,重复点击只是把窗口提到前面。
@MainActor
final class RecordingPreviewManager: NSObject, NSWindowDelegate {

    private var windows: [UUID: NSWindow] = [:]
    /// 剪辑后刷新托盘(缩略图、时长)。
    var onItemChanged: (() -> Void)?

    func open(_ item: TrayShotItem) {
        guard let recording = item.recording else { return }
        if let window = windows[item.id] {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let url = recording.previewURL ?? recording.mediaURL
        let model = RecordingPreviewModel(item: item, url: url)
        model.onTrimmed = { [weak self] in self?.onItemChanged?() }
        let root = RecordingPreviewView(model: model)
        let hosting = NSHostingView(rootView: root)

        let visible = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let natural = item.pointSize
        let scale = min(1, visible.width * 0.7 / max(natural.width, 1),
                        (visible.height * 0.7 - 60) / max(natural.height, 1))
        let size = CGSize(width: max(420, natural.width * scale),
                          height: max(260, natural.height * scale + 52))

        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable,
                                          .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.title = (item.fileURL ?? recording.mediaURL).lastPathComponent
        window.contentView = hosting
        window.minSize = CGSize(width: 360, height: 240)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        windows[item.id] = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 托盘项被移除时关掉对应预览(文件可能随临时目录一起删掉了)。
    func close(itemID: UUID) {
        guard let window = windows.removeValue(forKey: itemID) else { return }
        window.delegate = nil
        window.orderOut(nil)
        window.contentView = nil
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let id = windows.first(where: { $0.value === window })?.key else { return }
        windows[id] = nil
        // 关窗后再拆内容,避免在 SwiftUI 自己的回调栈里释放 hosting view
        DispatchQueue.main.async { window.contentView = nil }
    }
}

@MainActor
final class RecordingPreviewModel: ObservableObject {
    let item: TrayShotItem
    @Published private(set) var url: URL
    @Published private(set) var player: AVPlayer?
    @Published private(set) var isTrimming = false
    @Published private(set) var isExporting = false
    @Published var errorMessage: String?
    weak var playerView: AVPlayerView?
    var onTrimmed: (() -> Void)?

    var isGIF: Bool { url.pathExtension.lowercased() == "gif" }
    /// 只有独立视频文件能剪;实况照片 / GIF 不剪。
    var canTrim: Bool { item.recording?.format == .video }

    init(item: TrayShotItem, url: URL) {
        self.item = item
        self.url = url
        if !isGIF { player = AVPlayer(url: url) }
    }

    func beginTrim() {
        guard canTrim, let playerView, playerView.canBeginTrimming, !isTrimming else { return }
        isTrimming = true
        playerView.beginTrimming { [weak self] result in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isTrimming = false
                guard result == .okButton, let playerItem = self.player?.currentItem else { return }
                let start = playerItem.reversePlaybackEndTime.isValid
                    ? playerItem.reversePlaybackEndTime : .zero
                let end = playerItem.forwardPlaybackEndTime.isValid
                    ? playerItem.forwardPlaybackEndTime : playerItem.duration
                Task { await self.applyTrim(start: start, end: end) }
            }
        }
    }

    /// 剪辑结果原地覆盖:先导出到旁边的临时文件,成功再替换,失败原文件不动。
    private func applyTrim(start: CMTime, end: CMTime) async {
        guard end > start else { return }
        isExporting = true
        defer { isExporting = false }
        let source = url
        let temp = source.deletingLastPathComponent()
            .appendingPathComponent(".trim-\(UUID().uuidString).mp4")
        let asset = AVURLAsset(url: source)
        guard let session = AVAssetExportSession(asset: asset,
                                                 presetName: AVAssetExportPresetPassthrough) else { return }
        session.timeRange = CMTimeRange(start: start, end: end)
        do {
            if #available(macOS 15.0, *) {
                try await session.export(to: temp, as: .mp4)
            } else {
                session.outputURL = temp
                session.outputFileType = .mp4
                await session.export()
                if session.status != .completed { throw session.error ?? CocoaError(.fileWriteUnknown) }
            }
            player?.replaceCurrentItem(with: nil)
            _ = try FileManager.default.replaceItemAt(source, withItemAt: temp)
            player = AVPlayer(url: source)
            playerView?.player = player
            let poster = await RecordingExporter.poster(of: source)
            let duration = await RecordingExporter.duration(of: source)
            item.updateRecording(thumbnail: poster, duration: duration)
            onTrimmed?()
        } catch {
            try? FileManager.default.removeItem(at: temp)
            errorMessage = error.localizedDescription
        }
    }
}

struct RecordingPreviewView: View {
    @ObservedObject var model: RecordingPreviewModel

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if model.isGIF {
                    AnimatedImageView(url: model.url)
                } else if let player = model.player {
                    PlayerView(player: player, model: model)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)

            HStack(spacing: 10) {
                if let recording = model.item.recording {
                    Label(RecordingBadge.text(for: recording), systemImage: recording.format.symbol)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                if let error = model.errorMessage {
                    Text(error).font(.caption).foregroundStyle(.red).lineLimit(1)
                }
                Spacer()
                if model.isExporting {
                    ProgressView().controlSize(.small)
                }
                if model.canTrim {
                    Button {
                        model.beginTrim()
                    } label: {
                        Label(L10n.t("record.preview.trim", "剪辑"), systemImage: "scissors")
                    }
                    .disabled(model.isTrimming || model.isExporting)
                    .help(L10n.t("record.preview.trim_help", "拖动黄色边框剪掉开头和结尾,剪完覆盖原文件"))
                }
                Button {
                    let url = model.item.fileURL ?? model.url
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } label: {
                    Label(L10n.t("tray.reveal", "在 Finder 中显示"), systemImage: "folder")
                }
            }
            .controlSize(.small)
            .padding(.horizontal, 14)
            .frame(height: 44)
            .background(.bar)
        }
    }
}

private struct PlayerView: NSViewRepresentable {
    let player: AVPlayer
    let model: RecordingPreviewModel

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .floating
        view.showsFullScreenToggleButton = true
        view.showsSharingServiceButton = true
        model.playerView = view
        player.play()
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }
}

/// GIF 播放:NSImageView 原生逐帧动画(按文件里的帧时长)。
private struct AnimatedImageView: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> NSImageView {
        let view = NSImageView()
        view.imageScaling = .scaleProportionallyUpOrDown
        view.animates = true
        view.image = NSImage(contentsOf: url)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        return view
    }

    func updateNSView(_ view: NSImageView, context: Context) {}
}

/// 托盘卡片 / 预览窗共用的录制角标文案。
enum RecordingBadge {
    static func text(for recording: TrayShotItem.Recording) -> String {
        switch recording.format {
        case .video: return RecordingControlBar.format(recording.duration)
        case .gif: return "GIF"
        case .livePhoto: return "LIVE"
        }
    }
}
