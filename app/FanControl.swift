// MacMon — 风扇自动控制（保持温度 / 降频启动，速率自动 / 全速拉满）
//
// 安全原则：
//   1. 默认关闭，用户按需开启；首次写入风扇需要一次性管理员授权安装极简 setuid 助手 macmon-fan。
//   2. 助手只操作风扇 SMC 键并严格钳位到硬件 [minRPM, maxRPM]，不触碰任何其他 SMC 键。
//   3. 退出应用、系统休眠、暂停监控或关闭风扇控制时，立即恢复系统自动控制。
//   4. 温度滤波 + 平滑曲线 + 转速渐变（见 FanCurve.swift）+ 回落温差（防频繁启停），避免忽大忽小。
import Foundation
import Darwin
import IOKit
import IOKit.pwr_mgt

// MARK: - 配置键与枚举

enum FC {
    static let enabled = "fanControlEnabled"
    static let trigger = "fanTriggerMode"           // temperature | throttle | both
    static let speed = "fanSpeedMode"               // auto | max
    static let targetTemp = "fanTargetTemp"         // °C
    static let hysteresis = "fanHysteresis"         // °C
    static let minSpeedPct = "fanMinSpeedPct"       // %
    static let cooldownSec = "fanThrottleCooldown"  // 秒
}

#if arch(x86_64)
@_silgen_name("csr_check")
private func _csr_check(_ mask: UInt32) -> Int32

/// 是否允许加载未签名内核扩展（SIP 已关闭或 `csrutil enable --without kext`）
func isSIPKextAllowed() -> Bool {
    _csr_check(1 << 0) == 0
}
#else
func isSIPKextAllowed() -> Bool { false }
#endif

enum PL {
    static let enabled = "perfLockEnabled"
    static let mode = "perfLockMode"                 // precool | max
    static let preventSleep = "perfLockPreventSleep"
    static let disableLowPower = "perfLockDisableLowPower"
    // 硬件级 MSR 锁频（需 SIP 关闭 + VoltageShift 驱动）
    static let msrEnabled = "perfLockMSREnabled"
    static let msrDisableBDProchot = "perfLockDisableBDProchot"
    static let msrPowerLock = "perfLockPowerLock"
    static let msrPL1 = "perfLockPL1"
    static let msrPL2 = "perfLockPL2"
    static let msrKeepTurbo = "perfLockKeepTurbo"
    static let msrSafePause = "perfLockSafePause"
    static let msrSafeTemp = "perfLockSafeTemp"
}

enum PerfLockMode: String, CaseIterable, Identifiable {
    case passive = "passive"
    case precool = "precool"
    case max = "max"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .passive: return "不强行控扇"
        case .precool: return "智能预冷"
        case .max: return "全速锁扇"
        }
    }

    var summary: String {
        switch self {
        case .passive: return "不强行拉高风扇（交给系统或普通温控），仅通过硬件 MSR 与电源策略阻止高温降频；空闲照常省电"
        case .precool: return "提前介入散热（45°C 起沿平滑曲线提速、75°C 拉满），兼顾防降频与压温"
        case .max: return "风扇全程 100% 满速运行，适合长时间极限满载"
        }
    }
}

struct PerfLockConfig: Equatable {
    var enabled: Bool = false
    var mode: PerfLockMode = .passive
    var preventSleep: Bool = true
    var disableLowPower: Bool = true
    // 硬件级 MSR 防降频
    var msrEnabled: Bool = false
    var msrDisableBDProchot: Bool = true
    var msrPowerLock: Bool = true
    var msrPL1: Int = 28
    var msrPL2: Int = 45
    var msrKeepTurbo: Bool = true
    var msrSafePause: Bool = false
    var msrSafeTemp: Double = 95

    static func load(_ d: UserDefaults = .standard) -> PerfLockConfig {
        func num(_ k: String, _ def: Double) -> Double {
            guard d.object(forKey: k) != nil else { return def }
            let x = d.double(forKey: k)
            return x > 0 ? x : def
        }
        var c = PerfLockConfig()
        c.enabled = d.bool(forKey: PL.enabled)
        if let raw = d.string(forKey: PL.mode), let m = PerfLockMode(rawValue: raw) { c.mode = m }
        c.preventSleep = d.object(forKey: PL.preventSleep) == nil ? true : d.bool(forKey: PL.preventSleep)
        c.disableLowPower = d.object(forKey: PL.disableLowPower) == nil ? true : d.bool(forKey: PL.disableLowPower)
        c.msrEnabled = d.bool(forKey: PL.msrEnabled)
        c.msrDisableBDProchot = d.object(forKey: PL.msrDisableBDProchot) == nil ? true : d.bool(forKey: PL.msrDisableBDProchot)
        c.msrPowerLock = d.object(forKey: PL.msrPowerLock) == nil ? true : d.bool(forKey: PL.msrPowerLock)
        c.msrPL1 = Int(min(80, max(15, num(PL.msrPL1, 28))))
        c.msrPL2 = Int(min(120, max(Double(c.msrPL1), num(PL.msrPL2, 45))))
        c.msrKeepTurbo = d.object(forKey: PL.msrKeepTurbo) == nil ? true : d.bool(forKey: PL.msrKeepTurbo)
        c.msrSafePause = d.bool(forKey: PL.msrSafePause)
        c.msrSafeTemp = min(98, max(85, num(PL.msrSafeTemp, 95)))
        return c
    }
}

