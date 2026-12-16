// macmon — AppleSMC 温度/风扇采样 + 降频检测（App、CLI、macmon-fan 共用）
//
// 读取温度、风扇转速、降频状态均无需 root 权限；写入风扇转速需要 root（由 macmon-fan 助手执行）。
// 兼容 Intel（老款 fpe2 + FS! 与 T2 款 flt + F0Md）与 Apple Silicon（flt + F0Md），无风扇机型（MacBook Air）自动优雅降级。
import Foundation
import IOKit
import IOKit.pwr_mgt

// MARK: - AppleSMC 内核结构体（严格 80 字节，与 AppleSMCUserClient 一致）

struct SMCVersion {
    var major: UInt8 = 0
    var minor: UInt8 = 0
    var build: UInt8 = 0
    var reserved: UInt8 = 0
    var release: UInt16 = 0
}

struct SMCPLimitData {
    var version: UInt16 = 0
    var length: UInt16 = 0
    var cpuPLimit: UInt32 = 0
    var gpuPLimit: UInt32 = 0
    var memPLimit: UInt32 = 0
}

struct SMCKeyInfo {
    var dataSize: UInt32 = 0
    var dataType: UInt32 = 0
    var dataAttributes: UInt8 = 0
    var _pad1: UInt8 = 0
    var _pad2: UInt8 = 0
    var _pad3: UInt8 = 0
}

struct SMCKeyData {
    var key: UInt32 = 0
    var vers = SMCVersion()
    var _pad0: UInt16 = 0
    var pLimitData = SMCPLimitData()
    var keyInfo = SMCKeyInfo()
    var result: UInt8 = 0
    var status: UInt8 = 0
    var data8: UInt8 = 0
    var _pad1: UInt8 = 0
    var data32: UInt32 = 0
    var bytes: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) =
        (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
         0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
}

private let kSMCHandleYPCEvent: UInt32 = 2
private let kSMCReadKey: UInt8 = 5
private let kSMCWriteKey: UInt8 = 6
private let kSMCGetKeyInfo: UInt8 = 9

private func smcFourCC(_ s: String) -> UInt32 {
    var r: UInt32 = 0
    for b in s.utf8.prefix(4) { r = (r << 8) | UInt32(b) }
    return r
}

private func smcFromFourCC(_ v: UInt32) -> String {
    let arr: [UInt8] = [
        UInt8((v >> 24) & 0xff),
        UInt8((v >> 16) & 0xff),
        UInt8((v >> 8) & 0xff),
        UInt8(v & 0xff),
    ]
    return String(bytes: arr, encoding: .ascii) ?? "????"
}

// MARK: - 温度 / 风扇 / 降频数据结构

struct FanInfo: Equatable {
    let index: Int
    let currentRPM: Double
    let minRPM: Double
    let maxRPM: Double
    let targetRPM: Double
    let manual: Bool

    var fraction: Double {
        guard maxRPM > 0 else { return 0 }
        return min(1, max(0, currentRPM / maxRPM))
    }

    var pct: Int { Int((fraction * 100).rounded()) }
}

struct ThermalSnap: Equatable {
    var cpuTemp: Double? = nil                          // °C
    var fans: [FanInfo] = []
    var speedLimit: Int = 100                           // CPU_Speed_Limit（<100 表示正在降频）
    var schedulerLimit: Int = 100                       // CPU_Scheduler_Limit（<100 表示调度限频）
    var xcpmThermalLevel: Int? = nil                    // Intel XCPM 热等级（<100 或偏高表示受热限制）
    var lowPowerMode: Bool = false                      // macOS 低电量模式（会主动限频）
    var baseFreqGHz: Double? = nil                      // 标称主频（GHz）
    var thermalState: ProcessInfo.ThermalState = .nominal

    var hasFans: Bool { !fans.isEmpty }

    /// 是否正在因过热降频
    var isThrottling: Bool {
        speedLimit < 100 || schedulerLimit < 100 || thermalState == .serious || thermalState == .critical
    }

