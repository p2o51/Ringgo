import CoreGraphics
import Foundation

/// F1 晃动指针唤起(对标 Googlebook Magic Pointer 的「指着东西晃一晃」)的纯状态机。
///
/// 输入只有指针位置 + 时间戳(全局 mouseMoved 采样),逐轴(x / y 各一路)找「折返点」:
/// 指针朝一个方向走到极值,再反向退回 ≥ `minStrokeLength` 才确认极值处是一次折返(滞回,
/// 抖动与小幅修正不算)。同一轴在 `window` 内攒够 `requiredReversals` 次、且相邻折返
/// 间隔都 ≤ `maxStrokeDuration`(慢慢来回 = 正常移动,不算晃)→ 再过「原地来回」两道形状关 → 触发。
///
/// 形状关(2026-10-07 修误触):只数折返会把单向快甩当成晃动——手甩出前往反方向带一下、
/// 甩到头回弹再落定,指针加速把这些短促动作放大到 ≥36pt,三次折返就凑齐了;横甩时手腕
/// 画弧,垂直轴也能凑出来。真晃动是「在同一处来回」:
///  - 各笔幅度相近(`maxAmplitudeRatio`):快甩是一大笔夹几小笔;
///  - 同侧折返点相互靠近(`sameSideTolerance`,二维距离):快甩/画弧的折返点沿途散开。
/// 不过关的序列丢掉最老的折返继续滑动,紧接着的真晃动不会被吞。
///
/// 首尾两笔 + 笔速(2026-10-08 按真机日志 ~/Library/Logs/Ringgo/pointer-shake.log 修误触):
/// 3 次折返只校验了中间两整笔,首尾两笔只要 ≥36pt——「去了又回来」(往返 360pt)、长距离
/// 移动中途拎起鼠标挪位(传感器回读一小段)、大移动后的修正,都恰好是「两整笔 + 两头小反向」。
/// 现在首笔要 ≥`minLeadFraction`×平均笔幅、末笔(折返后正在走的这笔)要走到
/// ≥`minTrailFraction`× 才触发 = 至少「左右左右」四笔像样的来回。日志里有意的晃动每笔
/// 0.05–0.10s,误触的往返/挪位每笔 0.13–0.20s → `maxStrokeDuration` 从 0.26 收到 0.15。
///
/// 触发点取折返点包围盒中心:用户是「指着目标晃」,晃动区间的中心比松手那一刻的位置
/// 更接近目标。坐标系由调用方决定(只做差值与平均,不关心原点/朝向)。
public struct PointerShakeDetector {

    public struct Config: Equatable, Sendable {
        /// 一笔至少走多远才算折返(点)。滞回阈值,同时滤掉手抖与小幅修正。
        public var minStrokeLength: CGFloat = 36
        /// 相邻两次折返的最长间隔(秒)。超过 = 慢速来回,序列作废重来。
        /// 真机日志:有意晃动 0.05–0.10s/笔,误触的往返/挪位 0.13–0.20s/笔。
        public var maxStrokeDuration: TimeInterval = 0.15
        /// 触发所需折返次数(3 = 左右左右四笔)。
        public var requiredReversals: Int = 3
        /// 折返序列的总时间窗(秒)。
        public var window: TimeInterval = 0.9
        /// 触发后的冷却(秒):收尾的余晃不得二次触发。
        public var cooldown: TimeInterval = 0.8
        /// 序列内各笔幅度的最大/最小比上限。快甩 = 一大笔(数百点)夹几小笔回弹。
        public var maxAmplitudeRatio: CGFloat = 2.5
        /// 同侧折返点(隔一个)的二维距离上限,按平均笔幅的倍数计。原地晃 ≈ 0,
        /// 边晃边漂、手腕带出的垂直晃动都远小于一笔;快甩/画弧的折返点沿途散开。
        public var sameSideTolerance: CGFloat = 0.8
        /// 首笔(进入第一个折返的那笔)下限,按平均笔幅的倍数计。从静止原地起晃,首笔是
        /// 中心到一侧 ≈ 0.5;往返/挪位的首笔只是一下小反向。
        public var minLeadFraction: CGFloat = 0.3
        /// 末笔(最后一个折返之后正在走的那笔)走到平均笔幅的这个倍数才触发。
        /// 真晃动回到中心附近即可(+30~50ms);往返之后指针就停了,永远走不到。
        public var minTrailFraction: CGFloat = 0.5

        public init() {}
    }

    public enum Event: Equatable, Sendable {
        /// 第一次出现「来回」(折返数到 requiredReversals-1):调用方可借这一拍预热抓屏。
        case primed
        /// 晃动成立;`center` = 折返点包围盒中心(与输入同坐标系)。
        case shake(center: CGPoint)
    }

    public var config: Config

    private var axes = [AxisTracker(axis: .x), AxisTracker(axis: .y)]
    private var cooldownUntil: TimeInterval = -.infinity
    private var primedSent = false

    public init(config: Config = Config()) {
        self.config = config
    }