enum FanTriggerMode: String, CaseIterable, Identifiable {
    case temperature = "temperature"
    case throttle = "throttle"
    case both = "both"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .temperature: return "保持温度"
        case .throttle: return "降频启动"
        case .both: return "温控 + 防降频"
        }
    }

    var summary: String {
        switch self {
        case .temperature: return "CPU 超过目标温度时启动风扇，努力将温度压在目标线附近"
        case .throttle: return "检测到系统过热降频时立即启动风扇，恢复并冷却后交回系统"
        case .both: return "超过目标温度或发生降频，满足任一条件即启动风扇"
        }
    }
}

enum FanSpeedMode: String, CaseIterable, Identifiable {
    case auto = "auto"
    case max = "max"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "速率自动"
        case .max: return "拉满全速"
        }
    }

    var summary: String {
        switch self {
        case .auto: return "按温度沿平滑曲线循序渐进地加减速，兼顾散热与噪音"
        case .max: return "触发后直接全速 100% 散热，尽快把温度压下来"
        }
    }
}

struct FanConfig: Equatable {
    var enabled: Bool = false
    var trigger: FanTriggerMode = .both
    var speed: FanSpeedMode = .auto
    var targetTemp: Double = 70
    var hysteresis: Double = 5
    var minSpeedPct: Double = 35
    var cooldownSec: Double = 20

    static func load(_ d: UserDefaults = .standard) -> FanConfig {
        func num(_ k: String, _ def: Double) -> Double {
            guard d.object(forKey: k) != nil else { return def }
            let x = d.double(forKey: k)
            return x > 0 ? x : def
        }
        var c = FanConfig()
        c.enabled = d.bool(forKey: FC.enabled)
        if let raw = d.string(forKey: FC.trigger), let t = FanTriggerMode(rawValue: raw) { c.trigger = t }
        if let raw = d.string(forKey: FC.speed), let s = FanSpeedMode(rawValue: raw) { c.speed = s }
        c.targetTemp = min(95, max(45, num(FC.targetTemp, 70)))
        c.hysteresis = min(15, max(2, num(FC.hysteresis, 5)))
        c.minSpeedPct = min(80, max(15, num(FC.minSpeedPct, 35)))
        c.cooldownSec = min(120, max(5, num(FC.cooldownSec, 20)))
        return c
    }
}

// MARK: - 助手管理（安装 / 校验 / 调用 / 卸载）

enum FanHelper {
    static let installDir = "/Library/Application Support/MacMon"
    static let installedPath = installDir + "/macmon-fan"
    static let vsBinPath = installDir + "/voltageshift"
    static let vsKextPath = installDir + "/VoltageShift.kext"

    static var bundledPath: String? {
        let p = Bundle.main.bundlePath + "/Contents/Helpers/macmon-fan"
        return FileManager.default.isExecutableFile(atPath: p) ? p : nil
    }

    /// 检查助手是否已安装且具备 root setuid 权限
    static func isAuthorized() -> Bool {
        var st = stat()
        guard stat(installedPath, &st) == 0 else { return false }
        let isRoot = st.st_uid == 0
        let hasSetuid = (st.st_mode & S_ISUID) != 0
        let isExec = (st.st_mode & S_IXOTH) != 0
        return isRoot && hasSetuid && isExec
    }

    /// 弹窗请求一次管理员密码，把打包在 App 内的 macmon-fan 安装为 setuid-root 助手
    static func authorize(completion: @escaping (Bool, String) -> Void) {
        guard let src = bundledPath else {
            DispatchQueue.main.async { completion(false, "未找到内置助手程序，请重新运行 ./build.sh 编译") }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let cmd = "mkdir -p '\(installDir)' && cp '\(shellEscape(src))' '\(installedPath)' && chown root:wheel '\(installedPath)' && chmod 4755 '\(installedPath)'"
            let script = "do shell script \"\(esc(cmd))\" with administrator privileges"
            let rc = sh("/usr/bin/osascript", ["-e", script], timeout: 60)
            let ok = rc == 0 && isAuthorized()
            let msg = ok ? "风扇控制已授权" : (rc == -2 ? "授权超时" : "已取消或授权失败")
            DispatchQueue.main.async { completion(ok, msg) }
        }
    }

