// macmon-fan — 极简风扇控制特权助手（仅允许读写风扇 SMC 键，严格限制在硬件安全转速范围内）
//
// 用法：
//   macmon-fan auto          恢复全部风扇为系统自动控制
//   macmon-fan max           全部风扇拉满至硬件最大转速
//   macmon-fan pct <0-100>   按百分比设置全部风扇转速（映射到 [minRPM, maxRPM]）
//   macmon-fan rpm <数值>    设置全部风扇目标转速（按各风扇 [minRPM, maxRPM] 钳位）
//   macmon-fan lowpower 0|1  关闭或开启系统低电量模式（防低电量限频）
//   macmon-fan msr-lock <bdprochot:0|1> <pl1> <pl2> <turbo:0|1>  通过受信任的 VoltageShift 驱动执行硬件锁频
//   macmon-fan msr-restore   恢复 BD PROCHOT 默认位
//   macmon-fan status        打印当前温度、降频状态与风扇转速（无需 root）
//   macmon-fan version       打印助手版本号
import Foundation
import Darwin
import IOKit

let HELPER_VERSION = "5"

#if arch(x86_64)
let MSR_DIR = "/Library/Application Support/MacMon"
let VS_BIN = MSR_DIR + "/voltageshift"
let VS_KEXT = MSR_DIR + "/VoltageShift.kext"

/// 通过 IOKit 快速检测 VoltageShift.kext 是否已加载（零子进程开销）
func isVoltageShiftKextLoaded() -> Bool {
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

/// 校验路径必须归 root 所有且非组/全局可写（防 setuid 提权）
func isTrustedRootPath(_ path: String, mustBeExec: Bool = false) -> Bool {
    var st = stat()
    guard lstat(path, &st) == 0 else { return false }
    let isSymlink = (st.st_mode & S_IFMT) == S_IFLNK
    guard !isSymlink else { return false }
    guard st.st_uid == 0 else { return false }
    guard (st.st_mode & (S_IWGRP | S_IWOTH)) == 0 else { return false }
    if mustBeExec && (st.st_mode & S_IXUSR) == 0 { return false }
    return true
}

func runVoltageShift(_ args: [String], timeout: Double = 5) -> (code: Int32, output: String) {
    guard isTrustedRootPath(MSR_DIR),
          isTrustedRootPath(VS_BIN, mustBeExec: true),
          isTrustedRootPath(VS_KEXT) else {
        return (-1, "未安装受信任的 VoltageShift 驱动")
    }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: VS_BIN)
    p.arguments = args
    p.currentDirectoryURL = URL(fileURLWithPath: MSR_DIR)
    p.standardInput = FileHandle.nullDevice
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    let done = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in done.signal() }
    do { try p.run() } catch { return (-1, "\(error)") }
    if done.wait(timeout: .now() + timeout) == .timedOut {
        p.terminate()
        if done.wait(timeout: .now() + 0.5) == .timedOut {
            kill(p.processIdentifier, SIGKILL)
            _ = done.wait(timeout: .now() + 0.5)
        }
        return (-2, "超时")
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    let str = String(data: data, encoding: .utf8) ?? ""
    return (p.terminationStatus, str)
}

/// 从 `voltageshift read 0x1fc` 输出中提取 64 位寄存器值（支持 64 位二进制括号格式与十六进制格式）
func parseMSROutput(_ s: String) -> UInt64? {
    // VoltageShift 1.25 默认输出：(00000000 00000000 00000000 00000000 00000000 01100100 00000000 01011111)
    if let l = s.firstIndex(of: "("), let r = s[l...].firstIndex(of: ")") {
        let bits = s[s.index(after: l)..<r].filter { $0 == "0" || $0 == "1" }
        if bits.count >= 8 && bits.count <= 64, let v = UInt64(bits, radix: 2) {
            return v
        }
    }
    // 兼容十六进制格式
    let tokens = s.components(separatedBy: CharacterSet.alphanumerics.inverted.subtracting(CharacterSet(charactersIn: "xX")))
    var last: UInt64? = nil
    for tok in tokens {
        let lower = tok.lowercased()
        if lower.hasPrefix("0x"), lower.count > 2, let v = UInt64(lower.dropFirst(2), radix: 16) {
            if v != 0x1fc { last = v }
        }
    }
    return last
}
#endif

func fail(_ msg: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data((msg + "\n").utf8))
    exit(code)
}

#if arch(x86_64)
func compactErr(_ s: String, limit: Int = 240) -> String {
    let single = s
        .components(separatedBy: .newlines)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
        .joined(separator: " | ")
    if single.count <= limit { return single }
    return String(single.prefix(limit)) + "…"
}

