// MacMon — 风扇平滑曲线（纯逻辑，不触碰硬件）
//
// 瞬时温度 → TempFilter 滤掉尖峰 → fanCurve 算出目标转速 → FanRamp 循序渐进地靠过去。
// 全部按真实经过的时间计算，与采样间隔无关。
import Foundation

/// 平滑 S 形曲线：lo°C 及以下为 from%，hi°C 及以上为 to%，中间连续过渡、两端缓入缓出，没有台阶
func fanCurve(_ temp: Double, lo: Double, hi: Double, from: Double, to: Double) -> Double {
    let x = min(1, max(0, (temp - lo) / (hi - lo)))
    return from + (to - from) * x * x * (3 - 2 * x)
}

/// 温度低通滤波：芯片温度一秒内就能跳十几度，直接拿来算转速会忽大忽小。升温跟得快、降温跟得慢
struct TempFilter {
    static let riseTau = 8.0        // 秒
    static let fallTau = 20.0
    static let staleAfter = 15.0    // 间隔过久（休眠、暂停）则丢弃旧值

    private(set) var value: Double? = nil
    private var lastAt: Double = 0

    mutating func update(_ raw: Double, now: Double) -> Double {
        guard let v = value, now - lastAt <= Self.staleAfter else {
            value = raw
            lastAt = now
            return raw
        }
        let tau = raw > v ? Self.riseTau : Self.fallTau
        let next = v + (raw - v) * (1 - exp(-max(0, now - lastAt) / tau))
        value = next
        lastAt = now
        return next
    }
}

/// 转速渐变：离目标越远走得越快，越近越慢；差距很小时保持不动，避免来回微调
struct FanRamp {
    enum Pace {
        case smooth     // 日常：最快 2%/秒
        case urgent     // 正在降频或温度很高：6%/秒
        case instant    // 用户选了全速，或系统过热告急：立即到位
    }

    static let deadband = 3.0       // %
    static let reverseBand = 8.0    // % 由加速转减速（或反过来）需要更大的差距，避免来回起伏
    static let maxStep = 6.0        // 单次最多按 6 秒计，间隔异常时也不会突跳

    private(set) var level: Double  // 0–100，对应硬件 [最低转速, 最高转速]
    private var lastAt: Double
    private var moving = true
    private var rising: Bool? = nil // 上一次的变速方向

    init(level: Double, now: Double) {
        self.level = min(100, max(0, level))
        self.lastAt = now
    }

    mutating func step(toward target: Double, pace: Pace, now: Double) {
        let dt = min(Self.maxStep, max(0, now - lastAt))
        lastAt = now
        let goal = min(100, max(0, target))
        let gap = goal - level
        // 0 和 100 是端点，必须走到；紧急加速不等待；其余目标差距在死区内就不动
        if goal > 0 && goal < 100 && !(gap > 0 && pace != .smooth) {
            let reversing = rising != nil && rising != (gap > 0)
            if abs(gap) < (reversing ? Self.reverseBand : (moving ? 0 : Self.deadband)) {
                moving = false
                return
            }
        }
        if gap != 0 { rising = gap > 0 }

        let rate: Double
        if gap > 0 {
            switch pace {
            case .instant: rate = .infinity
            case .urgent: rate = 6
            case .smooth: rate = min(2, max(0.7, gap * 0.08))
            }
        } else {
            rate = min(2, max(0.7, -gap * 0.04))   // 减速始终平缓
        }
        if rate.isInfinite || abs(gap) <= rate * dt {
            level = goal
            moving = false
        } else {
            level += (gap > 0 ? rate : -rate) * dt
            moving = true
        }
    }
}