    /// 先恢复自动，再移除特权助手
    static func revoke(completion: @escaping (Bool, String) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            _ = setAuto()
            let cmd = "rm -f '\(installedPath)'"
            let script = "do shell script \"\(esc(cmd))\" with administrator privileges"
            let rc = sh("/usr/bin/osascript", ["-e", script], timeout: 60)
            let ok = rc == 0 && !FileManager.default.fileExists(atPath: installedPath)
            let msg = ok ? "已撤销风扇控制授权" : "取消或移除失败"
            DispatchQueue.main.async { completion(ok, msg) }
        }
    }

    static func helperVersion() -> String? {
        guard isAuthorized() else { return nil }
        let res = shCapture(installedPath, ["version"], timeout: 2)
        return res.code == 0 && !res.output.isEmpty ? res.output : nil
    }

    @discardableResult
    static func setAuto() -> Bool {
        guard isAuthorized() else { return false }
        return sh(installedPath, ["auto"], timeout: 3) == 0
    }

    @discardableResult
    static func setMax() -> Bool {
        guard isAuthorized() else { return false }
        return sh(installedPath, ["max"], timeout: 3) == 0
    }

    static func setPctDetailed(_ pct: Int) -> (ok: Bool, code: Int32, detail: String) {
        guard isAuthorized() else { return (false, -1, "未授权 macmon-fan") }
        let clamped = min(100, max(0, pct))
        let args = clamped >= 100 ? ["max"] : ["pct", "\(clamped)"]
        let res = shCapture(installedPath, args, timeout: 3)
        return (res.code == 0, res.code, res.output)
    }

    @discardableResult
    static func setPct(_ pct: Int) -> Bool {
        setPctDetailed(pct).ok
    }

    @discardableResult
    static func setLowPowerMode(_ on: Bool) -> Bool {
        guard isAuthorized() else { return false }
        return sh(installedPath, ["lowpower", on ? "1" : "0"], timeout: 3) == 0
    }

    // MARK: - 硬件级 MSR 驱动（仅 Intel · VoltageShift）

    #if arch(x86_64)
    static func isMSRDriverInstalled() -> Bool {
        var st1 = stat(), st2 = stat()
        guard lstat(vsBinPath, &st1) == 0, lstat(vsKextPath, &st2) == 0 else { return false }
        let ok1 = st1.st_uid == 0 && (st1.st_mode & (S_IWGRP | S_IWOTH)) == 0 && (st1.st_mode & S_IXUSR) != 0
        let ok2 = st2.st_uid == 0 && (st2.st_mode & (S_IWGRP | S_IWOTH)) == 0
        return ok1 && ok2
    }

    /// 通过 IOKit 零开销检测 VoltageShift.kext 是否已在内核中加载
    static func isMSRKextLoaded() -> Bool {
        let port: mach_port_t
        if #available(macOS 12.0, *) {
            port = kIOMainPortDefault
        } else {
            port = 0
        }
        let svc = IOServiceGetMatchingService(port, IOServiceMatching("VoltageShiftAnVMSR"))
        if svc != IO_OBJECT_NULL {
            IOObjectRelease(svc)
            return true
        }
        return false
    }

    /// 从用户选择的目录（包含 voltageshift 与 VoltageShift.kext）安装到 root 受信任目录
    static func installMSRDriver(fromDir dir: String, completion: @escaping (Bool, String) -> Void) {
        let srcBin = (dir as NSString).appendingPathComponent("voltageshift")
        let srcKext = (dir as NSString).appendingPathComponent("VoltageShift.kext")
        guard FileManager.default.fileExists(atPath: srcBin),
              FileManager.default.fileExists(atPath: srcKext) else {
            DispatchQueue.main.async {
                completion(false, "所选目录中未同时找到 voltageshift 和 VoltageShift.kext")
            }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let cmd = """
            mkdir -p '\(installDir)' && \
            rm -rf '\(vsBinPath)' '\(vsKextPath)' && \
            cp '\(shellEscape(srcBin))' '\(vsBinPath)' && \
            cp -R '\(shellEscape(srcKext))' '\(vsKextPath)' && \
            chown -R root:wheel '\(vsBinPath)' '\(vsKextPath)' && \
            chmod 755 '\(vsBinPath)' && \
            chmod -R go-w '\(vsKextPath)'
            """
            let script = "do shell script \"\(esc(cmd))\" with administrator privileges"
            let rc = sh("/usr/bin/osascript", ["-e", script], timeout: 60)
            let ok = rc == 0 && isMSRDriverInstalled()
            let msg = ok ? "MSR 硬件锁频驱动已安装" : (rc == -2 ? "安装超时" : "已取消或安装失败")
            DispatchQueue.main.async { completion(ok, msg) }
        }
    }

    static func removeMSRDriver(completion: @escaping (Bool, String) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            _ = restoreMSR()
            let cmd = "rm -rf '\(vsBinPath)' '\(vsKextPath)'"
            let script = "do shell script \"\(esc(cmd))\" with administrator privileges"
            let rc = sh("/usr/bin/osascript", ["-e", script], timeout: 60)
            let ok = rc == 0 && !isMSRDriverInstalled()
            let msg = ok ? "已移除 MSR 硬件驱动" : "取消或移除失败"
            DispatchQueue.main.async { completion(ok, msg) }
        }
    }

    @discardableResult
    static func applyMSRLock(disableBDProchot: Bool, pl1: Int, pl2: Int, keepTurbo: Bool) -> (ok: Bool, code: Int32, detail: String) {
        guard isAuthorized(), isMSRDriverInstalled() else {
            return (false, -1, "未授权 macmon-fan 或未安装 VoltageShift 驱动")
        }
        let res = shCapture(installedPath, [
            "msr-lock",
            disableBDProchot ? "1" : "0",
            "\(pl1)",
            "\(pl2)",
            keepTurbo ? "1" : "0",
        ], timeout: 15)
        return (res.code == 0, res.code, res.output)
    }

    @discardableResult
    static func restoreMSR() -> Bool {
        guard isAuthorized(), isMSRDriverInstalled(), isMSRKextLoaded() else { return false }
        return sh(installedPath, ["msr-restore"], timeout: 5) == 0
    }
    #else
    static func isMSRDriverInstalled() -> Bool { false }
    static func isMSRKextLoaded() -> Bool { false }
    static func installMSRDriver(fromDir dir: String, completion: @escaping (Bool, String) -> Void) {
        DispatchQueue.main.async { completion(false, "Apple Silicon 无需安装 Intel MSR 驱动") }
    }
    static func removeMSRDriver(completion: @escaping (Bool, String) -> Void) {
        DispatchQueue.main.async { completion(false, "Apple Silicon 无 Intel MSR 驱动") }
    }
    @discardableResult
    static func applyMSRLock(disableBDProchot: Bool, pl1: Int, pl2: Int, keepTurbo: Bool) -> (ok: Bool, code: Int32, detail: String) {
        (false, 11, "Apple Silicon 不支持 Intel MSR")
    }
    @discardableResult
    static func restoreMSR() -> Bool { false }
    #endif

    private static func shellEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "'", with: "'\\''")
    }
}

