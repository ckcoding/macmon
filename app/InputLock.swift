// MacMon — 锁定千问输入法：当前输入法被切走时自动切回
//
// 三个触发点，互相兜底：
//   1. 系统「输入法已改变」通知（约 0.15 秒内切回）
//   2. 切换前台应用（macOS 会按应用/文档恢复各自的输入法）
//   3. 每 5 秒检查一次（密码框结束、输入法重启等收不到通知的情况）
//
// 不做的事：密码框等安全输入期间系统会强制用 ABC，此时不切换；
//          若有别的软件反复抢输入法，暂停一会儿再试，避免来回打架。
// 所有方法都在主线程调用（TIS 接口的要求），无需任何系统权限。
import AppKit
import Carbon

enum IL {
    static let enabled = "inputLockEnabled"   // 默认开启；没装千问输入法时不起作用
    static let parentID = "com.qianwen.inputmethod.desktopime"
    static let targetID = "com.qianwen.inputmethod.desktopime.pinyin"

    static func isEnabled(_ d: UserDefaults = .standard) -> Bool {
        d.object(forKey: enabled) == nil ? true : d.bool(forKey: enabled)
    }
}

enum InputLockState: Equatable {
    case off, active, secureInput, backingOff, notInstalled, failed
}

struct InputLockStatus: Equatable {
    var state: InputLockState = .off
    var restored = 0            // 本次运行切回的次数
}

final class InputLock: NSObject {
    private(set) var status = InputLockStatus()
    var onChange: ((InputLockStatus) -> Void)?
    var onLog: ((String) -> Void)?

    private var running = false
    private var timer: Timer?
    private var pending: DispatchWorkItem?
    private var recent: [TimeInterval] = []      // 最近的切回时刻，用于识别「打架」
    private var backoffUntil: TimeInterval = 0

    func reload() {
        if IL.isEnabled() { start() } else { stop() }
    }

    func stop() {
        guard running else { return }
        running = false
        DistributedNotificationCenter.default().removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        timer?.invalidate()
        timer = nil
        pending?.cancel()
        pending = nil
        recent.removeAll()
        backoffUntil = 0
        setState(.off)
        onLog?("⌨️ 已停止锁定千问输入法")
    }

    private func start() {
        guard !running else { check(); return }
        running = true
        // MacMon 一直在后台，必须要求立即投递，否则通知会被系统攒到激活时才送达
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(changed),
            name: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil, suspensionBehavior: .deliverImmediately)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(changed),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
        let t = Timer(timeInterval: 5, repeats: true) { [weak self] _ in self?.check() }
        t.tolerance = 1
        RunLoop.main.add(t, forMode: .common)
        timer = t
        onLog?("⌨️ 已开始锁定千问输入法")
        check()
    }

    /// 稍等一下再检查：让系统把应用切换 / 输入法切换做完，连续通知也只处理一次
    @objc private func changed() {
        pending?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.check() }
        pending = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: w)
    }

    private func check() {
        guard running else { return }
        let current = Self.currentID()
        if current == IL.targetID { setState(.active); return }
        if IsSecureEventInputEnabled() { setState(.secureInput); return }

        let now = ProcessInfo.processInfo.systemUptime
        if now < backoffUntil { setState(.backingOff); return }
        guard let target = Self.source(IL.targetID) else { setState(.notInstalled); return }

        recent = recent.filter { now - $0 < 10 }
        if recent.count >= 8 {
            recent.removeAll()
            backoffUntil = now + 15
            setState(.backingOff)
            onLog?("⚠️ 输入法 10 秒内被切走 8 次，可能有其他软件在抢，暂停 15 秒")
            return
        }
        recent.append(now)

        // 被系统从「已启用」列表移除时，先重新启用（输入法本体和拼音模式都要）
        if !Self.flag(target, kTISPropertyInputSourceIsEnabled) {
            if let parent = Self.source(IL.parentID) { TISEnableInputSource(parent) }
            TISEnableInputSource(target)
            onLog?("⌨️ 千问输入法已被系统停用，重新启用")
        }
        let err = TISSelectInputSource(target)
        guard err == noErr else {
            if status.state != .failed { onLog?("⚠️ 切回千问输入法失败（错误 \(err)）") }
            setState(.failed)
            return
        }
        status.restored += 1
        status.state = .active
        onChange?(status)
        let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "未知"
        onLog?("⌨️ 输入法被切到 \(current ?? "未知")，已切回千问（前台应用：\(front)）")
    }

    private func setState(_ s: InputLockState) {
        guard status.state != s else { return }
        status.state = s
        onChange?(status)
    }

    // MARK: TIS 封装

    private static func currentID() -> String? {
        guard let s = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let p = TISGetInputSourceProperty(s, kTISPropertyInputSourceID) else { return nil }
        return Unmanaged<CFString>.fromOpaque(p).takeUnretainedValue() as String
    }

    private static func source(_ id: String) -> TISInputSource? {
        let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
        return (TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource])?.first
    }

    private static func flag(_ s: TISInputSource, _ key: CFString) -> Bool {
        guard let p = TISGetInputSourceProperty(s, key) else { return false }
        return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(p).takeUnretainedValue())
    }
}
