import AVFoundation
import CoreGraphics
import ImageIO
import Photos
import UniformTypeIdentifiers
import C2SCore

/// F25 录制产物派生:母带(ScreenRecorder 写出的文件)→ 视频 / GIF / 实况照片 / Motion Photo。
/// 全部 nonisolated,在后台 Task 里跑;不碰 UI。
enum RecordingExporter {

    enum ExportError: LocalizedError {
        case noVideoTrack
        case encodeFailed(String)
        case photosDenied
        case photosFailed(Error?)

        var errorDescription: String? {
            switch self {
            case .noVideoTrack:
                return L10n.t("record.err.no_video", "录制文件里没有画面。")
            case .encodeFailed(let what):
                return L10n.f("record.err.encode", "%@ 生成失败。", what)
            case .photosDenied:
                return L10n.t("record.err.photos_denied",
                              "没有「照片」的添加权限,实况照片存不进去。可以在「系统设置 → 隐私与安全性 → 照片」里打开。")
            case .photosFailed(let error):
                return L10n.t("record.err.photos_failed", "实况照片存入「照片」失败。")
                    + (error.map { " (\($0.localizedDescription))" } ?? "")
            }
        }
    }

    // MARK: - 视频

    /// 两路音频(系统声音 + 麦克风)→ 混成一条音轨;画面原样拷贝不重编码。
    /// 只有一路或没有音频时直接挪文件。
    static func finalizeVideo(master: URL, to destination: URL) async throws {
        let asset = AVURLAsset(url: master)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        if audioTracks.count <= 1 {
            try moveReplacing(master, to: destination)
            return
        }
        try await remux(asset: asset, to: destination, fileType: .mp4)
        try? FileManager.default.removeItem(at: master)
    }

    // MARK: - GIF

    /// 母带 → GIF:按帧率取帧(与原视频同一条时间线),连续相同的画面合并成一帧加长显示
    /// (屏幕录制大段静止,合并后体积能小一个量级),无限循环。
    /// - Returns: 第一帧(托盘缩略图用)。
    @discardableResult
    static func makeGIF(from master: URL, to destination: URL, fps: Int,
                        maxPixelSize: CGSize) async throws -> CGImage? {
        let asset = AVURLAsset(url: master)
        let duration = try await asset.load(.duration).seconds
        guard duration > 0 else { throw ExportError.noVideoTrack }
        let step = 1.0 / Double(max(1, fps))
        var times: [CMTime] = []
        var t = 0.0
        while t < duration {
            times.append(CMTime(seconds: t, preferredTimescale: 6000))
            t += step
        }
        if times.isEmpty { times = [.zero] }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = maxPixelSize
        let tolerance = CMTime(seconds: step / 2, preferredTimescale: 6000)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance

        guard let destinationRef = CGImageDestinationCreateWithURL(
            destination as CFURL, UTType.gif.identifier as CFString, times.count, nil) else {
            throw ExportError.encodeFailed("GIF")
        }
        CGImageDestinationSetProperties(destinationRef, [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0],
        ] as CFDictionary)

        var clock: GIFDelayClock?
        var pending: (image: CGImage, fingerprint: Int, start: Double)?
        var firstFrame: CGImage?
        var written = 0

        func emit(_ image: CGImage, until end: Double) {
            guard var c = clock else { return }
            let cs = c.delay(until: end)
            clock = c
            let seconds = Double(cs) / 100
            CGImageDestinationAddImage(destinationRef, image, [
                kCGImagePropertyGIFDictionary: [
                    kCGImagePropertyGIFDelayTime: seconds,
                    kCGImagePropertyGIFUnclampedDelayTime: seconds,
                ],
            ] as CFDictionary)
            written += 1
        }