    public mutating func process(_ point: CGPoint, at time: TimeInterval) -> Event? {
        if time < cooldownUntil { return nil }
        var maxReversals = 0
        for i in axes.indices {
            axes[i].feed(point, at: time, config: config)
            if axes[i].turns.count >= config.requiredReversals {
                let recent = Array(axes[i].turns.suffix(config.requiredReversals))
                switch Self.evaluate(recent, trail: axes[i].currentStroke, config: config) {
                case .fire:
                    let center = Self.center(of: recent)
                    reset()
                    cooldownUntil = time + config.cooldown
                    return .shake(center: center)
                case .awaitTrail:
                    break // 形状已过关,等末笔走够(停住不走 → 超时清空)
                case .reject:
                    // 形状不像原地晃:丢最老的折返继续滑动(后面接着真晃仍能触发)
                    axes[i].dropOldestTurns(keeping: config.requiredReversals - 1)
                }
            }
            maxReversals = max(maxReversals, axes[i].turns.count)
        }
        if maxReversals == 0 { primedSent = false } // 序列作废 → 下一轮可再预热
        if !primedSent, maxReversals >= max(1, config.requiredReversals - 1) {
            primedSent = true
            return .primed
        }
        return nil
    }

    public mutating func reset() {
        for i in axes.indices { axes[i].reset() }
        primedSent = false
    }

    private enum Verdict { case fire, awaitTrail, reject }

    /// 形状关(各笔幅度相近 + 同侧折返点相互靠近 + 首笔像样)→ 末笔走够才触发(见类型注释)。
    private static func evaluate(_ turns: [Turn], trail: CGFloat, config: Config) -> Verdict {
        let strokes = zip(turns, turns.dropFirst()).map { abs($1.value - $0.value) }
        guard let shortest = strokes.min(), let longest = strokes.max(), shortest > 0 else { return .reject }
        guard longest / shortest <= config.maxAmplitudeRatio else { return .reject }
        let mean = strokes.reduce(0, +) / CGFloat(strokes.count)
        for (a, b) in zip(turns, turns.dropFirst(2)) {
            if hypot(a.point.x - b.point.x, a.point.y - b.point.y) > config.sameSideTolerance * mean {
                return .reject
            }
        }
        guard turns[0].lead >= config.minLeadFraction * mean else { return .reject }
        return trail >= config.minTrailFraction * mean ? .fire : .awaitTrail
    }

    private static func center(of turns: [Turn]) -> CGPoint {
        let xs = turns.map(\.point.x), ys = turns.map(\.point.y)
        return CGPoint(x: (xs.min()! + xs.max()!) / 2, y: (ys.min()! + ys.max()!) / 2)
    }

    // MARK: - 单轴折返追踪

    fileprivate struct Turn {
        let time: TimeInterval
        let point: CGPoint
        /// 本轴坐标。
        let value: CGFloat
        /// 进入这个折返的那一笔走了多远(从上一个折返 / 起步点算)。
        let lead: CGFloat
    }

    private struct AxisTracker {
        enum Axis { case x, y }
        let axis: Axis

        /// 0 = 方向未定(序列起点),±1 = 当前行进方向。
        private var direction: CGFloat = 0
        /// 当前方向上走到的极值点(方向未定时 = 起点)。
        private var extreme: (value: CGFloat, time: TimeInterval, point: CGPoint)?
        /// 方向未定阶段的反向极值(起步可能先往任一边走)。
        private var opposite: (value: CGFloat, time: TimeInterval, point: CGPoint)?
        /// 当前这一笔的起点(上一个折返 / 起步点),用来量每笔长度。
        private var strokeOrigin: CGFloat = 0
        private(set) var turns: [Turn] = []

        init(axis: Axis) { self.axis = axis }

        /// 最后一个折返之后,当前这一笔已经走了多远(末笔)。
        var currentStroke: CGFloat {
            guard let last = turns.last, let ext = extreme else { return 0 }
            return abs(ext.value - last.value)
        }

        mutating func dropOldestTurns(keeping count: Int) {
            if turns.count > count { turns.removeFirst(turns.count - count) }
        }

        mutating func reset() {
            direction = 0
            extreme = nil
            opposite = nil
            turns = []
        }

        mutating func feed(_ p: CGPoint, at t: TimeInterval, config: Config) {
            let v = axis == .x ? p.x : p.y
            guard let ext = extreme else {
                extreme = (v, t, p)
                opposite = (v, t, p)
                return
            }

            // 窗口外的旧折返出列;最后一次折返太久远 = 停下来了,整段作废
            turns.removeAll { t - $0.time > config.window }
            if let last = turns.last, t - last.time > config.maxStrokeDuration * 2 {
                turns.removeAll()
            }

            if direction == 0 {
                // 起步:取起点两侧的极值,任一侧拉开 ≥ minStroke 即定方向(起点不算折返)
                if v > ext.value { extreme = (v, t, p) }
                if let o = opposite, v < o.value { opposite = (v, t, p) }
                let hi = extreme!, lo = opposite!
                if hi.value - lo.value >= config.minStrokeLength {
                    // 后到的那一侧是当前方向;先到的那一侧是本笔起点
                    if hi.time >= lo.time {
                        direction = 1
                        extreme = hi
                        strokeOrigin = lo.value
                    } else {
                        direction = -1
                        extreme = lo
                        strokeOrigin = hi.value
                    }
                    opposite = nil
                }
                return
            }

            if (v - ext.value) * direction > 0 {
                extreme = (v, t, p) // 同向继续走:推进极值
                return
            }

            guard abs(v - ext.value) >= config.minStrokeLength else { return }
            // 反向退回够远 → 极值处确认为一次折返
            if let last = turns.last, ext.time - last.time > config.maxStrokeDuration {
                turns.removeAll() // 这一笔太慢:之前的序列不连续
            }
            turns.append(Turn(time: ext.time, point: ext.point, value: ext.value,
                              lead: abs(ext.value - strokeOrigin)))
            strokeOrigin = ext.value
            direction = -direction
            extreme = (v, t, p)
        }
    }
}
