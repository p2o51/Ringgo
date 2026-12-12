import AppKit
import CoreGraphics
import Foundation
import Vision
import os
import C2SCore

private let workerLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Ringgo", category: "OCRWorkerPool")

// MARK: - 跨进程 OCR 通信协议（零拷贝 mmap BGRA + 单行 JSON）

/// 父进程发给 `--ocr-worker` 的单瓦片识别请求。
struct OCRWorkerTileRequest: Codable, Sendable {
    let id: Int
    let path: String
    let width: Int
    let height: Int
    let bytesPerRow: Int
    let bitmapInfo: UInt32
    let cropX: Double
    let cropY: Double
    let cropW: Double
    let cropH: Double
    let scaleX: Double
    let scaleY: Double
    let scale: Double
    let tileIndex: Int
}

struct OCRWorkerRectDTO: Codable, Sendable {
    let x: Double
    let y: Double
    let w: Double
    let h: Double

    init(_ r: CGRect) {
        self.x = r.origin.x
        self.y = r.origin.y
        self.w = r.size.width
        self.h = r.size.height
    }

    var cgRect: CGRect { CGRect(x: x, y: y, width: w, height: h) }
}

struct OCRWorkerWordDTO: Codable, Sendable {
    let t: String
    let r: OCRWorkerRectDTO
}

struct OCRWorkerLineDTO: Codable, Sendable {
    let r: OCRWorkerRectDTO
    let w: [OCRWorkerWordDTO]
}

struct OCRWorkerTileResponse: Codable, Sendable {
    let id: Int
    let tileIndex: Int
    let lines: [OCRWorkerLineDTO]
}

private struct OCRWorkerReadyBanner: Codable, Sendable {
    let ready: Bool
}

// MARK: - 零拷贝原始像素导出与映射

struct OCRSharedRawFrame: Sendable {
    let url: URL
    let width: Int
    let height: Int
    let bytesPerRow: Int
    let bitmapInfo: UInt32

    /// 把全屏 CGImage 原始 32-bit 像素直写临时文件供多进程 mmap 共享（跳过 PNG/JPEG 编解码）。
    static func write(image: CGImage) -> OCRSharedRawFrame? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("c2s-ocr-\(UUID().uuidString).raw")
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return nil }

        // 快路径:SCScreenshotManager 产出的标准 32-bit RGB/BGRA 图直接写原始字节，无需重绘。
        if image.bitsPerComponent == 8,
           image.bitsPerPixel == 32,
           image.colorSpace?.model == .rgb,
           let cfData = image.dataProvider?.data {
            let data = cfData as Data
            let expectedBytes = image.bytesPerRow * h
            if data.count >= expectedBytes {
                do {
                    try data.write(to: url, options: [])
                    return OCRSharedRawFrame(
                        url: url,
                        width: w,
                        height: h,
                        bytesPerRow: image.bytesPerRow,
                        bitmapInfo: image.bitmapInfo.rawValue)
                } catch {
                    workerLog.error("写共享原始帧失败: \(error.localizedDescription, privacy: .public)")
                    return nil
                }
            }
        }

        // 兜底:非 32-bit RGB 布局先规范化到 premultipliedLast
        let bpr = w * 4
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        var bytes = Data(count: bpr * h)
        let ok: Bool = bytes.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(data: base,
                                      width: w,
                                      height: h,
                                      bitsPerComponent: 8,
                                      bytesPerRow: bpr,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: bitmapInfo) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        do {
            try bytes.write(to: url, options: [])
            return OCRSharedRawFrame(url: url, width: w, height: h, bytesPerRow: bpr, bitmapInfo: bitmapInfo)
        } catch {
            workerLog.error("写规范化共享帧失败: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    func removeFile() {
        try? FileManager.default.removeItem(at: url)
    }
}

// MARK: - 无头子进程入口（`Ringgo --ocr-worker`）

