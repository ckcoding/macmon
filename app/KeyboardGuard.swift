// MacMon — 键盘防连击（Unshaky 原理：基于 CGEventTap 的毫秒级去抖，过滤蝶式键盘误双击）
//
// 低开销 + 防卡死原则：
//   1. 只监听 keyDown / keyUp，回调中只做纳秒时间戳对比与整型查表，零内存分配、微秒级返回。
//   2. 跳过系统长按连发（keyboardEventAutorepeat != 0），不影响正常长按删字/方向键。
//   3. 拦截误触发的 keyDown 时同步丢弃配对的 keyUp，保持按键状态机干净。
//   4. 若系统因超时临时禁用 tap，回调自动重新启用。
#if arch(x86_64)
import AppKit
import ApplicationServices
import Carbon.HIToolbox

enum KB {
    static let enabled = "kbGuardEnabled"
    static let defaultDelayMs = "kbDefaultDelayMs"     // 全局默认去抖毫秒数（默认 40ms）
    static let perKeyDelays = "kbPerKeyDelays"         // JSON: [String(keyCode): Int(ms)]
}

struct KBConfig: Equatable {
    var enabled: Bool = false
    var defaultDelayMs: Int = 40
    var perKeyDelays: [Int: Int] = [:]

    func delayMs(for keyCode: Int) -> Int {
        if let custom = perKeyDelays[keyCode] { return max(0, min(200, custom)) }
        return max(0, min(200, defaultDelayMs))
    }

    static func load(_ d: UserDefaults = .standard) -> KBConfig {
        var c = KBConfig()
        c.enabled = d.bool(forKey: KB.enabled)
        if d.object(forKey: KB.defaultDelayMs) != nil {
            c.defaultDelayMs = max(0, min(200, d.integer(forKey: KB.defaultDelayMs)))
        }
        if let data = d.data(forKey: KB.perKeyDelays),
           let raw = try? JSONDecoder().decode([String: Int].self, from: data) {
            var map: [Int: Int] = [:]
            for (k, v) in raw {
                if let code = Int(k) { map[code] = max(0, min(200, v)) }
            }
            c.perKeyDelays = map
        }
        return c
    }

    static func savePerKey(_ map: [Int: Int], _ d: UserDefaults = .standard) {
        let raw = Dictionary(uniqueKeysWithValues: map.map { (String($0.key), max(0, min(200, $0.value))) })
        if let data = try? JSONEncoder().encode(raw) {
            d.set(data, forKey: KB.perKeyDelays)
        }
    }
}

struct KBStats: Equatable {
    var totalBlocked: Int = 0
    var byKey: [Int: Int] = [:]
    var lastBlockedKey: Int? = nil
    var lastBlockedGapMs: Int = 0
    var running: Bool = false
}

// MARK: - 按键名称表（macOS 虚拟键码）

enum KeyNames {
    static let map: [Int: String] = [
        kVK_ANSI_A: "A", kVK_ANSI_B: "B", kVK_ANSI_C: "C", kVK_ANSI_D: "D",
        kVK_ANSI_E: "E", kVK_ANSI_F: "F", kVK_ANSI_G: "G", kVK_ANSI_H: "H",
        kVK_ANSI_I: "I", kVK_ANSI_J: "J", kVK_ANSI_K: "K", kVK_ANSI_L: "L",
        kVK_ANSI_M: "M", kVK_ANSI_N: "N", kVK_ANSI_O: "O", kVK_ANSI_P: "P",
        kVK_ANSI_Q: "Q", kVK_ANSI_R: "R", kVK_ANSI_S: "S", kVK_ANSI_T: "T",
        kVK_ANSI_U: "U", kVK_ANSI_V: "V", kVK_ANSI_W: "W", kVK_ANSI_X: "X",
        kVK_ANSI_Y: "Y", kVK_ANSI_Z: "Z",
        kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3",
        kVK_ANSI_4: "4", kVK_ANSI_5: "5", kVK_ANSI_6: "6", kVK_ANSI_7: "7",
        kVK_ANSI_8: "8", kVK_ANSI_9: "9",
        kVK_Space: "Space（空格）", kVK_Return: "Return（回车）", kVK_Tab: "Tab",
        kVK_Delete: "Delete（退格）", kVK_ForwardDelete: "Forward Delete",
        kVK_Escape: "Esc",
        kVK_ANSI_Minus: "-", kVK_ANSI_Equal: "=",
        kVK_ANSI_LeftBracket: "[", kVK_ANSI_RightBracket: "]", kVK_ANSI_Backslash: "\\",
        kVK_ANSI_Semicolon: ";", kVK_ANSI_Quote: "'", kVK_ANSI_Grave: "`",
        kVK_ANSI_Comma: ",", kVK_ANSI_Period: ".", kVK_ANSI_Slash: "/",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
    ]

