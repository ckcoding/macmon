// MacMon — 自动处理（自动结束失控或导致卡顿的应用）
//
// 安全原则（缺一不可才会动手）：
//   1. 默认关闭，用户在设置里手动开启
//   2. 支持两种范围：
//        • 全部非系统应用（跳过系统进程、/System/Library 路径、MacMon 自己、当前前台应用及用户排除名单）
//        • 仅指定名单（只处理用户加入名单的应用）
//   3. 系统必须真的有麻烦（三条路线满足任一）：
//        • 常规 CPU 路线：整机 CPU ≥ 80% 且 该应用合计 CPU ≥ 阈值（默认 200% = 2 核），持续 ≥ 阈值时长（默认 3 分钟）
//        • 降频 / 卡顿减负路线（默认开启）：严重降频（限速 ≤ 50% 或调度限频）且整机忙 ≥ 75% / 负载过载，或极端高负载卡顿，
//          按有效算力动态下调阈值，针对占主要 CPU 或高内存（≥ 阈值且 Swap ≥ 50% / 有内存压力）的后台大户，持续 ≥ 60 秒
//        • 内存路线：内存压力「严重」（或「警告」且 Swap ≥ 75%）且 该应用合计内存 ≥ 阈值（默认 3GB），持续 ≥ 30 秒
//   4. 永不处理：系统进程、MacMon 自己、当前正在使用的（最前台）应用
//   5. 先请求正常退出（应用可以保存），5 秒后仍在才强制结束
//   6. 限速：10 分钟内最多自动结束 1 个
//   7. 事前 10 秒通知（可点「保留」取消，切回该应用也会取消）+ 写日志
import AppKit
import Darwin

enum AutoKillScope: String, CaseIterable, Identifiable {
    case allApps = "allApps"
    case allowlist = "allowlist"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .allApps: return "全部非系统应用"
        case .allowlist: return "仅指定名单"
        }
    }

    var summary: String {
        switch self {
        case .allApps: return "自动监控所有第三方/用户应用；自动跳过系统组件、前台应用与排除白名单"
        case .allowlist: return "只处理下方名单内的应用；名单外的应用永远只报警"
        }
    }
}

enum AK {
    static let on = "autoKillOn"
    static let scope = "autoKillScope"          // allApps | allowlist
    static let list = "autoKillList"            // 换行分隔的应用名（仅指定名单模式）
    static let exclude = "autoKillExclude"      // 换行分隔的应用名（全部应用模式的排除白名单）
    static let stallRelief = "autoKillStallRelief" // 是否启用降频/卡顿自适应减负
    static let stallSec = "autoKillStallSec"    // 卡顿减负持续秒数（默认 60）
    static let cpu = "autoKillCpu"              // %
    static let cpuSec = "autoKillCpuSec"        // 秒
    static let memGB = "autoKillMemGB"          // GB
    static let sysBusy = "autoKillSysBusy"      // 隐藏：整机 CPU 门槛（测试用）
    static let gapMin = "autoKillGapMin"        // 隐藏：两次自动结束最小间隔（分钟）

    /// 名单里加了也绝不处理的系统关键进程/组件
    static let neverKill: Set<String> = [
        "MacMon", "Finder", "访达", "Dock", "程序坞", "WindowServer", "loginwindow",
        "SystemUIServer", "kernel_task", "launchd", "ControlCenter", "控制中心",
        "NotificationCenter", "通知中心", "Spotlight", "聚焦", "coreaudiod",
        "System Settings", "系统设置", "AirPlayUIAgent", "UniversalControl",
        "WallpaperAgent", "TextInputMenuAgent",
    ]

    private static func splitNames(_ raw: String?) -> [String] {
        (raw ?? "").split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    static func names(_ d: UserDefaults = .standard) -> [String] { splitNames(d.string(forKey: list)) }

    static func setNames(_ n: [String], _ d: UserDefaults = .standard) {
        d.set(n.joined(separator: "\n"), forKey: list)
    }

    static func excludes(_ d: UserDefaults = .standard) -> [String] { splitNames(d.string(forKey: exclude)) }

    static func setExcludes(_ n: [String], _ d: UserDefaults = .standard) {
        d.set(n.joined(separator: "\n"), forKey: exclude)
    }

    /// 兼容旧版本配置：未显式设置 scope 时，若已有指定名单则保持 allowlist，否则默认 allApps
    static func currentScope(_ d: UserDefaults = .standard) -> AutoKillScope {
        if let raw = d.string(forKey: scope), let s = AutoKillScope(rawValue: raw) { return s }
        return names(d).isEmpty ? .allApps : .allowlist
    }
}

struct AutoKillConfig {
    var enabled = false
    var scope: AutoKillScope = .allApps
    var names: Set<String> = []
    var excludes: Set<String> = []
    var stallRelief = true
    var stallSec: Double = 60
    var cpuPct: Double = 200
    var cpuSec: Double = 180
    var memBytes: UInt64 = 3 << 30
    var sysBusy: Double = 80
    var memSec: Double = 30
    var gap: Double = 600