/// 独立 OS 进程 OCR 工作循环:
/// Apple Vision 底层 `CoreRecognition` 存在进程级全局串行锁，单进程内多线程跑 4 块瓦片
/// 会被串行化（~1940ms）且卡住主进程即时点选 ROI（~964ms）。
/// 通过复用自身二进制以 `--ocr-worker` 启动无头子进程（不进 NSApplication/SwiftUI，
/// 无菜单栏、无 Dock 图标、父进程退出即随 stdin EOF 自动退出），4 块瓦片真正并行跑满 GPU
/// （全屏 3456×2234 从 ~2800ms 压到 ~557ms），且主进程的即时 ROI 完全不被阻塞（~71ms）。
public enum OCRWorkerMain {
    public static func run() {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        // 预热一次极小图，复用父进程已编译好的系统 GPU/Vision 缓存（~150-250ms）
        OCRService.warmUpSingleProcessSync()

        if let bannerData = try? encoder.encode(OCRWorkerReadyBanner(ready: true)),
           let bannerStr = String(data: bannerData, encoding: .utf8) {
            FileHandle.standardOutput.write(Data((bannerStr + "\n").utf8))
            fflush(stdout)
        }

        while let line = readLine(strippingNewline: true) {
            guard !line.isEmpty else { continue }
            guard let reqData = line.data(using: .utf8),
                  let req = try? decoder.decode(OCRWorkerTileRequest.self, from: reqData) else {
                continue
            }
            let lines = process(request: req)
            let response = OCRWorkerTileResponse(id: req.id, tileIndex: req.tileIndex, lines: lines)
            if let outData = try? encoder.encode(response) {
                var framed = outData
                framed.append(0x0A) // '\n'
                FileHandle.standardOutput.write(framed)
                fflush(stdout)
            }
        }
    }

    private static func process(request req: OCRWorkerTileRequest) -> [OCRWorkerLineDTO] {
        let url = URL(fileURLWithPath: req.path)
        guard let mapped = try? Data(contentsOf: url, options: .mappedIfSafe),
              mapped.count >= req.bytesPerRow * req.height,
              let provider = CGDataProvider(data: mapped as CFData),
              let fullImage = CGImage(
                  width: req.width,
                  height: req.height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: req.bytesPerRow,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo(rawValue: req.bitmapInfo),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent) else {
            return []
        }

        let cropRect = CGRect(x: req.cropX, y: req.cropY, width: req.cropW, height: req.cropH)
        guard let crop = fullImage.cropping(to: cropRect) else { return [] }

        let tileContext = DisplayContext(
            displayID: 0,
            screenFrame: .zero,
            pointSize: CGSize(width: cropRect.width / req.scaleX, height: cropRect.height / req.scaleY),
            pixelSize: CGSize(width: crop.width, height: crop.height),
            scale: req.scale)
        let ox = cropRect.minX / req.scaleX
        let oy = cropRect.minY / req.scaleY

        let recognized = OCRService.recognizeLines(image: crop, context: tileContext, tile: req.tileIndex)
        return recognized.map { line in
            OCRWorkerLineDTO(
                r: OCRWorkerRectDTO(line.rect.offsetBy(dx: ox, dy: oy)),
                w: line.words.map { word in
                    OCRWorkerWordDTO(t: word.text, r: OCRWorkerRectDTO(word.rect.offsetBy(dx: ox, dy: oy)))
                })
        }
    }
}

// MARK: - 常驻工作进程槽位（独占阻塞 I/O 线程，绝不占用 Swift 协作线程池）

private final class OCRWorkerSlot: @unchecked Sendable {
    let slotIndex: Int
    private let executableURL: URL
    private let lock = NSLock()
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var ready = false
    private var readyContinuations: [CheckedContinuation<Bool, Never>] = []
    private var pending: [Int: CheckedContinuation<[OCRService.RecognizedLine]?, Never>] = [:]
    private var isShutDown = false

    init(slotIndex: Int, executableURL: URL) {
        self.slotIndex = slotIndex
        self.executableURL = executableURL
    }

    var isReady: Bool {
        lock.lock()
        defer { lock.unlock() }
        return ready && (process?.isRunning ?? false)
    }