    /// 供「添加单键延迟」下拉菜单展示的有序列表
    static let pickable: [(code: Int, label: String)] = {
        let priority = [
            kVK_Space, kVK_Delete, kVK_Return, kVK_Tab,
            kVK_ANSI_E, kVK_ANSI_B, kVK_ANSI_N, kVK_ANSI_T, kVK_ANSI_O, kVK_ANSI_A,
            kVK_ANSI_I, kVK_ANSI_S, kVK_ANSI_R, kVK_ANSI_L, kVK_ANSI_C, kVK_ANSI_D,
        ]
        var seen = Set<Int>()
        var out: [(Int, String)] = []
        for c in priority {
            if let name = map[c] { out.append((c, name)); seen.insert(c) }
        }
        for (c, name) in map.sorted(by: { $0.value < $1.value }) where !seen.contains(c) {
            out.append((c, name))
        }
        return out
    }()

    static func label(_ code: Int) -> String {
        map[code] ?? "Key(\(code))"
    }
}

// MARK: - 键盘防连击引擎（运行在主线程 RunLoop，零锁热路径）

final class KeyboardGuard {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var cfg = KBConfig()
    private var lastUpNs: [Int: UInt64] = [:]
    private var lastDownNs: [Int: UInt64] = [:]
    private var suppressNextUp: Set<Int> = []
    private(set) var stats = KBStats()

    var onStatsChange: ((KBStats) -> Void)?
    var onLog: ((String) -> Void)?

    static func isAccessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    static func requestAccessibilityPermission() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// 重新加载配置并按需启停事件监听（在主线程调用）
    func reload(_ newCfg: KBConfig = KBConfig.load()) {
        cfg = newCfg
        if cfg.enabled {
            if tap == nil { start() }
        } else {
            if tap != nil { stop() }
        }
        stats.running = tap != nil
        onStatsChange?(stats)
    }

    func resetStats() {
        stats.totalBlocked = 0
        stats.byKey.removeAll()
        stats.lastBlockedKey = nil
        stats.lastBlockedGapMs = 0
        onStatsChange?(stats)
    }

    func stop() {
        if let t = tap {
            CGEvent.tapEnable(tap: t, enable: false)
        }
        if let s = source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes)
        }
        tap = nil
        source = nil
        suppressNextUp.removeAll()
        stats.running = false
        onStatsChange?(stats)
    }

    private func start() {
        guard Self.isAccessibilityTrusted() else {
            stats.running = false
            onStatsChange?(stats)
            return
        }
        let mask = (CGEventMask(1) << CGEventType.keyDown.rawValue)
                 | (CGEventMask(1) << CGEventType.keyUp.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo = userInfo else { return Unmanaged.passUnretained(event) }
                let me = Unmanaged<KeyboardGuard>.fromOpaque(userInfo).takeUnretainedValue()
                return me.handle(type: type, event: event)
            },
            userInfo: refcon
        ) else {
            onLog?("⚠️ 键盘防连击启动失败：请在「系统设置 → 隐私与安全性 → 辅助功能」授权 MacMon")
            stats.running = false
            onStatsChange?(stats)
            return
        }
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        tap = port
        source = src
        stats.running = true
        onLog?("⌨️ 键盘防连击已启动（默认阈值 \(cfg.defaultDelayMs)ms）")
        onStatsChange?(stats)
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard cfg.enabled else { return Unmanaged.passUnretained(event) }

        let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
        let nowNs = DispatchTime.now().uptimeNanoseconds

        if type == .keyUp {
            if suppressNextUp.remove(code) != nil {
                return nil
            }
            lastUpNs[code] = nowNs
            return Unmanaged.passUnretained(event)
        }

        if type == .keyDown {
            // 放行系统长按连发（Auto-Repeat），只拦截物理弹跳产生的误双击
            if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
                return Unmanaged.passUnretained(event)
            }
            let delayMs = cfg.delayMs(for: code)
            guard delayMs > 0 else {
                lastDownNs[code] = nowNs
                return Unmanaged.passUnretained(event)
            }
            let thresholdNs = UInt64(delayMs) * 1_000_000
            let gapUp = lastUpNs[code].map { nowNs >= $0 ? nowNs - $0 : UInt64.max } ?? UInt64.max
            let gapDown = lastDownNs[code].map { nowNs >= $0 ? nowNs - $0 : UInt64.max } ?? UInt64.max
            let gap = min(gapUp, gapDown)
            if gap < thresholdNs {
                suppressNextUp.insert(code)
                stats.totalBlocked += 1
                stats.byKey[code, default: 0] += 1
                stats.lastBlockedKey = code
                stats.lastBlockedGapMs = Int(gap / 1_000_000)
                onStatsChange?(stats)
                return nil
            }
            lastDownNs[code] = nowNs
        }
        return Unmanaged.passUnretained(event)
    }
}
#endif