        for await result in generator.images(for: times) {
            try Task.checkCancellation()
            guard let image = try? result.image else { continue }
            let time = result.requestedTime.seconds
            let fingerprint = Self.fingerprint(image)
            if firstFrame == nil { firstFrame = image }
            if let current = pending {
                if current.fingerprint == fingerprint { continue } // 画面没变:延长上一帧
                emit(current.image, until: time)
            } else {
                clock = GIFDelayClock(start: time)
            }
            pending = (image, fingerprint, time)
        }
        if let last = pending {
            emit(last.image, until: max(duration, last.start + step))
        }
        guard written > 0, CGImageDestinationFinalize(destinationRef) else {
            throw ExportError.encodeFailed("GIF")
        }
        return firstFrame
    }

    /// 帧指纹:整帧像素字节哈希(判定「和上一帧完全一样」,用于合并静止段)。
    private static func fingerprint(_ image: CGImage) -> Int {
        guard let data = image.dataProvider?.data else { return Int.random(in: .min ... .max) }
        var hasher = Hasher()
        hasher.combine(bytes: UnsafeRawBufferPointer(start: CFDataGetBytePtr(data),
                                                     count: CFDataGetLength(data)))
        return hasher.finalize()
    }

    // MARK: - 实况照片

    struct LivePhotoOutput {
        /// 关键帧(托盘缩略图 / 预览)。
        let still: CGImage
        /// 已写好的实况照片配对文件(JPEG + MOV;没存进「照片」时为空)。
        let pairedFiles: [URL]
        let savedToPhotos: Bool
        /// 单文件 Motion Photo(没选这个去向时为 nil)。
        let motionPhoto: URL?
    }

    /// 母带 → 实况照片。关键帧取正中间(与 iPhone 一致)。
    /// - Parameters:
    ///   - workDirectory: 配对文件的落脚处(存进「照片」后仍保留,供托盘预览/拖出)。
    ///   - motionPhotoDestination: 单文件 Motion Photo 的目标路径(不需要时 nil)。
    static func makeLivePhoto(from master: URL, workDirectory: URL,
                              savesToPhotos: Bool,
                              motionPhotoDestination: URL?) async throws -> LivePhotoOutput {
        let asset = AVURLAsset(url: master)
        let duration = try await asset.load(.duration)
        guard duration.seconds > 0 else { throw ExportError.noVideoTrack }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let (still, stillTime) = try await generator.image(at: CMTimeMultiplyByFloat64(duration,
                                                                                         multiplier: 0.5))

        var pairedFiles: [URL] = []
        var saved = false
        if savesToPhotos {
            let identifier = UUID().uuidString
            let photoURL = workDirectory.appendingPathComponent("LivePhoto.jpg")
            let videoURL = workDirectory.appendingPathComponent("LivePhoto.mov")
            try writeJPEG(still, to: photoURL, contentIdentifier: identifier)
            try await remux(asset: asset, to: videoURL, fileType: .mov,
                            contentIdentifier: identifier, stillImageTime: stillTime)
            pairedFiles = [photoURL, videoURL]
            try await saveLivePhotoToLibrary(photo: photoURL, video: videoURL)
            saved = true
        }

        var motionURL: URL?
        if let motionPhotoDestination {
            let mp4URL = workDirectory.appendingPathComponent("motion.mp4")
            try await exportMP4(asset: asset, to: mp4URL,
                                preset: AVAssetExportPreset1920x1080)
            guard let jpeg = jpegData(still),
                  let video = try? Data(contentsOf: mp4URL),
                  let file = MotionPhoto.assemble(jpeg: jpeg, video: video,
                                                  presentationTimestampUs: Int64(stillTime.seconds * 1_000_000))
            else { throw ExportError.encodeFailed("Motion Photo") }
            try file.write(to: motionPhotoDestination, options: .atomic)
            try? FileManager.default.removeItem(at: mp4URL)
            motionURL = motionPhotoDestination
        }
        return LivePhotoOutput(still: still, pairedFiles: pairedFiles, savedToPhotos: saved,
                               motionPhoto: motionURL)
    }

    /// 存进「照片」:一张照片 + 配对视频 = 一个实况照片资源。只申请「仅添加」权限。
    static func saveLivePhotoToLibrary(photo: URL, video: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw ExportError.photosDenied }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                request.addResource(with: .photo, fileURL: photo, options: options)
                request.addResource(with: .pairedVideo, fileURL: video, options: options)
            }
        } catch {
            throw ExportError.photosFailed(error)
        }
    }

    // MARK: - 缩略图 / 时长

    static func poster(of url: URL, fraction: Double = 0, maxPixelSize: CGFloat = 480) async -> CGImage? {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration) else { return nil }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
        let time = CMTimeMultiplyByFloat64(duration, multiplier: max(0, min(1, fraction)))
        return try? await generator.image(at: time).image
    }

    static func duration(of url: URL) async -> Double {
        (try? await AVURLAsset(url: url).load(.duration).seconds) ?? 0
    }

    // MARK: - 底层工具

    /// 重封装:画面原样拷贝,所有音轨混成一条 AAC;可选写入实况照片所需的元数据
    /// (内容 ID + 关键帧时刻的 still-image-time 定时元数据)。
    static func remux(asset: AVAsset, to url: URL, fileType: AVFileType,
                      contentIdentifier: String? = nil, stillImageTime: CMTime? = nil) async throws {
        try? FileManager.default.removeItem(at: url)
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw ExportError.noVideoTrack
        }
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let formatHint = try await videoTrack.load(.formatDescriptions).first
        let transform = try await videoTrack.load(.preferredTransform)

        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: url, fileType: fileType)

        let videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: nil)
        videoOutput.alwaysCopiesSampleData = false
        reader.add(videoOutput)
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil,
                                            sourceFormatHint: formatHint)
        videoInput.transform = transform
        writer.add(videoInput)

        var audioPair: (AVAssetReaderAudioMixOutput, AVAssetWriterInput)?
        if !audioTracks.isEmpty {
            let mix = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
            reader.add(mix)
            let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 160_000,
            ])
            writer.add(audioInput)
            audioPair = (mix, audioInput)
        }

        var metadataAdaptor: AVAssetWriterInputMetadataAdaptor?
        if let contentIdentifier {
            let item = AVMutableMetadataItem()
            item.keySpace = .quickTimeMetadata
            item.key = AVMetadataKey.quickTimeMetadataKeyContentIdentifier.rawValue as NSString
            item.value = contentIdentifier as NSString
            item.dataType = kCMMetadataBaseDataType_UTF8 as String
            writer.metadata = [item]
        }
        if stillImageTime != nil {
            let spec: [String: Any] = [
                kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String:
                    "mdta/com.apple.quicktime.still-image-time",
                kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String:
                    kCMMetadataBaseDataType_SInt8 as String,
            ]
            var description: CMFormatDescription?
            CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
                allocator: kCFAllocatorDefault, metadataType: kCMMetadataFormatType_Boxed,
                metadataSpecifications: [spec] as CFArray, formatDescriptionOut: &description)
            let input = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil,
                                           sourceFormatHint: description)
            writer.add(input)
            metadataAdaptor = AVAssetWriterInputMetadataAdaptor(assetWriterInput: input)
        }

        guard reader.startReading() else { throw ExportError.encodeFailed("remux") }
        guard writer.startWriting() else { throw ExportError.encodeFailed("remux") }

        // 以第一帧画面的时间开会话(母带的时间线起点不一定是 0)
        guard let firstVideo = videoOutput.copyNextSampleBuffer() else {
            reader.cancelReading()
            writer.cancelWriting()
            throw ExportError.noVideoTrack
        }
        let start = CMSampleBufferGetPresentationTimeStamp(firstVideo)
        writer.startSession(atSourceTime: start)

        if let adaptor = metadataAdaptor, let stillImageTime {
            let item = AVMutableMetadataItem()
            item.keySpace = .quickTimeMetadata
            item.key = "com.apple.quicktime.still-image-time" as NSString
            item.value = 0 as NSNumber
            item.dataType = kCMMetadataBaseDataType_SInt8 as String
            let frame = CMTime(value: 1, timescale: 30)
            let group = AVTimedMetadataGroup(items: [item],
                                             timeRange: CMTimeRange(start: CMTimeAdd(start, stillImageTime),
                                                                    duration: frame))
            adaptor.append(group)
            adaptor.assetWriterInput.markAsFinished()
        }

        async let videoDone: Void = pump(output: videoOutput, into: videoInput, first: firstVideo,
                                         label: "dev.ringgo.remux.video")
        if let (mix, audioInput) = audioPair {
            async let audioDone: Void = pump(output: mix, into: audioInput, first: nil,
                                             label: "dev.ringgo.remux.audio")
            _ = await (videoDone, audioDone)
        } else {
            await videoDone
        }

        if reader.status == .failed {
            writer.cancelWriting()
            throw ExportError.encodeFailed("remux")
        }
        await writer.finishWriting()
        guard writer.status == .completed else { throw ExportError.encodeFailed("remux") }
    }

    /// 把一路 reader 输出灌进 writer 输入,读完即 markAsFinished。
    private static func pump(output: AVAssetReaderOutput, into input: AVAssetWriterInput,
                             first: CMSampleBuffer?, label: String) async {
        let queue = DispatchQueue(label: label)
        // reader/writer 对象只在这条串行队列上被碰,装进盒子跨过 @Sendable 闭包
        let box = PumpState(output: output, input: input, pending: first)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            box.input.requestMediaDataWhenReady(on: queue) {
                guard !box.done else { return }
                while box.input.isReadyForMoreMediaData {
                    let buffer = box.pending ?? box.output.copyNextSampleBuffer()
                    box.pending = nil
                    guard let buffer, box.input.append(buffer) else {
                        box.input.markAsFinished()
                        box.done = true
                        continuation.resume()
                        return
                    }
                }
            }
        }
    }

    private final class PumpState: @unchecked Sendable {
        let output: AVAssetReaderOutput
        let input: AVAssetWriterInput
        var pending: CMSampleBuffer?
        var done = false
        init(output: AVAssetReaderOutput, input: AVAssetWriterInput, pending: CMSampleBuffer?) {
            self.output = output
            self.input = input
            self.pending = pending
        }
    }

    static func exportMP4(asset: AVAsset, to url: URL, preset: String) async throws {
        try? FileManager.default.removeItem(at: url)
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
            throw ExportError.encodeFailed("MP4")
        }
        if #available(macOS 15.0, *) {
            try await session.export(to: url, as: .mp4)
        } else {
            session.outputURL = url
            session.outputFileType = .mp4
            await session.export()
            guard session.status == .completed else {
                throw session.error ?? ExportError.encodeFailed("MP4")
            }
        }
    }

    static func writeJPEG(_ image: CGImage, to url: URL, contentIdentifier: String?) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString,
                                                                1, nil) else {
            throw ExportError.encodeFailed("JPEG")
        }
        var properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.92]
        if let contentIdentifier {
            // 实况照片配对键:Apple MakerNote 的 17 号字段 = MOV 里的内容 ID
            properties[kCGImagePropertyMakerAppleDictionary] = ["17": contentIdentifier]
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ExportError.encodeFailed("JPEG") }
    }

    static func jpegData(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData,
                                                                 UTType.jpeg.identifier as CFString,
                                                                 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image,
                                   [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    static func moveReplacing(_ source: URL, to destination: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.createDirectory(at: destination.deletingLastPathComponent(),
                               withIntermediateDirectories: true)
        try fm.moveItem(at: source, to: destination)
    }
}