    /// 是否存在任何限频（过热降频或低电量模式）
    var isLimited: Bool { isThrottling || lowPowerMode }

    /// 最高风扇转速（RPM）
    var maxCurrentRPM: Double { fans.map(\.currentRPM).max() ?? 0 }

    /// 任一风扇处于手动控制
    var anyManual: Bool { fans.contains(where: \.manual) }
}

// MARK: - SMC 客户端（非线程安全：在串行队列或独立工具进程中使用）

final class SMCClient {
    private var conn: io_connect_t = 0
    private var keyInfoCache: [UInt32: SMCKeyInfo] = [:]
    private var cpuTempKeys: [String]? = nil
    private var cachedFanCount: Int? = nil
    private var cachedFanBounds: [Int: (min: Double, max: Double)] = [:]

    var isOpen: Bool { conn != 0 }

    init() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return }
        defer { IOObjectRelease(service) }
        var c: io_connect_t = 0
        if IOServiceOpen(service, mach_task_self_, 0, &c) == kIOReturnSuccess {
            conn = c
        }
    }

    deinit {
        if conn != 0 { IOServiceClose(conn) }
    }

    private func call(_ input: inout SMCKeyData, _ output: inout SMCKeyData) -> kern_return_t {
        guard conn != 0 else { return kIOReturnNotOpen }
        var outSize = MemoryLayout<SMCKeyData>.size
        return IOConnectCallStructMethod(conn, kSMCHandleYPCEvent,
                                         &input, MemoryLayout<SMCKeyData>.size,
                                         &output, &outSize)
    }

    func keyInfo(_ key: String) -> SMCKeyInfo? {
        let k = smcFourCC(key)
        if let cached = keyInfoCache[k] { return cached }
        var inp = SMCKeyData()
        var out = SMCKeyData()
        inp.key = k
        inp.data8 = kSMCGetKeyInfo
        guard call(&inp, &out) == kIOReturnSuccess, out.result == 0, out.keyInfo.dataSize > 0 else { return nil }
        keyInfoCache[k] = out.keyInfo
        return out.keyInfo
    }

    func readRaw(_ key: String) -> (type: String, bytes: [UInt8])? {
        guard let info = keyInfo(key) else { return nil }
        var inp = SMCKeyData()
        var out = SMCKeyData()
        inp.key = smcFourCC(key)
        inp.keyInfo.dataSize = info.dataSize
        inp.data8 = kSMCReadKey
        guard call(&inp, &out) == kIOReturnSuccess, out.result == 0 else { return nil }
        let n = min(32, Int(info.dataSize))
        let arr = withUnsafeBytes(of: out.bytes) { Array($0.prefix(n)) }
        return (smcFromFourCC(info.dataType), arr)
    }

    func readDouble(_ key: String) -> Double? {
        guard let (dt, b) = readRaw(key) else { return nil }
        switch dt {
        case "ui8 ":
            return b.count >= 1 ? Double(b[0]) : nil
        case "ui16":
            return b.count >= 2 ? Double((UInt16(b[0]) << 8) | UInt16(b[1])) : nil
        case "fpe2":
            return b.count >= 2 ? Double((UInt16(b[0]) << 8) | UInt16(b[1])) / 4.0 : nil
        case "sp78":
            guard b.count >= 2 else { return nil }
            let raw = Int16(bitPattern: (UInt16(b[0]) << 8) | UInt16(b[1]))
            return Double(raw) / 256.0
        case "flt ":
            guard b.count >= 4 else { return nil }
            let v = b.withUnsafeBytes { $0.loadUnaligned(as: Float32.self) }
            return v.isFinite ? Double(v) : nil
        default:
            return nil
        }
    }

    @discardableResult
    func writeRaw(_ key: String, bytes: [UInt8]) -> kern_return_t {
        guard let info = keyInfo(key) else { return kIOReturnNotFound }
        let n = min(32, Int(info.dataSize))
        guard bytes.count >= n else { return kIOReturnBadArgument }
        var inp = SMCKeyData()
        var out = SMCKeyData()
        inp.key = smcFourCC(key)
        inp.keyInfo.dataSize = info.dataSize
        inp.data8 = kSMCWriteKey
        withUnsafeMutableBytes(of: &inp.bytes) { dst in
            for i in 0..<n { dst[i] = bytes[i] }
        }
        let kr = call(&inp, &out)
        if kr != kIOReturnSuccess { return kr }
        return out.result == 0 ? kIOReturnSuccess : kIOReturnError
    }

    // MARK: - 读取风扇与 CPU 温度

    func fanCount() -> Int {
        if let c = cachedFanCount { return c }
        let c = Int(readDouble("FNum") ?? 0)
        if isOpen { cachedFanCount = c }
        return c
    }

    func fanBounds(_ index: Int) -> (min: Double, max: Double) {
        if let b = cachedFanBounds[index] { return b }
        let mn = readDouble("F\(index)Mn") ?? 1200
        let mx = readDouble("F\(index)Mx") ?? 6000
        let pair = (max(0, mn), max(mn + 100, mx))
        cachedFanBounds[index] = pair
        return pair
    }

    func readFans() -> [FanInfo] {
        let count = fanCount()
        guard count > 0 else { return [] }
        let fsMask = readDouble("FS! ").map { UInt16($0) }
        var list: [FanInfo] = []
        list.reserveCapacity(count)
        for i in 0..<count {
            let cur = readDouble("F\(i)Ac") ?? 0
            let (mn, mx) = fanBounds(i)
            let tg = readDouble("F\(i)Tg") ?? cur
            let manual: Bool
            if let md = readDouble("F\(i)Md") {
                manual = md >= 1
            } else if let mask = fsMask {
                manual = (mask & (1 << i)) != 0
            } else {
                manual = false
            }
            list.append(FanInfo(index: i, currentRPM: cur, minRPM: mn, maxRPM: mx, targetRPM: tg, manual: manual))
        }
        return list
    }

    func readCPUTemp() -> Double? {
        if cpuTempKeys == nil {
            // 按芯片架构隔离传感器键，避免在 M 系列探测 Intel 键或在 Intel 探测 M 系列键
            #if arch(arm64)
            // Apple Silicon M1/M2/M3/M4 性能核与能效核温度
            let candidates = [
                "Tp09", "Tp0T", "Tp01", "Tp05", "Tp0D", "Tp0H", "Tp0L", "Tp0P", "Tp0X", "Tp0b",
                "Tp0f", "Tp0j", "Tp0n", "Tp0r", "Tp0v", "Tp0z", "Tp1h", "Tp1t", "Tp1p", "Tp1l",
                "Te05", "Te0L", "Te0P", "Te0S", "Te04", "Te09", "Te0H",
                "Tc0a", "Tc0b", "Tf04", "Tf09", "Tf0A", "Tf0B", "Tf0D", "Tf0E",
            ]
            #else
            // Intel 核心/PECI 温度
            let candidates = [
                "TCXC", "TC0D", "TC0F", "TC0E", "TC1C", "TC2C", "TC3C", "TC4C", "TCSA", "TC0P",
            ]
            #endif
            var found: [String] = []
            for k in candidates {
                if let t = readDouble(k), t > 10 && t < 125 {
                    found.append(k)
                    // 拿到 TCXC 或前 8 个有效核心传感器即可，兼顾峰值准确度与极低 SMC 开销
                    if k == "TCXC" || found.count >= 8 { break }
                }
            }
            cpuTempKeys = found
        }
        guard let keys = cpuTempKeys, !keys.isEmpty else { return nil }
        var hi: Double? = nil
        for k in keys {
            if let t = readDouble(k), t > 10 && t < 125 {
                hi = hi.map { max($0, t) } ?? t
            }
        }
        return hi
    }

    #if arch(x86_64)
    private static let cachedBaseFreqGHz: Double? = {
        var hz: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        if sysctlbyname("hw.cpufrequency_max", &hz, &size, nil, 0) == 0, hz > 0 {
            return Double(hz) / 1_000_000_000.0
        }
        return nil
    }()
    #endif

    /// 一次采样温度、风扇、降频状态（无需 root）
    func sampleThermal() -> ThermalSnap {
        var snap = ThermalSnap()
        snap.thermalState = ProcessInfo.processInfo.thermalState
        snap.lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        #if arch(x86_64)
        snap.baseFreqGHz = Self.cachedBaseFreqGHz
        var xcpm: Int32 = 0
        var xsize = MemoryLayout<Int32>.size
        if sysctlbyname("machdep.xcpm.cpu_thermal_level", &xcpm, &xsize, nil, 0) == 0 {
            snap.xcpmThermalLevel = Int(xcpm)
        }
        #endif
        var dict: Unmanaged<CFDictionary>?
        if IOPMCopyCPUPowerStatus(&dict) == kIOReturnSuccess,
           let d = dict?.takeRetainedValue() as? [String: Any] {
            if let v = d["CPU_Speed_Limit"] as? Int { snap.speedLimit = v }
            if let v = d["CPU_Scheduler_Limit"] as? Int { snap.schedulerLimit = v }
        }
        if isOpen {
            snap.cpuTemp = readCPUTemp()
            snap.fans = readFans()
        }
        return snap
    }

    // MARK: - 写入风扇转速（需要 root 权限）

    func setFanMode(index: Int, manual: Bool) -> kern_return_t {
        if keyInfo("F\(index)Md") != nil {
            return writeRaw("F\(index)Md", bytes: [manual ? 1 : 0])
        }
        if keyInfo("FS! ") != nil {
            let cur = UInt16(readDouble("FS! ") ?? 0)
            let bit: UInt16 = 1 << UInt16(index)
            let next = manual ? (cur | bit) : (cur & ~bit)
            return writeRaw("FS! ", bytes: [UInt8((next >> 8) & 0xff), UInt8(next & 0xff)])
        }
        return kIOReturnUnsupported
    }

    func setFanRPM(index: Int, rpm: Double) -> kern_return_t {
        let (mn, mx) = fanBounds(index)
        let clamped = min(mx, max(mn, rpm))
        let modeRes = setFanMode(index: index, manual: true)
        guard modeRes == kIOReturnSuccess else { return modeRes }
        let tgKey = "F\(index)Tg"
        guard let info = keyInfo(tgKey) else {
            _ = setFanMode(index: index, manual: false)
            return kIOReturnNotFound
        }
        let dt = smcFromFourCC(info.dataType)
        let res: kern_return_t
        if dt == "flt " {
            var f = Float32(clamped)
            let bytes = withUnsafeBytes(of: &f) { Array($0) }
            res = writeRaw(tgKey, bytes: bytes)
        } else if dt == "fpe2" {
            let v = UInt16(clamping: Int((clamped * 4.0).rounded()))
            res = writeRaw(tgKey, bytes: [UInt8((v >> 8) & 0xff), UInt8(v & 0xff)])
        } else {
            res = kIOReturnUnsupported
        }
        if res != kIOReturnSuccess {
            _ = setFanMode(index: index, manual: false)
        }
        return res
    }

    func setAllFansAuto() -> kern_return_t {
        let count = fanCount()
        guard count > 0 else { return kIOReturnSuccess }
        var lastErr: kern_return_t = kIOReturnSuccess
        for i in 0..<count {
            let r = setFanMode(index: i, manual: false)
            if r != kIOReturnSuccess { lastErr = r }
        }
        return lastErr
    }

    func setAllFansFraction(_ fraction: Double) -> kern_return_t {
        let count = fanCount()
        guard count > 0 else { return kIOReturnSuccess }
        let f = min(1, max(0, fraction))
        var lastErr: kern_return_t = kIOReturnSuccess
        for i in 0..<count {
            let (mn, mx) = fanBounds(i)
            let target = mn + (mx - mn) * f
            let r = setFanRPM(index: i, rpm: target)
            if r != kIOReturnSuccess { lastErr = r }
        }
        return lastErr
    }
}
