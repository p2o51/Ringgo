import CoreGraphics

/// F25 录制的纯几何 / 时序计算(无 AppKit / AVFoundation 依赖,可单测)。
public enum RecordingMath {

    /// 编码输出像素尺寸:区域点尺寸 × 缩放,按编码器上限等比缩小,再取偶数
    /// (4:2:0 色度子采样要求宽高为偶数)。
    /// - Parameter maxDimension: 长边上限(H.264 硬件编码器 4096;HEVC 可到 8192)。
    public static func outputPixelSize(regionPoints: CGSize, scale: CGFloat,
                                       maxDimension: CGFloat) -> CGSize {
        var w = max(regionPoints.width, 1) * max(scale, 0.01)
        var h = max(regionPoints.height, 1) * max(scale, 0.01)
        let longest = max(w, h)
        if longest > maxDimension {
            let f = maxDimension / longest
            w *= f
            h *= f
        }
        func even(_ v: CGFloat) -> CGFloat { max(2, (v / 2).rounded(.down) * 2) }
        return CGSize(width: even(w), height: even(h))
    }

    /// 控制条摆位(AppKit 全局坐标,左下原点):区域正下方居中 → 正上方 →
    /// 区域内底部;横向夹进可见区,永远不出屏。
    public static func controlBarOrigin(barSize: CGSize, region: CGRect, visible: CGRect,
                                        gap: CGFloat = 14, margin: CGFloat = 8) -> CGPoint {
        let minX = visible.minX + margin
        let maxX = visible.maxX - margin - barSize.width
        let x = min(max(region.midX - barSize.width / 2, minX), max(minX, maxX))

        let below = region.minY - gap - barSize.height
        if below >= visible.minY + margin {
            return CGPoint(x: x, y: below)
        }
        let above = region.maxY + gap
        if above + barSize.height <= visible.maxY - margin {
            return CGPoint(x: x, y: above)
        }
        // 区域几乎占满整屏:放进区域内底部(控制条不入镜,见 ScreenRecorder 的排除过滤)
        let inside = max(region.minY, visible.minY) + gap + 24
        return CGPoint(x: x, y: min(inside, visible.maxY - margin - barSize.height))
    }

    /// GIF 帧时长(厘秒):按「累计时间取整」求差,避免逐帧四舍五入的累积漂移;
    /// 每帧至少 2cs——浏览器会把 0/1cs 的帧当成 10cs 播,反而更慢。
    /// - Parameter boundaries: 各帧起始时间(秒,递增)+ 末尾结束时间;帧数 = count - 1。
    public static func gifCentisecondDelays(boundaries: [Double]) -> [Int] {
        guard let first = boundaries.first, boundaries.count >= 2 else { return [] }
        var clock = GIFDelayClock(start: first)
        return boundaries.dropFirst().map { clock.delay(until: $0) }
    }
}

/// GIF 帧时长的流式版本(编码时逐帧喂,不必先攒齐所有帧)。
public struct GIFDelayClock: Sendable {
    private var emittedCS: Int

    public init(start: Double) {
        emittedCS = Int((start * 100).rounded())
    }

    /// 当前帧显示到 `end`(秒)为止的时长(厘秒,至少 2)。
    public mutating func delay(until end: Double) -> Int {
        let cs = Int((end * 100).rounded())
        let delay = max(2, cs - emittedCS)
        emittedCS += delay
        return delay
    }
}

/// 录制时间轴:暂停区间内的采样丢弃,之后的采样整体前移累计暂停时长。
/// 按**区间**判定而不是「当前是否暂停」:恢复后才迟到的、时间戳落在暂停区间里的
/// 缓冲帧也必须丢掉,否则输出时间戳倒退,AVAssetWriter 直接报错失败。
public struct RecordingTimeline: Equatable, Sendable {
    public private(set) var pauses: [ClosedRange<Double>] = []
    public private(set) var pauseStart: Double?

    public init() {}

    public var isPaused: Bool { pauseStart != nil }

    public mutating func pause(at t: Double) {
        guard pauseStart == nil else { return }
        pauseStart = t
    }

    public mutating func resume(at t: Double) {
        guard let start = pauseStart else { return }
        pauseStart = nil
        if t > start { pauses.append(start...t) }
    }

    /// 源时间 → 输出时间;落在暂停(含进行中的暂停)里返回 nil = 丢弃。
    public func outputTime(for t: Double) -> Double? {
        if let start = pauseStart, t >= start { return nil }
        var shift = 0.0
        for range in pauses {
            if range.contains(t) { return nil }
            if range.upperBound <= t { shift += range.upperBound - range.lowerBound }
        }
        return t - shift
    }

    /// 截至 t 已累计的暂停时长(录制计时器显示用)。
    public func pausedDuration(until t: Double) -> Double {
        var total = pauses.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) }
        if let start = pauseStart, t > start { total += t - start }
        return total
    }
}
