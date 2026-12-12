import AppKit
import C2SCore

/// F1 晃动指针唤起:全局 mouseMoved → `PointerShakeDetector`。
///
/// 权限:只监听鼠标移动(不碰键盘、不拦截、不合成事件)→ 免辅助功能、免输入监控
/// (NSEvent 全局 monitor 只有键盘类事件才要求 AX 信任)。拖拽是另一类事件
/// (leftMouseDragged 等),天然不进来,按住鼠标来回拖不会误触发。
/// 光标被锁定/隐藏(游戏、全屏视频)时 mouseLocation 不动,同样不会触发。
///
/// 与系统「晃动鼠标指针以定位」并行不冲突:双方都只读指针轨迹,互不吞事件;
/// 系统放大的光标恰好成为「已触发」的视觉反馈,抓屏默认不含光标。
@MainActor
final class PointerShakeTrigger {

    /// 晃到一半(出现第一个来回):预热抓屏管线。
    var onPrimed: (() -> Void)?
    /// 晃动成立;参数 = 晃动中心(AppKit 全局坐标,左下原点,同 NSEvent.mouseLocation)。
    var onShake: ((CGPoint) -> Void)?

    private var detector = PointerShakeDetector()
    /// 诊断:最近 1.5s 的采样(仅 `c2s.debug.pointerShakeLog` 打开时记录、触发时落盘)。
    private var recent: [(t: TimeInterval, p: CGPoint)] = []
    private var debugLog = UserDefaults.standard.bool(forKey: "c2s.debug.pointerShakeLog")
    /// 诊断:已触发、正在补录触发后 0.4s 的那一条(看末笔走没走够、之后是否就停了)。
    private var pendingLog: (center: CGPoint, fireTime: TimeInterval, samples: [(t: TimeInterval, p: CGPoint)])?
    /// global(其他 App 前台)+ local(自家设置窗等前台)两路,停用时逐个移除。
    private var monitors: [Any] = []

    var isRunning: Bool { !monitors.isEmpty }

    func start() {
        guard monitors.isEmpty else { return }
        detector.reset()
        debugLog = UserDefaults.standard.bool(forKey: "c2s.debug.pointerShakeLog")
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.feed(event) }
        }) {
            monitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.feed(event) }
            return event // 不吞事件
        }) {
            monitors.append(local)
        }
    }

    func stop() {
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors.removeAll()
        detector.reset()
        flushDebugLog()
        recent.removeAll()
    }

    private func feed(_ event: NSEvent) {
        let point = Self.globalLocation(of: event)
        if debugLog {
            recent.append((event.timestamp, point))
            recent.removeAll { event.timestamp - $0.t > 1.5 }
            if pendingLog != nil {
                pendingLog?.samples.append((event.timestamp, point))
                if event.timestamp - pendingLog!.fireTime >= 0.4 { flushDebugLog() }
            }
        }
        switch detector.process(point, at: event.timestamp) {
        case .primed?:
            onPrimed?()
        case .shake(let center)?:
            if debugLog {
                flushDebugLog() // 上一条还在补录(冷却内不会发生,保险)
                pendingLog = (center, event.timestamp, recent)
                // 覆盖层出来后指针可能不再动、收不到事件:0.5s 兜底落盘
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    MainActor.assumeIsolated { self?.flushDebugLog() }
                }
            }
            onShake?(center)
        case nil:
            break
        }
    }

    /// 事件自身的位置(AppKit 全局坐标)。不用 `NSEvent.mouseLocation`:那是处理时刻的
    /// 指针位置,主线程一忙事件积压,位置就和 event.timestamp 对不上,笔速/间隔全算歪。
    private static func globalLocation(of event: NSEvent) -> CGPoint {
        guard let cg = event.cgEvent?.location else { return NSEvent.mouseLocation }
        // CG 全局(主屏左上原点,y 向下)→ AppKit 全局(主屏左下原点),基准轴 = 主屏高
        return CGPoint(x: cg.x, y: CGDisplayBounds(CGMainDisplayID()).height - cg.y)
    }

    /// 诊断日志:~/Library/Logs/Ringgo/pointer-shake.log,一次触发一行
    /// (时间、中心、触发时刻 fire=秒、触发前 1.5s + 触发后 0.4s 轨迹)。
    /// 用户报「这次是误触」时按时间对上轨迹,拿真实手感数据调阈值。
    private func flushDebugLog() {
        guard let log = pendingLog, let t0 = log.samples.first?.t else { return }
        pendingLog = nil
        let center = log.center
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Ringgo", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("pointer-shake.log")
        let track = log.samples.map { String(format: "%.3f,%.0f,%.0f", $0.t - t0, $0.p.x, $0.p.y) }
            .joined(separator: " ")
        let fire = String(format: "fire=%.3f", log.fireTime - t0)
        let line = "\(ISO8601DateFormatter().string(from: Date())) center=\(Int(center.x)),\(Int(center.y)) \(fire) \(track)\n"
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }
}