/// 直接以 root 调用 kmutil 加载 VoltageShift.kext（绕过 voltageshift 内部调 sudo 失败的问题）
func loadVoltageShiftKext(timeout: Double = 10) -> (code: Int32, output: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/kmutil")
    p.arguments = ["load", "-p", VS_KEXT]
    p.standardInput = FileHandle.nullDevice
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    let done = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in done.signal() }
    do { try p.run() } catch { return (-1, "\(error)") }
    if done.wait(timeout: .now() + timeout) == .timedOut {
        p.terminate()
        if done.wait(timeout: .now() + 0.5) == .timedOut {
            kill(p.processIdentifier, SIGKILL)
            _ = done.wait(timeout: .now() + 0.5)
        }
        return (-2, "kmutil load 超时")
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    let str = String(data: data, encoding: .utf8) ?? ""
    return (p.terminationStatus, str)
}
#endif

func requireRoot() {
    if geteuid() != 0 {
        fail("需要 root 权限（未启用 setuid 授权）", code: 13)
    }
    // 将 ruid/rgid 一并提升为 root，确保 kmutil / voltageshift 子进程不会因 ruid!=0 误触 sudo
    _ = setgid(0)
    _ = setuid(0)
}

let args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else {
    fail("用法: macmon-fan <auto|max|pct 0-100|rpm N|status|version>", code: 2)
}

if cmd == "version" {
    print(HELPER_VERSION)
    exit(0)
}

if cmd == "lowpower" {
    requireRoot()
    guard args.count >= 2, args[1] == "0" || args[1] == "1" else {
        fail("参数无效：需要 0 或 1", code: 2)
    }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
    p.arguments = ["-a", "lowpowermode", args[1]]
    p.standardInput = FileHandle.nullDevice
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do {
        try p.run()
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            fail("pmset 执行失败 (rc=\(p.terminationStatus))", code: 4)
        }
    } catch {
        fail("无法运行 pmset：\(error)", code: 4)
    }
    exit(0)
}

if cmd == "msr-lock" {
    #if arch(x86_64)
    requireRoot()
    guard args.count >= 5,
          let disableBD = Int(args[1]),
          let pl1 = Int(args[2]),
          let pl2 = Int(args[3]),
          let keepTurbo = Int(args[4]) else {
        fail("用法: macmon-fan msr-lock <disableBD:0|1> <pl1:0|15-80> <pl2:0|20-120> <turbo:0|1>", code: 2)
    }
    guard isTrustedRootPath(MSR_DIR),
          isTrustedRootPath(VS_BIN, mustBeExec: true),
          isTrustedRootPath(VS_KEXT) else {
        fail("未安装受信任的 VoltageShift 驱动", code: 5)
    }
    // 若 kext 尚未加载，直接以 root 调用一次 kmutil load；若仍未加载则立即带完整错误退出，避免反复触发风暴
    if !isVoltageShiftKextLoaded() {
        let lr = loadVoltageShiftKext(timeout: 10)
        if lr.code != 0 || !isVoltageShiftKextLoaded() {
            let detail = compactErr(lr.output)
            fail("VoltageShift.kext 加载失败 (rc=\(lr.code))\(detail.isEmpty ? "" : ": \(detail)")", code: 12)
        }
    }
    if disableBD == 1 {
        let r = runVoltageShift(["read", "0x1fc"])
        guard r.code == 0, let val = parseMSROutput(r.output) else {
            let detail = compactErr(r.output)
            fail("读取 MSR 0x1fc 失败 (rc=\(r.code))\(detail.isEmpty ? "" : ": \(detail)")", code: isVoltageShiftKextLoaded() ? 4 : 12)
        }
        if (val & 1) != 0 {
            let cleared = val & ~UInt64(1)
            let w = runVoltageShift(["write", "0x1fc", String(format: "0x%llx", cleared)])
            if w.code != 0 {
                let detail = compactErr(w.output)
                fail("写入 MSR 0x1fc 失败 (rc=\(w.code))\(detail.isEmpty ? "" : ": \(detail)")", code: 4)
            }
        }
    }
    if pl1 > 0 && pl2 > 0 {
        let cPl1 = min(80, max(15, pl1))
        let cPl2 = min(120, max(cPl1, pl2))
        let w = runVoltageShift(["power", "\(cPl1)", "\(cPl2)"])
        if w.code != 0 {
            let detail = compactErr(w.output)
            fail("设置功耗墙失败 (rc=\(w.code))\(detail.isEmpty ? "" : ": \(detail)")", code: isVoltageShiftKextLoaded() ? 4 : 12)
        }
    }
    if keepTurbo == 1 {
        let w = runVoltageShift(["turbo", "1"])
        if w.code != 0 {
            let detail = compactErr(w.output)
            fail("设置 Turbo 失败 (rc=\(w.code))\(detail.isEmpty ? "" : ": \(detail)")", code: isVoltageShiftKextLoaded() ? 4 : 12)
        }
    }
    // 解除 Intel HWP 软件性能上限（MSR 0x774）：若已是 EPP=0 且上限已拉满则直接跳过，减少调用次数
    let req = runVoltageShift(["read", "0x774"])
    if req.code == 0, let reqVal = parseMSROutput(req.output) {
        let curEPP = (reqVal >> 24) & 0xFF
        let curDesired = (reqVal >> 16) & 0xFF
        let curMax = (reqVal >> 8) & 0xFF
        if curEPP != 0 || curDesired != 0 || curMax < 0x20 {
            let cap = runVoltageShift(["read", "0x771"])
            if cap.code == 0, let capVal = parseMSROutput(cap.output) {
                let highest = capVal & 0xFF
                if highest >= 16 {
                    let minPerf = reqVal & 0xFF
                    // bits 7:0 = minPerf（保持空闲省电）, bits 15:8 = highest, bits 23:16 = 0（动态调频）, bits 31:24 = 0（EPP 性能优先）
                    let nextReq = (reqVal & ~UInt64(0xFFFF_FFFF)) | (highest << 8) | minPerf
                    if nextReq != reqVal {
                        let w = runVoltageShift(["write", "0x774", String(format: "0x%llx", nextReq)])
                        if w.code != 0 {
                            let detail = compactErr(w.output)
                            fail("写入 MSR 0x774 失败 (rc=\(w.code))\(detail.isEmpty ? "" : ": \(detail)")", code: 4)
                        }
                    }
                }
            }
        }
    }
    exit(0)
    #else
    fail("Apple Silicon 不支持 Intel MSR 锁频", code: 11)
    #endif
}