    /// 启动子进程并等待 `{"ready":true}` 握手（超时或异常返回 false）。
    func startAndWaitReady() async -> Bool {
        let alreadyReady: Bool = {
            lock.lock()
            defer { lock.unlock() }
            if isShutDown { return false }
            return ready && (process?.isRunning ?? false)
        }()
        if alreadyReady { return true }

        return await withCheckedContinuation { cont in
            lock.lock()
            if isShutDown {
                lock.unlock()
                cont.resume(returning: false)
                return
            }
            if ready && (process?.isRunning ?? false) {
                lock.unlock()
                cont.resume(returning: true)
                return
            }
            let needSpawn = (process == nil || !(process?.isRunning ?? false))
            readyContinuations.append(cont)
            lock.unlock()

            if needSpawn {
                spawn()
            }
        }
    }

    /// 向本槽位派发单个瓦片识别请求；进程未就绪/崩溃返回 nil（由调用方平滑回退进程内识别）。
    func runTile(_ request: OCRWorkerTileRequest) async -> [OCRService.RecognizedLine]? {
        guard let payload = try? JSONEncoder().encode(request) else { return nil }
        var lineData = payload
        lineData.append(0x0A)

        return await withCheckedContinuation { cont in
            lock.lock()
            guard ready, let proc = process, proc.isRunning, let stdin = stdinHandle else {
                lock.unlock()
                cont.resume(returning: nil)
                return
            }
            pending[request.id] = cont
            lock.unlock()

            do {
                try stdin.write(contentsOf: lineData)
            } catch {
                lock.lock()
                let orphaned = pending.removeValue(forKey: request.id)
                lock.unlock()
                orphaned?.resume(returning: nil)
            }
        }
    }

    func shutdownSync() {
        lock.lock()
        isShutDown = true
        ready = false
        let proc = process
        let stdin = stdinHandle
        process = nil
        stdinHandle = nil
        let waitingReady = readyContinuations
        readyContinuations.removeAll()
        let waitingJobs = Array(pending.values)
        pending.removeAll()
        lock.unlock()

        try? stdin?.close()
        if let proc, proc.isRunning {
            proc.terminate()
        }
        waitingReady.forEach { $0.resume(returning: false) }
        waitingJobs.forEach { $0.resume(returning: nil) }
    }

    private func spawn() {
        let proc = Process()
        proc.executableURL = executableURL
        proc.arguments = ["--ocr-worker"]
        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        lock.lock()
        guard !isShutDown else {
            lock.unlock()
            return
        }
        process = proc
        stdinHandle = inPipe.fileHandleForWriting
        ready = false
        lock.unlock()

        do {
            try proc.run()
        } catch {
            workerLog.error("启动 OCR worker[\(self.slotIndex)] 失败: \(error.localizedDescription, privacy: .public)")
            handleDisconnect()
            return
        }

        // 独占后台线程逐行读 stdout，绝不阻塞 Swift 协作线程池
        let readHandle = outPipe.fileHandleForReading
        let thread = Thread { [weak self] in
            self?.readLoop(handle: readHandle)
        }
        thread.name = "dev.ringgo.ocr-worker-reader.\(slotIndex)"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    private func readLoop(handle: FileHandle) {
        let decoder = JSONDecoder()
        let fd = handle.fileDescriptor
        var rawBuf = [UInt8](repeating: 0, count: 65536)
        var buffer = Data()
        while true {
            // 必须直接调 POSIX read(2) 而不是 FileHandle.read(upToCount:):
            // 后者会在管道上一直循环等到凑满 64KB 或 EOF 才返回，导致握手和行消息永久卡住。
            let n = rawBuf.withUnsafeMutableBytes { ptr in
                Darwin.read(fd, ptr.baseAddress, ptr.count)
            }
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            buffer.append(contentsOf: rawBuf[0..<n])

            while let newlineIdx = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer[..<newlineIdx]
                buffer.removeSubrange(...newlineIdx)
                guard !lineData.isEmpty else { continue }

                if let resp = try? decoder.decode(OCRWorkerTileResponse.self, from: lineData) {
                    let converted = resp.lines.map { dto in
                        OCRService.RecognizedLine(
                            tile: resp.tileIndex,
                            rect: dto.r.cgRect,
                            words: dto.w.map { ($0.t, $0.r.cgRect) })
                    }
                    lock.lock()
                    let cont = pending.removeValue(forKey: resp.id)
                    lock.unlock()
                    cont?.resume(returning: converted)
                } else if let banner = try? decoder.decode(OCRWorkerReadyBanner.self, from: lineData),
                          banner.ready {
                    lock.lock()
                    ready = true
                    let waiters = readyContinuations
                    readyContinuations.removeAll()
                    lock.unlock()
                    waiters.forEach { $0.resume(returning: true) }
                }
            }
        }
        handleDisconnect()
    }