// MARK: - 控制状态（供 UI 展示）

struct FanControlStatus: Equatable {
    var enabled: Bool = false
    var authorized: Bool = false
    var active: Bool = false        // 当前是否正在由 MacMon 接管转速
    var perfLocked: Bool = false    // 当前是否处于性能锁频（防降频）模式
    var msrActive: Bool = false     // 当前是否正在执行硬件级 MSR 锁频
    var msrSafePaused: Bool = false // 因触及安全温度红线而暂时退让功耗墙
    var sleepPrevented: Bool = false
    var targetPct: Int? = nil       // nil = 系统自动
    var reason: String = "系统自动"
}

// MARK: - 自动风扇控制器 + 性能锁频（只在 tickQ 串行队列中使用）

final class FanController {
    private var tempActive = false
    private var tempFilter = TempFilter()
    private var ramp: FanRamp? = nil               // nil = 未接管转速
    private var lastThrottleAt: Double = -1e9
    private var lastAppliedPct: Int? = nil
    private var testUntil: Double = -1e9
    private var failCount = 0
    private var backoffUntil: Double = -1e9
    private var sleepAssertionID: IOPMAssertionID = 0
    private var lowPowerDisabledByUs = false
    private var lastLowPowerAttempt: Double = -1e9
    private var wasPerfLocked = false
    private var msrApplied = false
    private var msrThermalPaused = false
    private var lastMSRApply: Double = -1e9
    private var msrFailCount = 0
    private var msrBackoffUntil: Double = -1e9
    private var msrStopped = false
    private var lastMSREnabled = false
    private var lastLoggedSpeedLimit = 100
    private var lastLoggedSchedLimit = 100
    private var lastStatus = FanControlStatus()

