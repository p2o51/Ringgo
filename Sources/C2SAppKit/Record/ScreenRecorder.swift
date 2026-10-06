import AVFoundation
import CoreMedia
@preconcurrency import ScreenCaptureKit
import C2SCore

/// F25 录制引擎:SCStream(区域 sourceRect、排除 Ringgo 自家全部窗口)→ AVAssetWriter 实时编码。
///
/// 线程模型:采样回调、暂停时间轴、写入全部串行在 `queue` 上;对外只暴露
/// async 的 start / stop / cancel 与 pause / resume。产物是一份「母带」文件,
/// GIF / 实况照片 / 混音都由 RecordingExporter 从母带派生。
final class ScreenRecorder: NSObject, @unchecked Sendable {

    struct Configuration {
        var display: SCDisplay
        /// 排除的应用(Ringgo 自己:控制条、选区边框、托盘都不入镜)。
        var excludedApplications: [SCRunningApplication]
        /// 显示器内的点坐标矩形(左上原点,与覆盖层坐标一致)。
        var sourceRect: CGRect
        /// 编码像素尺寸(偶数,见 RecordingMath.outputPixelSize)。
        var outputSize: CGSize
        var fps: Int
        var showsCursor: Bool
        /// 点击高亮(macOS 15+ 系统能力)。
        var showsClicks: Bool
        var systemAudio: Bool
        /// 麦克风(macOS 15+ 由 SCStream 同钟采集,音画天然对齐)。
        var microphone: Bool
        var codec: AVVideoCodecType
        var fileType: AVFileType
        var outputURL: URL
    }

    enum RecorderError: LocalizedError {
        case writerSetup(Error?)
        case writing(Error?)
        case noFrames

        var errorDescription: String? {
            switch self {
            case .writerSetup(let e):
                return L10n.t("record.err.writer_setup", "录制文件创建失败。")
                    + (e.map { " (\($0.localizedDescription))" } ?? "")
            case .writing(let e):
                return L10n.t("record.err.writing", "录制写入失败。")
                    + (e.map { " (\($0.localizedDescription))" } ?? "")
            case .noFrames:
                return L10n.t("record.err.no_frames", "没录到任何画面。")
            }
        }
    }

    private let config: Configuration
    private let queue = DispatchQueue(label: "dev.ringgo.recorder", qos: .userInitiated)
    private var stream: SCStream?
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let systemAudioInput: AVAssetWriterInput?
    private let microphoneInput: AVAssetWriterInput?

    // 以下状态只在 queue 上读写
    private var sessionStartTime: CMTime = .invalid
    private var lastVideoBuffer: CMSampleBuffer?
    private var lastVideoOutputTime: CMTime = .invalid
    private var timeline = RecordingTimeline()
    private var failure: Error?
    private var didFinish = false

    /// 流被系统中断(显示器断开、权限被撤…)或写入失败(磁盘满…)→ 主线程回调;
    /// 上层应调用 stop():流中断时已写下的部分照常收尾,写入失败时 stop() 抛错。
    var onUnexpectedStop: ((Error) -> Void)?

    init(configuration: Configuration) throws {
        self.config = configuration
        do {
            writer = try AVAssetWriter(outputURL: configuration.outputURL,
                                       fileType: configuration.fileType)
        } catch {
            throw RecorderError.writerSetup(error)
        }

        let width = Int(configuration.outputSize.width)
        let height = Int(configuration.outputSize.height)
        let isHEVC = configuration.codec == .hevc
        // 屏幕内容的码率:按每像素每帧比特数估算,文字滚动时不糊、静态时不浪费
        let bitsPerPixel = isHEVC ? 0.05 : 0.08
        let bitrate = min(120_000_000,
                          max(2_000_000, Int(Double(width * height * configuration.fps) * bitsPerPixel)))
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitrate,
            AVVideoExpectedSourceFrameRateKey: configuration.fps,
            AVVideoMaxKeyFrameIntervalKey: configuration.fps * 2,
            AVVideoAllowFrameReorderingKey: false,
        ]
        if !isHEVC {
            compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: configuration.codec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: compression,
        ]
        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = true