    private func handleDisconnect() {
        lock.lock()
        ready = false
        process = nil
        let stdin = stdinHandle
        stdinHandle = nil
        let waiters = readyContinuations
        readyContinuations.removeAll()
        let jobs = Array(pending.values)
        pending.removeAll()
        lock.unlock()

        try? stdin?.close()
        waiters.forEach { $0.resume(returning: false) }
        jobs.forEach { $0.resume(returning: nil) }
    }
}

// MARK: - 多进程并行 OCR 工作池

/// 管理常驻 `--ocr-worker` 池:
/// - 启动期在主进程单次预热之后再拉起 2-4 个子进程（复用已编译的 macOS 模型缓存，无编译锁争抢）
/// - 单进程内 `xctest` 等测试宿主自动保持禁用，不影响单测
/// - 任意子进程故障或未就绪时按瓦片无缝回退到主进程 `OCRService.recognizeLines`
public final class OCRWorkerPool: @unchecked Sendable {

    public static let shared = OCRWorkerPool(
        executableURL: defaultExecutableURL(),
        workerCount: defaultWorkerCount())

    private let slots: [OCRWorkerSlot]
    private let jobIDLock = NSLock()
    private var nextJobID = 1

    public init(executableURL: URL?, workerCount: Int) {
        if let executableURL, workerCount > 0 {
            self.slots = (0..<workerCount).map { OCRWorkerSlot(slotIndex: $0, executableURL: executableURL) }
        } else {
            self.slots = []
        }
    }

    /// 仅在真正的 `Ringgo` / `C2S` 可执行文件内自动启用，避免 `xctest` 误拉起自身。
    private static func defaultExecutableURL() -> URL? {
        guard let url = Bundle.main.executableURL else { return nil }
        let name = url.lastPathComponent
        guard name == "Ringgo" || name == "C2S" else { return nil }
        return url
    }