    static func load(_ d: UserDefaults = .standard) -> AutoKillConfig {
        func num(_ k: String, _ def: Double) -> Double {
            guard d.object(forKey: k) != nil else { return def }
            let x = d.double(forKey: k)
            return x >= 0 ? x : def
        }
        var c = AutoKillConfig()
        c.enabled = d.bool(forKey: AK.on)
        c.scope = AK.currentScope(d)
        c.names = Set(AK.names(d))
        c.excludes = Set(AK.excludes(d))
        c.stallRelief = d.object(forKey: AK.stallRelief) == nil ? true : d.bool(forKey: AK.stallRelief)
        c.stallSec = max(15, num(AK.stallSec, 60))
        c.cpuPct = max(50, num(AK.cpu, 200))
        c.cpuSec = max(10, num(AK.cpuSec, 180))
        c.memBytes = UInt64(max(0.5, num(AK.memGB, 3)) * 1_073_741_824)
        c.sysBusy = num(AK.sysBusy, 80)
        c.gap = max(60, num(AK.gapMin, 10) * 60)
        return c
    }

    /// 判断某应用是否属于允许自动处理的范围（不含前台/自身动态检查）
    func isEligible(_ a: AppUsage) -> Bool {
        guard !AK.neverKill.contains(a.name) else { return false }
        switch scope {
        case .allowlist:
            return names.contains(a.name)
        case .allApps:
            guard !excludes.contains(a.name) else { return false }
            // 只处理真正的用户 .app，避免误杀无界面的系统守护进程 / XPC / App 扩展
            guard let p = a.appPath else { return false }
            if p == Bundle.main.bundlePath { return false }
            if p.hasPrefix("/System/Library/") || p.hasPrefix("/Library/Apple/") || p.hasPrefix("/usr/") { return false }
            if p.contains(".xpc/") || p.contains(".appex/") { return false }
            return true
        }
    }
}

/// 只在采样队列（tickQ）上使用
final class AutoKiller {
    private var cpuSince: [String: Double] = [:]
    private var memSince: [String: Double] = [:]
    private var stallSince: [String: Double] = [:]
    private var misses: [String: Int] = [:]
    private var stallMisses: [String: Int] = [:]
    private var lastKill = -1e9
    private var dying: [String: Double] = [:]        // 刚下令结束的应用 → 时间（含 10 秒倒计时）
    private var exemptUntil: [String: Double] = [:]  // 用户点了「保留」/ 切到了前台 → 暂时豁免到此时刻

    /// 系统休眠唤醒后重置瞬态持续计时，避免跨休眠误杀
    func resetTransientState() {
        cpuSince.removeAll()
        memSince.removeAll()
        stallSince.removeAll()
        misses.removeAll()
        stallMisses.removeAll()
    }

    /// 本次不结束，并在 seconds 秒内不再考虑这个应用
    func exempt(_ name: String, for seconds: Double) {
        exemptUntil[name] = monoNow() + seconds
        dying[name] = nil
        cpuSince[name] = nil
        memSince[name] = nil
        stallSince[name] = nil
    }

    /// 倒计时结束（无论是否真的结束了）后清除“正在结束”标记
    func finished(_ name: String) { dying[name] = nil }

    /// 实际执行了自动结束后才计入限速冷却（用户点「保留」或切回前台不会浪费冷却名额）
    func recordKill() { lastKill = monoNow() }