if cmd == "msr-restore" {
    #if arch(x86_64)
    requireRoot()
    guard isVoltageShiftKextLoaded() else {
        fail("VoltageShift.kext 未加载，跳过恢复", code: 12)
    }
    var hadErr = false
    let r = runVoltageShift(["read", "0x1fc"])
    if r.code == 0, let val = parseMSROutput(r.output) {
        if (val & 1) == 0 {
            let restored = val | 1
            let w = runVoltageShift(["write", "0x1fc", String(format: "0x%llx", restored)])
            if w.code != 0 { hadErr = true }
        }
    } else {
        hadErr = true
    }
    // 恢复 HWP EPP 为系统均衡值 0x80
    let req = runVoltageShift(["read", "0x774"])
    if req.code == 0, let reqVal = parseMSROutput(req.output) {
        let restoredReq = (reqVal & ~UInt64(0xFF << 24)) | (UInt64(0x80) << 24)
        if restoredReq != reqVal {
            _ = runVoltageShift(["write", "0x774", String(format: "0x%llx", restoredReq)])
        }
    }
    exit(hadErr ? 4 : 0)
    #else
    fail("Apple Silicon 不支持 Intel MSR 恢复", code: 11)
    #endif
}

let smc = SMCClient()
guard smc.isOpen else {
    fail("无法打开 AppleSMC 服务", code: 3)
}

switch cmd {
case "status":
    let t = smc.sampleThermal()
    if let c = t.cpuTemp {
        print(String(format: "CPU: %.1f°C", c))
    } else {
        print("CPU: N/A")
    }
    print("Throttle: speed=\(t.speedLimit)% sched=\(t.schedulerLimit)% state=\(t.thermalState.rawValue)")
    if t.fans.isEmpty {
        print("Fans: none")
    } else {
        for f in t.fans {
            print(String(format: "Fan%d: %.0f RPM (min %.0f / max %.0f / target %.0f / %@)",
                         f.index, f.currentRPM, f.minRPM, f.maxRPM, f.targetRPM, f.manual ? "manual" : "auto"))
        }
    }
    exit(0)

case "auto":
    requireRoot()
    let kr = smc.setAllFansAuto()
    guard kr == kIOReturnSuccess else {
        fail(String(format: "恢复系统自动失败 (0x%x)", UInt32(bitPattern: kr)), code: 4)
    }
    exit(0)

case "max":
    requireRoot()
    let kr = smc.setAllFansFraction(1.0)
    guard kr == kIOReturnSuccess else {
        fail(String(format: "设置全速失败 (0x%x)", UInt32(bitPattern: kr)), code: 4)
    }
    exit(0)

case "pct":
    requireRoot()
    guard args.count >= 2, let v = Double(args[1]), v.isFinite else {
        fail("参数无效：需要 0-100 之间的数字", code: 2)
    }
    let frac = min(1.0, max(0.0, v / 100.0))
    let kr = smc.setAllFansFraction(frac)
    guard kr == kIOReturnSuccess else {
        fail(String(format: "设置转速比例失败 (0x%x)", UInt32(bitPattern: kr)), code: 4)
    }
    exit(0)

case "rpm":
    requireRoot()
    guard args.count >= 2, let rpm = Double(args[1]), rpm.isFinite else {
        fail("参数无效：需要转速数值", code: 2)
    }
    let count = smc.fanCount()
    guard count > 0 else { exit(0) }
    var lastErr: kern_return_t = kIOReturnSuccess
    for i in 0..<count {
        let r = smc.setFanRPM(index: i, rpm: rpm)
        if r != kIOReturnSuccess { lastErr = r }
    }
    guard lastErr == kIOReturnSuccess else {
        fail(String(format: "设置转速失败 (0x%x)", UInt32(bitPattern: lastErr)), code: 4)
    }
    exit(0)

default:
    fail("未知子命令：\(cmd)", code: 2)
}