    /// 16GB+ 机型拉起最多 4 个 worker 跑满 2×2 全屏并行；8GB 机型控制在 2 个兼顾内存。
    private static func defaultWorkerCount() -> Int {
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let ramGB = ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024)
        let cap = ramGB >= 16 ? 4 : 2
        return min(cap, max(2, cores / 2))
    }

    /// 当前至少有 2 个就绪工作进程时才启用跨进程分块加速（1 个不如进程内直接跑）。
    public var readyWorkerCount: Int {
        slots.filter(\.isReady).count
    }

    /// 后台预热工作池:先预热第 0 个槽位，确认系统模型缓存已就绪后再并行拉起其余槽位，
    /// 避免新二进制首次冷编译时 4 个进程同时撞进系统编译队列导致 4× 排队耗时。
    public func warmUp() async {
        guard let first = slots.first else { return }
        let t0 = Date()
        var readyCount = (await first.startAndWaitReady()) ? 1 : 0
        if slots.count > 1 {
            await withTaskGroup(of: Bool.self) { group in
                for slot in slots.dropFirst() {
                    group.addTask { await slot.startAndWaitReady() }
                }
                for await ok in group where ok { readyCount += 1 }
            }
        }
        workerLog.notice("OCR 多进程池预热完成: \(readyCount)/\(self.slots.count) 就绪, \(Date().timeIntervalSince(t0), format: .fixed(precision: 2), privacy: .public) 秒")
    }

    /// 立即关闭全部工作进程（App 退出时同步调用）。
    public func shutdownSync() {
        for slot in slots {
            slot.shutdownSync()
        }
    }

    private func allocateJobID() -> Int {
        jobIDLock.lock()
        defer { jobIDLock.unlock() }
        let id = nextJobID
        nextJobID &+= 1
        return id
    }

    /// 用多进程池并行识别多块瓦片；若池未就绪返回 nil（调用方走进程内识别）。
    func recognizeTiles(
        image: CGImage,
        context: DisplayContext,
        tiles: [OCRService.Tile],
        order: [Int],
        onTile: @escaping @Sendable (Int, [OCRService.RecognizedLine]) -> Void
    ) async -> [[OCRService.RecognizedLine]]? {
        let readySlots = slots.filter(\.isReady)
        guard readySlots.count >= 2, tiles.count > 1 else { return nil }

        guard let sharedFrame = OCRSharedRawFrame.write(image: image) else { return nil }
        defer { sharedFrame.removeFile() }

        let sx = context.effectiveScaleX
        let sy = context.effectiveScaleY
        let fullSize = CGSize(width: image.width, height: image.height)

        var results = Array(repeating: [OCRService.RecognizedLine](), count: tiles.count)

        await withTaskGroup(of: (OCRWorkerSlot, Int, [OCRService.RecognizedLine]).self) { group in
            var nextPos = 0

            func dispatch(on slot: OCRWorkerSlot) {
                guard nextPos < order.count, !Task.isCancelled else { return }
                let tileIndex = order[nextPos]
                let tile = tiles[tileIndex]
                nextPos += 1

                let req = OCRWorkerTileRequest(
                    id: allocateJobID(),
                    path: sharedFrame.url.path,
                    width: sharedFrame.width,
                    height: sharedFrame.height,
                    bytesPerRow: sharedFrame.bytesPerRow,
                    bitmapInfo: sharedFrame.bitmapInfo,
                    cropX: tile.crop.origin.x,
                    cropY: tile.crop.origin.y,
                    cropW: tile.crop.size.width,
                    cropH: tile.crop.size.height,
                    scaleX: sx,
                    scaleY: sy,
                    scale: context.scale,
                    tileIndex: tileIndex)

                group.addTask {
                    if let rawLines = await slot.runTile(req) {
                        let owned = OCRService.ownedWords(rawLines, tile: tile, fullPixelSize: fullSize,
                                                          scaleX: sx, scaleY: sy)
                        return (slot, tileIndex, owned)
                    }
                    // 该槽位意外掉线:无缝降级到进程内识别，不丢瓦片，并异步拉起槽位
                    Task.detached(priority: .utility) { _ = await slot.startAndWaitReady() }
                    guard !Task.isCancelled, let crop = image.cropping(to: tile.crop) else {
                        return (slot, tileIndex, [])
                    }
                    let tileContext = DisplayContext(
                        displayID: context.displayID,
                        screenFrame: .zero,
                        pointSize: CGSize(width: tile.crop.width / sx, height: tile.crop.height / sy),
                        pixelSize: CGSize(width: crop.width, height: crop.height),
                        scale: context.scale)
                    let ox = tile.crop.minX / sx
                    let oy = tile.crop.minY / sy
                    let fallback = OCRService.recognizeLines(image: crop, context: tileContext, tile: tileIndex).map {
                        OCRService.RecognizedLine(
                            tile: tileIndex,
                            rect: $0.rect.offsetBy(dx: ox, dy: oy),
                            words: $0.words.map { ($0.text, $0.rect.offsetBy(dx: ox, dy: oy)) })
                    }
                    return (slot, tileIndex, OCRService.ownedWords(fallback, tile: tile, fullPixelSize: fullSize,
                                                                   scaleX: sx, scaleY: sy))
                }
            }

            // 首批同时占满全部就绪 worker，哪个槽位先完成就立即把下一片派给那个空闲槽位
            for slot in readySlots {
                guard nextPos < order.count else { break }
                dispatch(on: slot)
            }

            while let (finishedSlot, tileIndex, ownedLines) = await group.next() {
                results[tileIndex] = ownedLines
                onTile(tileIndex, ownedLines)
                dispatch(on: finishedSlot)
            }
        }

        return results
    }
}