    /// 返回本轮应自动结束的应用及原因（最多 1 个）；不满足条件返回 nil
    func decide(cfg: AutoKillConfig, apps: [AppUsage], cpu: CPUSnap?, mem: MemSnap?,
                thermal: ThermalSnap? = nil, load: (Double, Double, Double)? = nil,
                frontPid: pid_t, frontPath: String?) -> (AppUsage, String)? {
        guard cfg.enabled else { resetTransientState(); return nil }
        if cfg.scope == .allowlist && cfg.names.isEmpty { resetTransientState(); return nil }

        let now = monoNow()
        let busy = cpu.map { 100 - $0.idle } ?? 0
        let swapRatio: Double = {
            guard let m = mem, m.swapTotal > 0 else { return 0 }
            return Double(m.swapUsed) / Double(m.swapTotal)
        }()
        let memTrouble: Bool = {
            guard let m = mem else { return false }
            if m.pressure == .critical { return true }
            if m.pressure == .warning, swapRatio >= 0.75 { return true }
            return false
        }()

        // 降频 / 过载卡顿判定
        let cores = Double(max(1, ProcessInfo.processInfo.activeProcessorCount))
        let speedLimit = thermal?.speedLimit ?? 100
        let schedLimit = thermal?.schedulerLimit ?? 100
        let minLimit = min(speedLimit, schedLimit)
        let severeThrottle = (thermal?.isThrottling == true)
            && (minLimit <= 50 || schedLimit < 100 || thermal?.thermalState == .serious || thermal?.thermalState == .critical)
        let load1 = load?.0 ?? 0
        let loadHigh = load1 >= cores * 2.0
        let extremeOverload = busy >= 90 && load1 >= cores * 2.5
        let systemStalled = cfg.stallRelief && ((severeThrottle && (busy >= 75 || loadHigh)) || extremeOverload)
        // 降频时按有效算力折算 CPU 门槛（如 200% × 24% = 48%，最低不低于 35%）；非降频极端过载按 75%（最低 100%）
        let stallCpuThreshold: Double = severeThrottle
            ? max(35.0, min(cfg.cpuPct, cfg.cpuPct * Double(minLimit) / 100.0))
            : max(100.0, cfg.cpuPct * 0.75)

        let me = getpid()
        let isFront: (AppUsage) -> Bool = { a in
            a.pids.contains(frontPid) || (frontPath != nil && a.appPath == frontPath)
        }

        let eligible = apps.filter { cfg.isEligible($0) && !$0.pids.contains(me) }
        let present = Set(eligible.map { $0.name })
        // 已退出 / 移出范围的应用：清掉计时，防止旧计时让新启动的同名应用被“秒杀”
        cpuSince = cpuSince.filter { present.contains($0.key) }
        memSince = memSince.filter { present.contains($0.key) }
        stallSince = stallSince.filter { present.contains($0.key) }
        misses = misses.filter { present.contains($0.key) }
        stallMisses = stallMisses.filter { present.contains($0.key) }

        dying = dying.filter { now - $0.value < 40 }   // 10 秒倒计时 + 5 秒强制 + 余量
        exemptUntil = exemptUntil.filter { $0.value > now }

        let totalEligibleCpu = eligible.reduce(0.0) { $0 + $1.pct }
        let topNonFrontCpu = eligible.first(where: { !isFront($0) })?.pct ?? 0

        var cpuPick: (AppUsage, String)? = nil
        var stallCpuPick: (AppUsage, String)? = nil
        var stallMemCandidates: [(AppUsage, String)] = []
        var memCandidates: [(AppUsage, String)] = []

        for a in eligible {
            // 正在被结束（倒计时 / 等待强制）或用户刚选择保留的，不重新计时
            if dying[a.name] != nil || exemptUntil[a.name] != nil {
                cpuSince[a.name] = nil
                memSince[a.name] = nil
                stallSince[a.name] = nil
                continue
            }

            // —— 1) 常规 CPU 路线（允许偶尔 1 次采样掉下去，避免抖动清零）——
            let cpuHot = busy >= cfg.sysBusy && a.pct >= cfg.cpuPct
            if cpuHot {
                misses[a.name] = 0
                if cpuSince[a.name] == nil { cpuSince[a.name] = now }
            } else {
                let m = (misses[a.name] ?? 0) + 1
                misses[a.name] = m
                if m >= 2 { cpuSince[a.name] = nil }
            }

            // —— 2) 常规内存路线 ——
            if memTrouble && a.mem >= cfg.memBytes {
                if memSince[a.name] == nil { memSince[a.name] = now }
            } else {
                memSince[a.name] = nil
            }

            // —— 3) 降频 / 卡顿减负路线（专治严重降频或负载过载时单应用达不到 200% 的盲区）——
            let dominantCpu = a.pct >= stallCpuThreshold
                && (a.pct >= max(35.0, totalEligibleCpu * 0.35) || (topNonFrontCpu > 0 && a.pct >= topNonFrontCpu * 0.9))
            let stallCpuHot = systemStalled && dominantCpu
            let stallMemHot = systemStalled
                && ((mem?.pressure ?? .normal) != .normal || swapRatio >= 0.50)
                && a.mem >= cfg.memBytes
            let stallHot = stallCpuHot || stallMemHot
            if stallHot {
                stallMisses[a.name] = 0
                if stallSince[a.name] == nil { stallSince[a.name] = now }
            } else {
                let m = (stallMisses[a.name] ?? 0) + 1
                stallMisses[a.name] = m
                if m >= 2 { stallSince[a.name] = nil }
            }

            // —— 永不处理：前台应用 ——
            if isFront(a) { continue }

            // 动手那一刻必须“此刻”仍然满足条件（容错只用于计时不被抖动清零，不用于触发）
            if cpuPick == nil, cpuHot, let s = cpuSince[a.name], now - s >= cfg.cpuSec {
                let r = String(format: "合计 CPU %.0f%%（≈%.1f 个核）已持续 %d 秒，整机 CPU %.0f%%",
                               a.pct, a.pct / 100, Int(now - s), busy)
                cpuPick = (a, r)
            }
            if let s = memSince[a.name], now - s >= cfg.memSec, let m = mem {
                let r = "占用内存 \(bytes(a.mem))，系统内存压力「\(m.pressure == .critical ? "严重" : "警告")」、Swap \(bytes(m.swapUsed))"
                memCandidates.append((a, r))
            }
            if stallHot, let s = stallSince[a.name], now - s >= cfg.stallSec {
                var stateParts: [String] = [String(format: "整机 CPU %.0f%%", busy)]
                if severeThrottle {
                    if schedLimit < 100 {
                        stateParts.append("限速 \(speedLimit)%/调度 \(schedLimit)%")
                    } else {
                        stateParts.append("降频限速 \(speedLimit)%")
                    }
                }
                if loadHigh { stateParts.append(String(format: "负载 %.1f", load1)) }
                let dur = Int(now - s)
                if stallCpuHot {
                    if stallCpuPick == nil {
                        let r = String(format: "卡顿减负（%@）：该应用占主要 CPU %.0f%%（内存 %@）已持续 %d 秒",
                                       stateParts.joined(separator: "、"), a.pct, bytes(a.mem), dur)
                        stallCpuPick = (a, r)
                    }
                } else {
                    let swapStr = mem.map { "\(bytes($0.swapUsed))/\(Int((swapRatio * 100).rounded()))%" } ?? ""
                    let r = String(format: "卡顿减负（%@）：Swap 已用 %@，该应用占用内存 %@（CPU %.0f%%）已持续 %d 秒",
                                   stateParts.joined(separator: "、"), swapStr, bytes(a.mem), a.pct, dur)
                    stallMemCandidates.append((a, r))
                }
            }
        }

        // 优先级：常规 CPU（最高 CPU）> 常规内存（最大内存）> 卡顿减负 CPU（最高 CPU）> 卡顿减负内存（最大内存）
        let memPick = memCandidates.max { $0.0.mem < $1.0.mem }
        let stallMemPick = stallMemCandidates.max { $0.0.mem < $1.0.mem }
        guard let p = cpuPick ?? memPick ?? stallCpuPick ?? stallMemPick else { return nil }
        guard dying.isEmpty else { return nil }              // 同一时间只进行一个倒计时
        guard now - lastKill >= cfg.gap else { return nil }  // 限速
        cpuSince[p.0.name] = nil
        memSince[p.0.name] = nil
        stallSince[p.0.name] = nil
        dying[p.0.name] = now
        return p
    }
}

/// 结束一组进程：GUI 应用先走正常“退出”（等同 ⌘Q，可保存），其余发 SIGTERM；grace 秒后仍在就 SIGKILL。
/// completion 在主线程回调：forced = 被强制结束的进程数，denied = 全部无权限。
func terminatePids(_ pids: [pid_t], grace: Double = 5, completion: @escaping (_ forced: Int, _ denied: Bool) -> Void) {
    let me = getpid()
    let targets = pids.filter { $0 > 1 && $0 != me }
    DispatchQueue.main.async {
        guard !targets.isEmpty else { completion(0, false); return }
        var asked = false
        for p in targets {
            if let ra = NSRunningApplication(processIdentifier: p), ra.activationPolicy != .prohibited {
                asked = ra.terminate() || asked
            }
        }
        if !asked {
            var denied = 0
            for p in targets where kill(p, SIGTERM) != 0 && errno == EPERM { denied += 1 }
            if denied == targets.count { completion(0, true); return }
        }
        DispatchQueue.global(qos: .utility).async {
            let deadline = monoNow() + grace
            var alive = targets.filter { kill($0, 0) == 0 }
            while !alive.isEmpty && monoNow() < deadline {
                usleep(250_000)
                alive = alive.filter { kill($0, 0) == 0 }
            }
            var forced = 0
            var denied = 0
            for p in alive {
                if kill(p, SIGKILL) == 0 {
                    forced += 1
                } else if errno == EPERM {
                    denied += 1
                }
            }
            let allDenied = !alive.isEmpty && denied == alive.count && forced == 0
            DispatchQueue.main.async { completion(forced, allDenied) }
        }
    }
}

func terminateApp(_ a: AppUsage, completion: @escaping (_ forced: Int) -> Void) {
    terminatePids(a.pids) { forced, _ in completion(forced) }
}