        func audioInput() -> AVAssetWriterInput {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 160_000,
            ])
            input.expectsMediaDataInRealTime = true
            return input
        }
        systemAudioInput = configuration.systemAudio ? audioInput() : nil
        microphoneInput = configuration.microphone ? audioInput() : nil

        super.init()

        guard writer.canAdd(videoInput) else { throw RecorderError.writerSetup(nil) }
        writer.add(videoInput)
        for input in [systemAudioInput, microphoneInput].compactMap({ $0 }) where writer.canAdd(input) {
            writer.add(input)
        }
    }

    // MARK: - 生命周期

    func start() async throws {
        guard writer.startWriting() else { throw RecorderError.writerSetup(writer.error) }

        let sc = SCStreamConfiguration()
        sc.sourceRect = config.sourceRect
        sc.width = Int(config.outputSize.width)
        sc.height = Int(config.outputSize.height)
        sc.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(config.fps))
        sc.queueDepth = 8
        sc.showsCursor = config.showsCursor
        sc.captureResolution = .best
        // 直接出 4:2:0,编码器省一次颜色转换;sRGB 目标色彩空间让 P3 屏的颜色在别处也对
        sc.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        sc.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        sc.colorSpaceName = CGColorSpace.sRGB
        if config.systemAudio {
            sc.capturesAudio = true
            sc.sampleRate = 48_000
            sc.channelCount = 2
            sc.excludesCurrentProcessAudio = true // 快门声、提示音不进录音
        }
        if #available(macOS 15.0, *) {
            sc.showMouseClicks = config.showsCursor && config.showsClicks
            if config.microphone {
                sc.captureMicrophone = true
                sc.microphoneCaptureDeviceID = AVCaptureDevice.default(for: .audio)?.uniqueID
            }
        }

        let filter = SCContentFilter(display: config.display,
                                     excludingApplications: config.excludedApplications,
                                     exceptingWindows: [])
        let stream = SCStream(filter: filter, configuration: sc, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if config.systemAudio {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        }
        if #available(macOS 15.0, *), config.microphone {
            try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue)
        }
        do {
            try await stream.startCapture()
        } catch {
            writer.cancelWriting()
            throw error
        }
        self.stream = stream
    }

    func pause() {
        let now = Self.hostSeconds()
        queue.async { self.timeline.pause(at: now) }
    }

    func resume() {
        let now = Self.hostSeconds()
        queue.async { self.timeline.resume(at: now) }
    }

    /// 停止并收尾母带文件。返回有效时长(秒,已扣除暂停)。
    func stop() async throws -> Double {
        let stopTime = Self.hostSeconds()
        let stream = self.stream
        self.stream = nil
        try? await stream?.stopCapture()
        // stopCapture 返回后,已排进 queue 的采样都会先于下面的收尾块执行
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                self.finish(stopTime: stopTime, continuation: continuation)
            }
        }
    }

    /// 放弃录制:停流、丢弃写了一半的文件。
    func cancel() async {
        let stream = self.stream
        self.stream = nil
        try? await stream?.stopCapture()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                if !self.didFinish {
                    self.didFinish = true
                    self.writer.cancelWriting()
                }
                self.lastVideoBuffer = nil
                continuation.resume()
            }
        }
        try? FileManager.default.removeItem(at: config.outputURL)
    }

    // MARK: - 收尾(queue 上)

    private func finish(stopTime: Double, continuation: CheckedContinuation<Double, Error>) {
        guard !didFinish else {
            continuation.resume(throwing: RecorderError.writing(nil))
            return
        }
        didFinish = true
        // 只有写入器坏了才放弃文件;流中断(streamStopped)时已写下的部分照常收尾
        if let failure {
            writer.cancelWriting()
            continuation.resume(throwing: failure)
            return
        }
        guard sessionStartTime.isValid, let last = lastVideoBuffer else {
            writer.cancelWriting()
            continuation.resume(throwing: RecorderError.noFrames)
            return
        }

        // 画面静止时 SCStream 不再出帧:把最后一帧复制到停止时刻,
        // 否则结尾的静止段会被截掉(视频比实际录的短)
        let effectiveStop = timeline.pauseStart ?? stopTime
        var endTime = lastVideoOutputTime
        if let out = timeline.outputTime(for: effectiveStop - 0.000_001) {
            let candidate = CMTime(seconds: out, preferredTimescale: 1_000_000_000)
            let minGap = CMTime(value: 1, timescale: CMTimeScale(config.fps))
            if CMTimeCompare(candidate, CMTimeAdd(lastVideoOutputTime, minGap)) > 0,
               let tail = Self.copy(last, presentationTime: candidate),
               videoInput.isReadyForMoreMediaData, videoInput.append(tail) {
                endTime = candidate
            }
        }
        lastVideoBuffer = nil

        writer.endSession(atSourceTime: endTime)
        videoInput.markAsFinished()
        systemAudioInput?.markAsFinished()
        microphoneInput?.markAsFinished()
        let start = sessionStartTime
        writer.finishWriting { [writer] in
            if writer.status == .completed {
                continuation.resume(returning: CMTimeSubtract(endTime, start).seconds)
            } else {
                continuation.resume(throwing: RecorderError.writing(writer.error))
            }
        }
    }

    // MARK: - 采样(queue 上)

    private func handleVideo(_ buffer: CMSampleBuffer) {
        guard !didFinish, failure == nil else { return }
        // 只要内容有变化的完整帧;idle / blank 帧不写
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete else { return }

        let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
        guard let out = timeline.outputTime(for: pts.seconds) else { return }
        let outTime = CMTime(seconds: out, preferredTimescale: 1_000_000_000)
        if lastVideoOutputTime.isValid, CMTimeCompare(outTime, lastVideoOutputTime) <= 0 { return }
        guard let retimed = Self.copy(buffer, presentationTime: outTime) else { return }

        if !sessionStartTime.isValid {
            writer.startSession(atSourceTime: outTime)
            sessionStartTime = outTime
        }
        guard videoInput.isReadyForMoreMediaData else { return } // 实时流:编码器忙就丢帧
        if videoInput.append(retimed) {
            lastVideoBuffer = retimed
            lastVideoOutputTime = outTime
        } else {
            fail(RecorderError.writing(writer.error))
        }
    }

    private func handleAudio(_ buffer: CMSampleBuffer, input: AVAssetWriterInput?) {
        guard let input, !didFinish, failure == nil, sessionStartTime.isValid else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
        guard let out = timeline.outputTime(for: pts.seconds) else { return }
        let outTime = CMTime(seconds: out, preferredTimescale: 1_000_000_000)
        // 开始会话之前的音频(第一帧画面之前)会被剪掉,直接不写
        guard CMTimeCompare(outTime, sessionStartTime) >= 0,
              let retimed = Self.shift(buffer, by: CMTimeSubtract(pts, outTime)) else { return }
        guard input.isReadyForMoreMediaData else { return }
        if !input.append(retimed) {
            fail(RecorderError.writing(writer.error))
        }
    }

    private func fail(_ error: Error) {
        guard failure == nil else { return }
        failure = error
        let callback = onUnexpectedStop
        DispatchQueue.main.async { callback?(error) }
    }

    // MARK: - 时间戳工具

    private static func hostSeconds() -> Double {
        CMClockGetTime(CMClockGetHostTimeClock()).seconds
    }

    /// 单帧视频:复制一份并改写呈现时间(解码时间置无效,关闭了帧重排)。
    private static func copy(_ buffer: CMSampleBuffer, presentationTime: CMTime) -> CMSampleBuffer? {
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: presentationTime,
                                        decodeTimeStamp: .invalid)
        var out: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault,
                                                           sampleBuffer: buffer,
                                                           sampleTimingEntryCount: 1,
                                                           sampleTimingArray: &timing,
                                                           sampleBufferOut: &out)
        return status == noErr ? out : nil
    }

    /// 音频块(可能含多条时序):整体前移 shift(= 累计暂停时长)。
    private static func shift(_ buffer: CMSampleBuffer, by shift: CMTime) -> CMSampleBuffer? {
        guard CMTimeCompare(shift, .zero) != 0 else { return buffer }
        var count: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(buffer, entryCount: 0, arrayToFill: nil,
                                               entriesNeededOut: &count)
        guard count > 0 else { return nil }
        var timings = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: count)
        CMSampleBufferGetSampleTimingInfoArray(buffer, entryCount: count, arrayToFill: &timings,
                                               entriesNeededOut: &count)
        for i in timings.indices {
            timings[i].presentationTimeStamp = CMTimeSubtract(timings[i].presentationTimeStamp, shift)
            if timings[i].decodeTimeStamp.isValid {
                timings[i].decodeTimeStamp = CMTimeSubtract(timings[i].decodeTimeStamp, shift)
            }
        }
        var out: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault,
                                                           sampleBuffer: buffer,
                                                           sampleTimingEntryCount: count,
                                                           sampleTimingArray: &timings,
                                                           sampleBufferOut: &out)
        return status == noErr ? out : nil
    }
}

// MARK: - SCStreamOutput / SCStreamDelegate

extension ScreenRecorder: SCStreamOutput, SCStreamDelegate {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard sampleBuffer.isValid else { return }
        switch type {
        case .screen:
            handleVideo(sampleBuffer)
        case .audio:
            handleAudio(sampleBuffer, input: systemAudioInput)
        default:
            if #available(macOS 15.0, *), type == .microphone {
                handleAudio(sampleBuffer, input: microphoneInput)
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        // 流停了但写入器完好:只通知上层去正常 stop(),不标记失败
        let callback = onUnexpectedStop
        DispatchQueue.main.async { callback?(error) }
    }
}