    private func setSleepPrevent(_ on: Bool) {
        if on {
            guard sleepAssertionID == 0 else { return }
            var id: IOPMAssertionID = 0
            let res = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "MacMon 性能锁频防降频" as CFString,
                &id
            )
            if res == kIOReturnSuccess { sleepAssertionID = id }
        } else if sleepAssertionID != 0 {
            IOPMAssertionRelease(sleepAssertionID)
            sleepAssertionID = 0
        }
    }

    private func restoreLowPowerIfNeeded() -> Bool {
        guard lowPowerDisabledByUs else { return false }
        lowPowerDisabledByUs = false
        return FanHelper.setLowPowerMode(true)
    }

    /// 手动测试：全速运行 seconds 秒，期间不被自动逻辑覆盖，到期自动交回
    func startTestMax(seconds: Double = 6, log: (String) -> Void) -> Bool {
        guard FanHelper.isAuthorized() else { return false }
        failCount = 0
        backoffUntil = -1e9
        testUntil = monoNow() + seconds
        lastAppliedPct = 100                       // ramp 保持不变，测试结束后直接回到原转速
        let ok = FanHelper.setMax()
        if ok { log("🌀 开始测试风扇全速（\(Int(seconds)) 秒后自动恢复）") }
        return ok
    }

    /// 每轮采样调用一次，返回最新控制状态
    func evaluate(cfg: FanConfig, perf: PerfLockConfig = PerfLockConfig(), thermal: ThermalSnap, paused: Bool, log: (String) -> Void) -> FanControlStatus {
        let auth = FanHelper.isAuthorized()
        let lockActive = perf.enabled && !paused
        var st = FanControlStatus(enabled: cfg.enabled, authorized: auth, perfLocked: lockActive)

        // —— 性能锁频的软件保护（防空闲休眠 + 自动关闭低电量模式），无风扇机型同样生效 ——
        setSleepPrevent(lockActive && perf.preventSleep)
        st.sleepPrevented = sleepAssertionID != 0
        let now = monoNow()
        // 记录明显降频/恢复事件（分别追踪 speedLimit 与 schedulerLimit，防止只降调度时不记日志）
        let speedChanged = (thermal.speedLimit < 100 && lastLoggedSpeedLimit == 100)
            || (thermal.speedLimit == 100 && lastLoggedSpeedLimit < 100)
            || (thermal.speedLimit < 100 && abs(thermal.speedLimit - lastLoggedSpeedLimit) >= 15)
        let schedChanged = (thermal.schedulerLimit < 100 && lastLoggedSchedLimit == 100)
            || (thermal.schedulerLimit == 100 && lastLoggedSchedLimit < 100)
            || (thermal.schedulerLimit < 100 && abs(thermal.schedulerLimit - lastLoggedSchedLimit) >= 15)
        if speedChanged || schedChanged {
            let tempStr = thermal.cpuTemp.map { String(format: "%.1f°C", $0) } ?? "N/A"
            let fanStr = thermal.fans.isEmpty
                ? "无风扇"
                : thermal.fans.map { String(format: "F%d=%.0frpm", $0.index, $0.currentRPM) }.joined(separator: ",")
            log("📉 降频状态变化: speed=\(thermal.speedLimit)% sched=\(thermal.schedulerLimit)% thermal=\(thermal.thermalState.rawValue) temp=\(tempStr) fans=[\(fanStr)]")
            lastLoggedSpeedLimit = thermal.speedLimit
            lastLoggedSchedLimit = thermal.schedulerLimit
        }
        if lockActive {
            if !wasPerfLocked {
                wasPerfLocked = true
                log("⚡️ 性能锁频已开启（\(perf.mode.title)\(perf.msrEnabled ? " + 硬件 MSR" : "")）")
            }
            if perf.disableLowPower && thermal.lowPowerMode && auth && now - lastLowPowerAttempt > 15 {
                lastLowPowerAttempt = now
                if FanHelper.setLowPowerMode(false) {
                    lowPowerDisabledByUs = true
                    log("⚡️ 检测到低电量模式正在限频，已自动关闭低电量模式")
                }
            }

            #if arch(x86_64)
            // —— 硬件级 MSR 防降频（仅 Intel：BD PROCHOT + PL1/PL2 + Turbo；可选超温红线退让）——
            // 用户重新打开 MSR 开关时，重置熔断与退避状态允许重试
            if perf.msrEnabled && !lastMSREnabled {
                msrStopped = false
                msrFailCount = 0
                msrBackoffUntil = -1e9
            }
            lastMSREnabled = perf.msrEnabled

            if perf.msrEnabled && auth && isSIPKextAllowed() && FanHelper.isMSRDriverInstalled() {
                if perf.msrSafePause, let temp = thermal.cpuTemp {
                    if temp >= perf.msrSafeTemp {
                        if !msrThermalPaused {
                            msrThermalPaused = true
                            log(String(format: "🌡 CPU 触及安全红线 %.0f°C，暂停功耗墙覆写并全速散热", temp))
                        }
                    } else if msrThermalPaused && temp <= perf.msrSafeTemp - 7 {
                        msrThermalPaused = false
                        log(String(format: "🌡 CPU 已回落至 %.0f°C，恢复硬件 MSR 防降频", temp))
                    }
                } else {
                    msrThermalPaused = false
                }
                st.msrSafePaused = msrThermalPaused

                // 若此前因 kext 未加载/连续失败而自动熔断，只有检测到 kext 重新加载才自动恢复，避免打死系统
                if msrStopped && FanHelper.isMSRKextLoaded() {
                    msrStopped = false
                    msrFailCount = 0
                    msrBackoffUntil = -1e9
                    log("🔓 检测到 VoltageShift.kext 已加载，自动恢复硬件 MSR 锁频")
                }

                let interval = thermal.isThrottling ? 2.5 : 12.0
                if !msrStopped && now >= msrBackoffUntil && (!msrApplied || now - lastMSRApply >= interval) {
                    let pl1 = (!msrThermalPaused && perf.msrPowerLock) ? perf.msrPL1 : 0
                    let pl2 = (!msrThermalPaused && perf.msrPowerLock) ? perf.msrPL2 : 0
                    let res = FanHelper.applyMSRLock(
                        disableBDProchot: perf.msrDisableBDProchot,
                        pl1: pl1,
                        pl2: pl2,
                        keepTurbo: perf.msrKeepTurbo
                    )
                    let kextLoaded = FanHelper.isMSRKextLoaded()
                    lastMSRApply = now
                    if res.ok && kextLoaded {
                        msrFailCount = 0
                        msrBackoffUntil = -1e9
                        if !msrApplied {
                            log("🔒 硬件级 MSR 锁频已生效（BD PROCHOT=\(perf.msrDisableBDProchot ? "关" : "保持")，PL=\(pl1 > 0 ? "\(pl1)/\(pl2)W" : "默认")，Turbo=\(perf.msrKeepTurbo ? "开" : "默认")）")
                        }
                        msrApplied = true
                    } else {
                        msrApplied = false
                        msrFailCount += 1
                        let detail = res.detail.isEmpty ? "无输出" : res.detail
                        let errMeta = "rc=\(res.code), kext=\(kextLoaded ? "已加载" : "未加载"), detail=\(detail)"
                        if !kextLoaded {
                            if msrFailCount >= 2 {
                                msrStopped = true
                                log("🛑 VoltageShift.kext 无法加载，已自动停止硬件 MSR 锁频（\(errMeta)）")
                            } else {
                                msrBackoffUntil = now + 60
                                log("⚠️ VoltageShift.kext 未加载，60 秒后重试一次（\(errMeta)）")
                            }
                        } else if msrFailCount >= 3 {
                            msrStopped = true
                            log("🛑 硬件 MSR 写入连续失败 3 次，已自动停止本次 MSR 锁频（\(errMeta)）")
                        } else {
                            let delay: Double = msrFailCount == 1 ? 60 : 180
                            msrBackoffUntil = now + delay
                            log("⚠️ 硬件 MSR 写入失败（第 \(msrFailCount)/3 次），\(Int(delay)) 秒后退避重试（\(errMeta)）")
                        }
                    }
                }
                st.msrActive = msrApplied
            } else {
                if msrApplied {
                    if FanHelper.restoreMSR() { log("🔓 已恢复硬件 BD PROCHOT 默认设置") }
                    msrApplied = false
                    msrThermalPaused = false
                }
                if !perf.msrEnabled {
                    msrStopped = false
                    msrFailCount = 0
                    msrBackoffUntil = -1e9
                }
            }
            #endif
        } else if wasPerfLocked {
            wasPerfLocked = false
            if msrApplied {
                if FanHelper.restoreMSR() { log("🔓 已恢复硬件 BD PROCHOT 默认设置") }
                msrApplied = false
                msrThermalPaused = false
            }
            if restoreLowPowerIfNeeded() {
                log("⚡️ 已恢复系统原有的低电量模式")
            }
            log("⚡️ 性能锁频已关闭")
        }

        guard thermal.hasFans else {
            st.reason = lockActive ? (thermal.lowPowerMode ? "锁频中（需关闭低电量）" : "锁频保护中（无风扇）") : "无内置风扇"
            lastStatus = st
            return st
        }

        if now < testUntil && auth {
            if !thermal.anyManual { _ = FanHelper.setMax() }
            st.active = true
            st.targetPct = 100
            st.reason = "测试全速中（剩余 \(max(1, Int((testUntil - now).rounded()))) 秒）"
            lastStatus = st
            return st
        }

        // 关闭自动风扇且未开启锁频，或暂停监控时，立刻交回系统自动
        guard (cfg.enabled || lockActive) && !paused else {
            if lastAppliedPct != nil || (auth && thermal.anyManual) {
                if FanHelper.setAuto() {
                    log("🌀 \(paused ? "监控已暂停" : "已关闭自动风扇")，风扇恢复系统自动")
                }
            }
            reset()
            st.reason = paused ? "已暂停（系统自动）" : "系统自动"
            lastStatus = st
            return st
        }

        guard auth else {
            reset(keepPerfState: lockActive)
            st.reason = lockActive ? "锁频等待授权" : "等待授权"
            lastStatus = st
            return st
        }

        // 控制逻辑用滤波后的温度；界面文案仍显示实时温度
        let smoothTemp = thermal.cpuTemp.map { tempFilter.update($0, now: now) }
        var tempPct: Double? = nil
        var throttlePct: Double? = nil
        var perfPct: Double? = nil
        var triggerReason = ""

        // 0) 性能防降频路线（passive 不强行接管风扇，交给系统自动或普通温控）
        if lockActive {
            if msrThermalPaused {
                perfPct = 100
                triggerReason = "红线全速散热"
            } else {
                switch perf.mode {
                case .passive:
                    break
                case .max:
                    perfPct = 100
                    triggerReason = st.msrActive ? "防降频全速" : "锁扇全速"
                case .precool:
                    if thermal.isThrottling {
                        perfPct = 100
                        triggerReason = st.msrActive ? "MSR 防降频" : "防降频全速"
                    } else if let temp = thermal.cpuTemp, let smooth = smoothTemp {
                        perfPct = fanCurve(smooth, lo: 45, hi: 75, from: 40, to: 100)
                        triggerReason = String(format: "%@ %.0f°C", st.msrActive ? "MSR 预冷" : "防降频预冷", temp)
                    } else {
                        perfPct = 75
                        triggerReason = st.msrActive ? "MSR 预冷" : "防降频预冷"
                    }
                }
            }
        }

        // 1) 保持温度路线（仅普通自动控扇开启时）
        if cfg.enabled && (cfg.trigger == .temperature || cfg.trigger == .both),
           let temp = thermal.cpuTemp, let smooth = smoothTemp {
            let stopTemp = cfg.targetTemp - cfg.hysteresis
            if smooth >= cfg.targetTemp || (tempActive && smooth > stopTemp) {
                tempActive = true
                if cfg.speed == .max {
                    tempPct = 100
                } else {
                    // 目标温度处为起步转速，超出 15°C 时到 100%
                    tempPct = fanCurve(smooth, lo: cfg.targetTemp, hi: cfg.targetTemp + 15,
                                       from: cfg.minSpeedPct, to: 100)
                }
                triggerReason = String(format: "温控 %.0f°C", temp)
            } else {
                tempActive = false
            }
        } else {
            tempActive = false
        }

        // 2) 降频启动路线（仅普通自动控扇开启时）
        if cfg.enabled && (cfg.trigger == .throttle || cfg.trigger == .both) {
            if thermal.isThrottling {
                lastThrottleAt = now
                if cfg.speed == .max {
                    throttlePct = 100
                } else {
                    let limit = min(thermal.speedLimit, thermal.schedulerLimit)
                    if thermal.thermalState == .critical || limit <= 70 {
                        throttlePct = 100
                    } else {
                        // 根据限频幅度与当前温度平滑给到 65%–95%
                        let limitSeverity = Double(max(0, 100 - limit)) / 30.0
                        let tempSeverity = smoothTemp.map { max(0, ($0 - 70.0) / 25.0) } ?? 0.4
                        let sev = min(1.0, max(limitSeverity, tempSeverity))
                        throttlePct = 65 + sev * 30
                    }
                }
                triggerReason = thermal.speedLimit < 100 ? "降频限速 \(thermal.speedLimit)%" : "系统过热降频"
            } else if now - lastThrottleAt < cfg.cooldownSec {
                // 降频刚解除，持续吹风冷却几秒防止立刻再次降频
                throttlePct = cfg.speed == .max ? 100 : max(cfg.minSpeedPct, 60)
                triggerReason = "降频后冷却"
            }
        }

        // 合并路线：取最高转速需求（性能锁频优先标注）
        var desiredPct: Double? = nil
        if let a = tempPct { desiredPct = a }
        if let b = throttlePct {
            if desiredPct == nil || b >= desiredPct! {
                desiredPct = b
                triggerReason = thermal.isThrottling ? "过热降频" : "降频后冷却"
            }
        }
        if let p = perfPct {
            if desiredPct == nil || p >= desiredPct! {
                desiredPct = p
                if perf.mode == .max {
                    triggerReason = "锁频全速"
                } else if thermal.isThrottling {
                    triggerReason = "锁频防降频"
                } else if let temp = thermal.cpuTemp {
                    triggerReason = String(format: "锁频预冷 %.0f°C", temp)
                } else {
                    triggerReason = "锁频预冷"
                }
            }
        }

        // 不再需要散热时先平滑降到最低转速，再交回系统；若温度仍偏高则立即交回，由系统决定转速
        let releasing = desiredPct == nil && (ramp?.level ?? 0) > 0 && (thermal.cpuTemp ?? 100) < 70
        if releasing { triggerReason = "平滑回落" }

        if let target = desiredPct ?? (releasing ? 0 : nil) {
            if now < backoffUntil {
                st.active = false
                st.targetPct = nil
                st.reason = "风扇写入失败（稍后重试）"
                lastStatus = st
                return st
            }
            let pace: FanRamp.Pace
            if msrThermalPaused || (lockActive && perf.mode == .max) || thermal.thermalState == .critical
                || (cfg.speed == .max && (tempPct != nil || throttlePct != nil)) {
                pace = .instant
            } else if thermal.isThrottling || (thermal.cpuTemp ?? 0) >= 95 || (smoothTemp ?? 0) >= 88 {
                pace = .urgent
            } else {
                pace = .smooth
            }
            let before = ramp
            var next = ramp ?? FanRamp(level: Self.currentLevel(thermal.fans), now: now - 3)   // 从当前实际转速起步
            next.step(toward: target, pace: pace, now: now)
            ramp = next
            let pct = Int(next.level.rounded())
            let needWrite = lastAppliedPct == nil
                || pct != lastAppliedPct
                || !thermal.anyManual
            if needWrite {
                let wasAuto = lastAppliedPct == nil
                let wr = FanHelper.setPctDetailed(pct)
                if wr.ok {
                    failCount = 0
                    lastAppliedPct = pct
                    if wasAuto {
                        log("🌀 自动风扇已启动（\(triggerReason) → \(pct >= 100 ? "拉满 100%" : "\(pct)%")）")
                    }
                } else {
                    ramp = before                  // 没写进去就不算数，下次从原位置继续
                    failCount += 1
                    let detail = wr.detail.isEmpty ? "无输出" : wr.detail
                    if failCount >= 3 {
                        backoffUntil = now + 30
                        failCount = 0
                        log("⚠️ 风扇转速写入连续失败，暂停控制 30 秒后重试（target=\(pct)%, rc=\(wr.code), detail=\(detail)）")
                    } else {
                        log("⚠️ 风扇转速写入失败（第 \(failCount)/3 次，target=\(pct)%, rc=\(wr.code), detail=\(detail)）")
                    }
                }
            }
            let effective = lastAppliedPct ?? pct
            let goal = Int(target.rounded())
            let trend = abs(goal - effective) >= Int(FanRamp.deadband) ? " → \(goal)%" : ""
            st.active = lastAppliedPct != nil
            st.targetPct = lastAppliedPct
            st.reason = lastAppliedPct != nil
                ? "\(triggerReason) · \(effective >= 100 ? "全速" : "\(effective)%")\(trend)"
                : "写入风扇转速失败"
        } else {
            if lastAppliedPct != nil || thermal.anyManual {
                if FanHelper.setAuto() {
                    log("🌀 温度/降频已回落，风扇恢复系统自动")
                }
            }
            lastAppliedPct = nil
            ramp = nil
            st.active = false
            st.targetPct = nil
            if lockActive && perf.mode == .passive {
                st.reason = st.msrActive ? "防降频生效（风扇自动）" : "防降频中（风扇自动）"
            } else {
                switch cfg.trigger {
                case .temperature:
                    if let temp = thermal.cpuTemp {
                        st.reason = String(format: "待命中（%.0f°C < 目标 %d°C）", temp, Int(cfg.targetTemp))
                    } else {
                        st.reason = "待命中（系统自动）"
                    }
                case .throttle:
                    st.reason = "待命中（未降频）"
                case .both:
                    if let temp = thermal.cpuTemp {
                        st.reason = String(format: "待命中（%.0f°C < %d°C，未降频）", temp, Int(cfg.targetTemp))
                    } else {
                        st.reason = "待命中（未降频）"
                    }
                }
            }
        }

        lastStatus = st
        return st
    }

    /// 手动一键恢复系统自动（或退出/休眠前调用）
    func restoreAuto(log: ((String) -> Void)? = nil) {
        let hadControl = lastAppliedPct != nil
        if msrApplied {
            if FanHelper.restoreMSR() {
                log?("🔓 已恢复硬件 BD PROCHOT 默认设置")
            }
        }
        setSleepPrevent(false)
        if restoreLowPowerIfNeeded() {
            log?("⚡️ 已恢复系统原有的低电量模式")
        }
        reset()
        if FanHelper.isAuthorized() {
            if FanHelper.setAuto(), hadControl {
                log?("🌀 风扇已恢复系统自动控制")
            }
        }
    }

    /// 风扇当前实际转速在 [最低, 最高] 区间内的百分比（与助手 pct 命令同一刻度）
    private static func currentLevel(_ fans: [FanInfo]) -> Double {
        fans.map { ($0.currentRPM - $0.minRPM) / max(1, $0.maxRPM - $0.minRPM) * 100 }.max() ?? 0
    }

    private func reset(keepPerfState: Bool = false) {
        tempActive = false
        tempFilter = TempFilter()
        ramp = nil
        lastThrottleAt = -1e9
        lastAppliedPct = nil
        testUntil = -1e9
        failCount = 0
        backoffUntil = -1e9
        if !keepPerfState {
            wasPerfLocked = false
            msrApplied = false
            msrThermalPaused = false
            msrFailCount = 0
            msrBackoffUntil = -1e9
            msrStopped = false
            lastMSREnabled = false
        }
    }
}
