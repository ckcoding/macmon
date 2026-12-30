// MacMon — SwiftUI 界面（菜单栏弹窗 + 监控窗口 + 设置）
//
// 开销控制：界面只在弹窗/窗口可见时才接收数据刷新；关闭后 SwiftUI 完全不参与计算。
import SwiftUI
import AppKit

// MARK: - 数据模型

struct History {
    static let cap = 60   // 60 × 3 秒 = 3 分钟
    var cpu: [Double] = []
    var mem: [Double] = []
    var netIn: [Double] = []
    var netOut: [Double] = []
    var ioR: [Double] = []
    var ioW: [Double] = []

    private static func push(_ a: inout [Double], _ v: Double) {
        a.append(v)
        if a.count > cap { a.removeFirst(a.count - cap) }
    }

    mutating func add(cpu c: Double, mem m: Double, net: NetSnap, io: DiskIOSnap) {
        Self.push(&cpu, c)
        Self.push(&mem, m)
        Self.push(&netIn, net.inRate)
        Self.push(&netOut, net.outRate)
        Self.push(&ioR, io.readRate)
        Self.push(&ioW, io.writeRate)
    }
}

struct SelfStats {
    var cpuPct: Double = 0
    var footprint: UInt64 = 0
    var tickMs: Double = 0
}

struct Snapshot {
    var cpu: CPUSnap?
    var mem: MemSnap?
    var load: (Double, Double, Double)?
    var cores: Int = ProcessInfo.processInfo.activeProcessorCount
    var net = NetSnap()
    var io = DiskIOSnap()
    var volumes: [Volume] = []
    var topCpu: [ProcCPU] = []
    var apps: [AppUsage] = []
    var history = History()
    var thermal: ProcessInfo.ThermalState = .nominal
    var thermalSnap = ThermalSnap()
    var fanStatus = FanControlStatus()
    var me = SelfStats()

    var busy: Double { cpu.map { 100 - $0.idle } ?? 0 }
    var memFrac: Double { mem.map { Double($0.used) / Double(max($0.total, 1)) } ?? 0 }
}

enum Health { case good, warn, bad }

extension Snapshot {
    /// 整体健康度 + 一句话说明
    var health: (Health, String) {
        if let m = mem, m.pressure == .critical { return (.bad, "内存严重不足，系统正在卡顿") }
        if busy >= 90 { return (.bad, "CPU 满载") }
        let realOverheat = fanStatus.msrActive
            ? (thermal == .critical || (thermalSnap.cpuTemp ?? 0) >= 95)
            : (thermal == .critical || thermal == .serious || thermalSnap.isThrottling)
        if realOverheat { return (.bad, "机器过热，正在降频") }
        if thermalSnap.schedulerLimit < 100 { return (.warn, "内核限流 \(thermalSnap.schedulerLimit)%（底壳偏热）") }
        if let m = mem, m.pressure == .warning { return (.warn, "内存压力较大") }
        if busy >= 70 { return (.warn, "CPU 繁忙") }
        if let m = mem, m.swapTotal > 0, Double(m.swapUsed) / Double(m.swapTotal) > 0.8 { return (.warn, "Swap 偏高") }
        if volumes.contains(where: { $0.root && $0.free < 10 << 30 }) { return (.warn, "磁盘空间不足") }
        return (.good, "一切正常")
    }
}

/// 反查 IP 对应的域名。getnameinfo 可能卡几十秒，所以：后台并发队列、最多 4 个同时进行、
/// 名额满了直接跳过（下次刷新再试）、结果缓存。界面永远只读缓存，绝不等待。
final class HostResolver: ObservableObject {
    @Published private(set) var version = 0
    private var cache: [String: String] = [:]   // ip → 域名（"" = 查不到）
    private var inflight = Set<String>()
    private let q = DispatchQueue(label: "com.ck.macmon.dns", qos: .utility, attributes: .concurrent)
    private let slots = DispatchSemaphore(value: 4)

    static func isProxyFakeIP(_ ip: String) -> Bool { ip.hasPrefix("198.18.") || ip.hasPrefix("198.19.") }

    static func isPrivate(_ ip: String) -> Bool {
        if ip.hasPrefix("10.") || ip.hasPrefix("192.168.") || ip.hasPrefix("127.") || ip.hasPrefix("169.254.")
            || ip == "::1" || ip.lowercased().hasPrefix("fe80") || ip.lowercased().hasPrefix("fd") { return true }
        if ip.hasPrefix("172."), let second = Int(ip.split(separator: ".").dropFirst().first ?? ""), (16...31).contains(second) { return true }
        return false
    }

    func host(_ ip: String) -> String? {
        _ = version
        if let h = cache[ip] { return h.isEmpty ? nil : h }
        if ip.isEmpty || Self.isProxyFakeIP(ip) || Self.isPrivate(ip) { cache[ip] = ""; return nil }
        guard !inflight.contains(ip), slots.wait(timeout: .now()) == .success else { return nil }
        inflight.insert(ip)
        q.async { [weak self] in
            let h = Self.reverse(ip)
            self?.slots.signal()
            DispatchQueue.main.async {
                guard let self = self else { return }
                if self.cache.count > 4000 { self.cache.removeAll() }
                self.cache[ip] = h ?? ""
                self.inflight.remove(ip)
                self.version &+= 1
            }
        }
        return nil
    }

    private static func reverse(_ ip: String) -> String? {
        var hints = addrinfo(ai_flags: AI_NUMERICHOST, ai_family: AF_UNSPEC, ai_socktype: 0, ai_protocol: 0,
                             ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(ip, nil, &hints, &res) == 0, let ai = res else { return nil }
        defer { freeaddrinfo(res) }
        var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(ai.pointee.ai_addr, ai.pointee.ai_addrlen, &buf, socklen_t(buf.count), nil, 0, NI_NAMEREQD) == 0 else { return nil }
        return String(cString: buf)
    }
}

final class Model: ObservableObject {
    @Published var snap = Snapshot()
    @Published var paused = false
    @Published var agentOn = false
    @Published var fanAuthorized = false
    @Published var sipKextAllowed = false
    @Published var msrDriverInstalled = false
    @Published var perfLockOn = false
    #if arch(x86_64)
    @Published var kbGuardOn = false
    @Published var kbAccessibilityTrusted = false
    @Published var kbStats = KBStats()
    #endif
    @Published var inputLock = InputLockStatus()
    @Published private var iconTick = 0

    /// 由 AppDelegate 注入的动作
    var terminate: (String, String, [pid_t]) -> Void = { _, _, _ in }
    /// 正在结束中的应用/进程 ID（行内显示“正在结束…”）
    @Published var killing: Set<String> = []
    /// 底部的轻提示（几秒后自动消失）
    @Published var toast: Toast?

    struct Toast: Equatable {
        let id = UUID()
        let text: String
        let ok: Bool
    }

    func showToast(_ text: String, ok: Bool) {
        let t = Toast(text: text, ok: ok)
        toast = t
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            if self?.toast == t { self?.toast = nil }
        }
    }
    var openWindow: () -> Void = {}
    var openSettings: () -> Void = {}
    var openFanSettings: () -> Void = {}
    var refreshStatusBar: () -> Void = {}
    var togglePause: () -> Void = {}
    var togglePerfLock: () -> Void = {}
    var toggleAgent: () -> Void = {}
    var authorizeFan: () -> Void = {}
    var revokeFan: () -> Void = {}
    var restoreFanAuto: () -> Void = {}
    var testFanMax: () -> Void = {}
    var installMSRDriver: () -> Void = {}
    var removeMSRDriver: () -> Void = {}
    var openVoltageShiftDownload: () -> Void = {}
    #if arch(x86_64)
    var toggleKBGuard: () -> Void = {}
    var reloadKBGuard: () -> Void = {}
    var requestKBAccessibility: () -> Void = {}
    var resetKBStats: () -> Void = {}
    #endif
    var toggleInputLock: () -> Void = {}
    var testNotify: () -> Void = {}
    var revealLog: () -> Void = {}
    var quit: () -> Void = {}

    let dns = HostResolver()
    /// 连接明细在独立后台队列读取，不占用采样队列和主线程
    let connQ = DispatchQueue(label: "com.ck.macmon.conns", qos: .userInitiated)
    func loadConns(_ pids: [pid_t]) async -> [Conn] {
        await withCheckedContinuation { c in connQ.async { c.resume(returning: connDetails(pids)) } }
    }

    // —— 应用图标：后台加载 + 缓存，绝不在主线程读磁盘 ——
    private var icons: [String: NSImage] = [:]
    private var loading = Set<String>()
    private let iconQ = DispatchQueue(label: "com.ck.macmon.icons", qos: .utility)

    func icon(_ path: String?) -> NSImage? {
        _ = iconTick
        guard let p = path else { return nil }
        if let i = icons[p] { return i }
        if !loading.contains(p) {
            loading.insert(p)
            iconQ.async { [weak self] in
                let img = NSWorkspace.shared.icon(forFile: p)
                img.size = NSSize(width: 32, height: 32)
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    if self.icons.count > 300 {
                        self.icons.removeAll()
                        self.loading.removeAll()
                    }
                    self.icons[p] = img
                    self.loading.remove(p)
                    self.iconTick &+= 1
                }
            }
        }
        return nil
    }
}

// MARK: - 配色

extension Health {
    var color: Color {
        switch self {
        case .good: return .green
        case .warn: return .orange
        case .bad: return .red
        }
    }
}

func levelColor(_ v: Double, warn: Double, bad: Double, base: Color) -> Color {
    v >= bad ? .red : (v >= warn ? .orange : base)
}

extension Pressure {
    var label: String {
        switch self {
        case .normal: return "正常"
        case .warning: return "警告"
        case .critical: return "严重"
        }
    }
    var color: Color {
        switch self {
        case .normal: return .green
        case .warning: return .orange
        case .critical: return .red
        }
    }
}

// MARK: - 基础组件

struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.06)))
    }
}

struct CardHeader: View {
    let symbol: String
    let title: String
    let tint: Color
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold)).foregroundStyle(tint)
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
    }
}

struct Ring: View {
    let value: Double
    let tint: Color
    var line: CGFloat = 5
    var body: some View {
        ZStack {
            Circle().stroke(tint.opacity(0.16), lineWidth: line)
            Circle()
                .trim(from: 0, to: max(0.001, min(1, value)))
                .stroke(tint, style: StrokeStyle(lineWidth: line, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
    }
}

/// 折线 + 渐变填充，可叠加多条（共享纵轴）
struct Sparkline: View {
    let series: [([Double], Color)]
    var fixedMax: Double? = nil

    var body: some View {
        GeometryReader { g in
            let mx = fixedMax ?? max(series.flatMap { $0.0 }.max() ?? 0, 1e-9)
            ZStack {
                ForEach(series.indices, id: \.self) { i in
                    let (data, tint) = series[i]
                    area(data, mx, g.size).fill(LinearGradient(colors: [tint.opacity(0.28), tint.opacity(0.02)],
                                                               startPoint: .top, endPoint: .bottom))
                    line(data, mx, g.size).stroke(tint, style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
                }
            }
        }
    }

    private func pts(_ d: [Double], _ mx: Double, _ s: CGSize) -> [CGPoint] {
        let n = History.cap
        let start = n - d.count
        return d.enumerated().map { i, v in
            CGPoint(x: s.width * CGFloat(start + i) / CGFloat(n - 1),
                    y: s.height * (1 - CGFloat(min(v / mx, 1))) )
        }
    }

    private func line(_ d: [Double], _ mx: Double, _ s: CGSize) -> Path {
        Path { p in
            let ps = pts(d, mx, s)
            guard let f = ps.first else { return }
            p.move(to: f)
            ps.dropFirst().forEach { p.addLine(to: $0) }
        }
    }

    private func area(_ d: [Double], _ mx: Double, _ s: CGSize) -> Path {
        Path { p in
            let ps = pts(d, mx, s)
            guard let f = ps.first, let l = ps.last else { return }
            p.move(to: CGPoint(x: f.x, y: s.height))
            ps.forEach { p.addLine(to: $0) }
            p.addLine(to: CGPoint(x: l.x, y: s.height))
            p.closeSubpath()
        }
    }
}

struct Bar: View {
    let value: Double
    let tint: Color
    var height: CGFloat = 6
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule().fill(tint).frame(width: max(height, g.size.width * CGFloat(min(1, max(0, value)))))
            }
        }
        .frame(height: height)
    }
}

struct AppIcon: View {
    @ObservedObject var m: Model
    let path: String?
    var size: CGFloat = 20
    var body: some View {
        if let img = m.icon(path) {
            Image(nsImage: img).resizable().frame(width: size, height: size)
        } else {
            RoundedRectangle(cornerRadius: size * 0.23, style: .continuous)
                .fill(Color.secondary.opacity(0.18))
                .frame(width: size, height: size)
                .overlay(Image(systemName: "gearshape.fill").font(.system(size: size * 0.5)).foregroundStyle(.secondary))
        }
    }
}

// MARK: - 指标卡片

struct CPUCard: View {
    let s: Snapshot
    var tall = false
    var body: some View {
        let tint = levelColor(s.busy, warn: 70, bad: 90, base: .blue)
        Card {
            VStack(alignment: .leading, spacing: 8) {
                CardHeader(symbol: "cpu", title: "CPU", tint: tint)
                HStack(spacing: 10) {
                    ZStack {
                        Ring(value: s.busy / 100, tint: tint)
                        Text("\(Int(s.busy.rounded()))").font(.system(size: 13, weight: .semibold, design: .rounded)).monospacedDigit()
                    }
                    .frame(width: 40, height: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(format: "用户 %.0f%%", s.cpu?.user ?? 0))
                        Text(String(format: "系统 %.0f%%", s.cpu?.sys ?? 0))
                        if let l = s.load { Text(String(format: "负载 %.1f", l.0)) }
                    }
                    .font(.system(size: 10.5)).foregroundStyle(.secondary).monospacedDigit()
                }
                if tall, let per = s.cpu?.perCore, !per.isEmpty {
                    HStack(alignment: .bottom, spacing: 3) {
                        ForEach(per.indices, id: \.self) { i in
                            GeometryReader { g in
                                VStack(spacing: 0) {
                                    Spacer(minLength: 0)
                                    RoundedRectangle(cornerRadius: 2)
                                        .fill(levelColor(per[i], warn: 70, bad: 90, base: .blue).gradient)
                                        .frame(height: max(2, g.size.height * per[i] / 100))
                                }
                            }
                            .background(RoundedRectangle(cornerRadius: 2).fill(Color.primary.opacity(0.06)))
                        }
                    }
                    .frame(height: 28)
                    .help("每个核心的占用")
                }
                Sparkline(series: [(s.history.cpu, tint)], fixedMax: 100).frame(height: tall ? 46 : 28)
            }
        }
    }
}

struct MemCard: View {
    let s: Snapshot
    var tall = false
    var body: some View {
        let p = s.mem?.pressure ?? .normal
        let tint: Color = p == .normal ? .green : p.color
        Card {
            VStack(alignment: .leading, spacing: 8) {
                CardHeader(symbol: "memorychip", title: "内存", tint: tint)
                HStack(spacing: 10) {
                    ZStack {
                        Ring(value: s.memFrac, tint: tint)
                        Text("\(Int((s.memFrac * 100).rounded()))").font(.system(size: 13, weight: .semibold, design: .rounded)).monospacedDigit()
                    }
                    .frame(width: 40, height: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        if let m = s.mem {
                            Text("\(bytes(m.used)) / \(bytes(m.total))")
                            HStack(spacing: 3) {
                                Circle().fill(p.color).frame(width: 6, height: 6)
                                Text("压力\(p.label)")
                            }
                            if m.swapTotal > 0 { Text("Swap \(bytes(m.swapUsed))") }
                        }
                    }
                    .font(.system(size: 10.5)).foregroundStyle(.secondary).monospacedDigit()
                }
                if tall, let m = s.mem { MemBreakdown(m: m) }
                Sparkline(series: [(s.history.mem, tint)], fixedMax: 100).frame(height: tall ? 46 : 28)
            }
        }
    }
}

/// 类似「关于本机 → 储存空间」的分段条
struct MemBreakdown: View {
    let m: MemSnap
    var body: some View {
        let parts: [(String, UInt64, Color)] = [
            ("App", m.app, .green), ("联动", m.wired, .orange), ("压缩", m.compressed, .purple), ("缓存", m.cached, .gray.opacity(0.6)),
        ]
        let total = Double(max(m.total, 1))
        VStack(alignment: .leading, spacing: 5) {
            GeometryReader { g in
                HStack(spacing: 1.5) {
                    ForEach(parts.indices, id: \.self) { i in
                        Rectangle().fill(parts[i].2).frame(width: max(0, g.size.width * Double(parts[i].1) / total - 1.5))
                    }
                    Spacer(minLength: 0)
                }
                .clipShape(Capsule())
                .background(Capsule().fill(Color.primary.opacity(0.08)))
            }
            .frame(height: 7)
            HStack(spacing: 8) {
                ForEach(parts.indices, id: \.self) { i in
                    HStack(spacing: 3) {
                        Circle().fill(parts[i].2).frame(width: 6, height: 6)
                        Text("\(parts[i].0) \(bytes(parts[i].1))")
                    }
                }
            }
            .font(.system(size: 9.5)).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

struct DualRateCard: View {
    let symbol: String
    let title: String
    let aLabel: String, a: Double, aColor: Color, aHist: [Double]
    let bLabel: String, b: Double, bColor: Color, bHist: [Double]
    var tall = false
    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                CardHeader(symbol: symbol, title: title, tint: aColor)
                VStack(alignment: .leading, spacing: 3) {
                    rateLine(aLabel, a, aColor)
                    rateLine(bLabel, b, bColor)
                }
                .frame(height: 40, alignment: .center)
                Sparkline(series: [(aHist, aColor), (bHist, bColor)]).frame(height: tall ? 46 : 28)
            }
        }
    }

    private func rateLine(_ l: String, _ v: Double, _ c: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: l).font(.system(size: 10, weight: .bold)).foregroundStyle(c).frame(width: 12)
            Text(rate(v)).font(.system(size: 13, weight: .semibold, design: .rounded)).monospacedDigit()
        }
    }
}

func netCard(_ s: Snapshot, tall: Bool = false) -> DualRateCard {
    DualRateCard(symbol: "network", title: "网络",
                 aLabel: "arrow.down", a: s.net.inRate, aColor: .blue, aHist: s.history.netIn,
                 bLabel: "arrow.up", b: s.net.outRate, bColor: .orange, bHist: s.history.netOut, tall: tall)
}

func ioCard(_ s: Snapshot, tall: Bool = false) -> DualRateCard {
    DualRateCard(symbol: "internaldrive", title: "磁盘读写",
                 aLabel: "arrow.down.doc", a: s.io.readRate, aColor: .teal, aHist: s.history.ioR,
                 bLabel: "square.and.pencil", b: s.io.writeRate, bColor: .pink, bHist: s.history.ioW, tall: tall)
}

struct ThermalFanBar: View {
    @ObservedObject var m: Model
    @State private var hover = false

    var body: some View {
        let t = m.snap.thermalSnap
        let fs = m.snap.fanStatus
        if t.cpuTemp != nil || t.hasFans || t.isLimited || m.perfLockOn {
            Card {
                HStack(spacing: 8) {
                    Button { m.openFanSettings() } label: {
                        HStack(spacing: 8) {
                            if let temp = t.cpuTemp {
                                let tempColor = levelColor(temp, warn: 75, bad: 88, base: .primary)
                                HStack(spacing: 4) {
                                    Image(systemName: "thermometer.medium")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(temp >= 75 ? tempColor : .orange)
                                    Text(String(format: "%.0f°C", temp))
                                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                                        .foregroundStyle(tempColor)
                                        .monospacedDigit()
                                }
                                .help("CPU 温度")
                            }
                            if t.isThrottling {
                                if fs.msrActive {
                                    if t.schedulerLimit < 100 {
                                        Text("内核限流 \(t.schedulerLimit)%")
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(.orange)
                                            .padding(.horizontal, 5).padding(.vertical, 1.5)
                                            .background(Color.orange.opacity(0.14), in: Capsule())
                                            .help("CPU 主频已由 MSR 保住，但底壳偏热触发 kernel_task 抢占时间片（建议电源线换插右侧口/垫高散热）")
                                    } else {
                                        Text("已拦截降频")
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(.green)
                                            .padding(.horizontal, 5).padding(.vertical, 1.5)
                                            .background(Color.green.opacity(0.14), in: Capsule())
                                            .help("系统请求限速 \(t.speedLimit)%，已由硬件 MSR 拦截保持满频")
                                    }
                                } else {
                                    Text(t.speedLimit < 100 ? "降频 \(t.speedLimit)%" : "降频中")
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(.red)
                                        .padding(.horizontal, 5).padding(.vertical, 1.5)
                                        .background(Color.red.opacity(0.14), in: Capsule())
                                }
                            } else if t.lowPowerMode {
                                Text("低电量")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.orange)
                                    .padding(.horizontal, 5).padding(.vertical, 1.5)
                                    .background(Color.orange.opacity(0.14), in: Capsule())
                            }
                            if t.hasFans {
                                HStack(spacing: 4) {
                                    Image(systemName: "fan")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(fs.active ? Color.accentColor : .secondary)
                                    Text(fanRPMText(t.fans))
                                        .font(.system(size: 11.5, weight: .medium, design: .rounded))
                                        .foregroundStyle(.primary)
                                        .monospacedDigit()
                                }
                                .help(t.fans.map { String(format: "风扇 %d：%.0f / %.0f RPM（%d%%）", $0.index + 1, $0.currentRPM, $0.maxRPM, $0.pct) }.joined(separator: "\n"))
                            }
                            Spacer(minLength: 2)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .help("点击打开锁频与风扇设置")

                    Button { m.togglePerfLock() } label: {
                        HStack(spacing: 3) {
                            Image(systemName: m.perfLockOn ? "bolt.fill" : "bolt")
                                .font(.system(size: 9.5, weight: .semibold))
                            Text(m.perfLockOn ? "防降频中" : "防降频")
                                .font(.system(size: 10, weight: .medium))
                        }
                        .foregroundStyle(m.perfLockOn ? .white : .secondary)
                        .padding(.horizontal, 7).padding(.vertical, 2.5)
                        .background(m.perfLockOn ? Color.orange : Color.secondary.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .help(m.perfLockOn ? "点击关闭防降频" : "一键开启防降频（高温不降频，空闲照常省电）")
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(m.perfLockOn ? Color.orange.opacity(0.45) : (hover ? Color.accentColor.opacity(0.35) : .clear)))
            .onHover { hover = $0 }
        }
    }

    private func fanRPMText(_ fans: [FanInfo]) -> String {
        if fans.count == 1 {
            return String(format: "%.0f RPM", fans[0].currentRPM)
        }
        return fans.map { String(format: "%.0f", $0.currentRPM) }.joined(separator: " / ") + " RPM"
    }
}

// MARK: - 存储

struct VolumesView: View {
    let vols: [Volume]
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("存储")
            Card {
                VStack(spacing: 10) {
                    ForEach(vols) { v in VolumeRow(v: v) }
                    if vols.isEmpty { Text("没有可显示的磁盘").font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
    }
}

struct VolumeRow: View {
    let v: Volume
    var body: some View {
        let tint = levelColor(v.usedFraction * 100, warn: 85, bad: 95, base: .accentColor)
        HStack(spacing: 10) {
            Image(systemName: v.root ? "internaldrive.fill" : (v.local ? "externaldrive.fill" : "server.rack"))
                .font(.system(size: 16)).foregroundStyle(.secondary).frame(width: 22)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(v.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                    if !v.local {
                        Text("网络").font(.system(size: 9, weight: .medium)).padding(.horizontal, 4).padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.15), in: Capsule())
                    }
                    Spacer()
                    Text("可用 \(bytes(v.free))").font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()
                }
                Bar(value: v.usedFraction, tint: tint, height: 5)
                Text("共 \(bytes(v.total)) · \(v.fsType.uppercased())").font(.system(size: 9.5)).foregroundStyle(.tertiary)
            }
        }
        .help(v.mount)
    }
}

// MARK: - 应用 / 进程排行

enum SortKey: String, CaseIterable, Identifiable {
    case cpu = "CPU", mem = "内存", disk = "磁盘", conn = "连接"
    var id: String { rawValue }
}

struct RowItem: Identifiable {
    let id: String
    let name: String
    let path: String?
    let count: Int
    let pid: pid_t
    let pct: Double
    let mem: UInt64
    let disk: Double
    let conns: Int
    let listens: Int
    let pids: [pid_t]
    var isApp: Bool = true
}

func items(_ s: Snapshot, byApp: Bool, sort: SortKey, limit: Int, query: String = "") -> [RowItem] {
    var rows: [RowItem]
    if byApp {
        rows = s.apps.map { RowItem(id: $0.name, name: $0.name, path: $0.appPath, count: $0.pids.count,
                                    pid: $0.mainPid, pct: $0.pct, mem: $0.mem, disk: $0.diskRate,
                                    conns: $0.conns, listens: $0.listens, pids: $0.pids, isApp: true) }
    } else {
        rows = s.topCpu.map { RowItem(id: "\($0.p.pid)", name: $0.p.name, path: $0.p.appPath, count: 1,
                                      pid: $0.p.pid, pct: $0.pct, mem: $0.p.mem, disk: $0.diskRate,
                                      conns: $0.conns, listens: $0.listens, pids: [$0.p.pid], isApp: false) }
    }
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    if !q.isEmpty {
        rows = rows.filter {
            $0.name.localizedCaseInsensitiveContains(q)
                || String($0.pid).contains(q)
                || $0.pids.contains { String($0) == q }
        }
    }
    switch sort {
    case .cpu: rows.sort { $0.pct > $1.pct }
    case .mem: rows.sort { $0.mem > $1.mem }
    case .disk: rows.sort { $0.disk > $1.disk }
    case .conn: rows.sort { ($0.conns, $0.listens) > ($1.conns, $1.listens) }
    }
    return Array(rows.prefix(limit))
}

struct AppRow: View {
    @ObservedObject var m: Model
    let r: RowItem
    let sort: SortKey
    var wide = false
    @State private var hover = false
    @State private var showConns = false
    @State private var confirming = false

    init(m: Model, r: RowItem, sort: SortKey, wide: Bool = false, previewConfirming: Bool = false) {
        self.m = m; self.r = r; self.sort = sort; self.wide = wide
        _confirming = State(initialValue: previewConfirming)
    }

    var body: some View {
        HStack(spacing: 8) {
            AppIcon(m: m, path: r.path, size: wide ? 20 : 18)
            Text(r.name).font(.system(size: 12)).lineLimit(1).truncationMode(.tail)
            if r.count > 1 {
                Text("×\(r.count)").font(.system(size: 9.5, weight: .medium)).foregroundStyle(.secondary)
                    .padding(.horizontal, 4).padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.12), in: Capsule())
            }
            Spacer(minLength: 6)
            if m.killing.contains(r.id) {
                ProgressView().controlSize(.small).scaleEffect(0.8)
                Text("正在结束…").font(.system(size: 11.5)).foregroundStyle(.secondary)
            } else if confirming {
                Text(r.count > 1 ? "结束全部 \(r.count) 个进程？" : "结束？")
                    .font(.system(size: 11.5, weight: .medium)).foregroundStyle(.red)
                    .lineLimit(1).fixedSize()
                Button("取消") { confirming = false }
                    .controlSize(.small)
                    .keyboardShortcut(.cancelAction)
                Button("结束") {
                    confirming = false
                    m.terminate(r.id, r.name, r.pids)
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .tint(.red)
            } else {
            if wide {
                Group {
                    Text(r.count > 1 ? "\(r.count) 个" : String(r.pid)).frame(width: 60, alignment: .trailing).foregroundStyle(.secondary)
                    Text(String(format: "%.1f%%", r.pct)).frame(width: 64, alignment: .trailing)
                        .foregroundStyle(sort == .cpu ? .primary : .secondary)
                    Text(bytes(r.mem)).frame(width: 72, alignment: .trailing)
                        .foregroundStyle(sort == .mem ? .primary : .secondary)
                    Text(rate(r.disk)).frame(width: 80, alignment: .trailing)
                        .foregroundStyle(sort == .disk ? .primary : .secondary)
                    Text(r.conns > 0 ? "\(r.conns)" : "–").frame(width: 46, alignment: .trailing)
                        .foregroundStyle(sort == .conn ? .primary : .secondary)
                }
                .font(.system(size: 11.5)).monospacedDigit()
            } else {
                Text(value).font(.system(size: 11.5, weight: .medium)).monospacedDigit()
                    .foregroundStyle(valueColor)
            }
            Button { showConns.toggle() } label: {
                Image(systemName: "network").font(.system(size: 12))
                    .foregroundStyle(hover || showConns ? Color.accentColor : Color.secondary.opacity(0.0))
            }
            .buttonStyle(.plain)
            .help("查看 \(r.name) 的网络连接")
            .disabled(!(hover || showConns))
            .popover(isPresented: $showConns, arrowEdge: .trailing) {
                ConnectionsView(m: m, dns: m.dns, name: r.name, path: r.path, pids: r.pids, appName: r.isApp ? r.name : nil)
            }
            Button { confirming = true } label: {
                Image(systemName: "xmark.circle.fill").font(.system(size: 13))
                    .foregroundStyle(hover ? Color.red.opacity(0.85) : Color.secondary.opacity(0.0))
            }
            .buttonStyle(.plain)
            .help(r.count > 1 ? "结束 \(r.name) 的全部 \(r.count) 个进程" : "结束 \(r.name)")
            .disabled(!hover)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, wide ? 5 : 4)
        .background(confirming ? Color.red.opacity(0.10) : (hover ? Color.primary.opacity(0.06) : .clear),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.15), value: confirming)
        .task(id: confirming) {
            // 6 秒没点就自动取消，避免误触留着一个“待确认”状态
            guard confirming else { return }
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            confirming = false
        }
    }

    private var value: String {
        switch sort {
        case .cpu: return String(format: "%.1f%%", r.pct)
        case .mem: return bytes(r.mem)
        case .disk: return rate(r.disk)
        case .conn: return r.conns > 0 ? "\(r.conns) 个连接" : (r.listens > 0 ? "监听 \(r.listens)" : "–")
        }
    }

    private var valueColor: Color {
        switch sort {
        case .cpu: return r.pct >= 100 ? .red : (r.pct >= 50 ? .orange : .primary)
        case .mem: return r.mem >= 2 << 30 ? .red : (r.mem >= 1 << 30 ? .orange : .primary)
        case .disk: return r.disk >= 50 * 1048576 ? .orange : .primary
        case .conn: return r.conns >= 500 ? .red : (r.conns >= 100 ? .orange : .primary)
        }
    }
}

struct SectionTitle: View {
    let t: String
    init(_ t: String) { self.t = t }
    var body: some View {
        Text(t).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary).padding(.leading, 2)
    }
}

// MARK: - 顶部 / 底部

struct HeaderView: View {
    let s: Snapshot
    let paused: Bool
    var body: some View {
        let (h, msg) = s.health
        HStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable().interpolation(.high)
                .frame(width: 36, height: 36)
                .padding(-3)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text("MacMon").font(.system(size: 14, weight: .semibold))
                    Text("v\(VERSION) · \(ARCH_LABEL)")
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                }
                Text(paused ? "监控已暂停" : msg).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer()
            if s.thermal != .nominal {
                Label(s.thermal == .fair ? "微热" : "过热", systemImage: "thermometer.medium")
                    .font(.system(size: 10.5, weight: .medium)).foregroundStyle(s.thermal == .fair ? .orange : .red)
            }
            HStack(spacing: 4) {
                Circle().fill(paused ? Color.gray : h.color).frame(width: 7, height: 7)
                Text(paused ? "已暂停" : (h == .good ? "良好" : h == .warn ? "注意" : "紧张"))
            }
            .font(.system(size: 11, weight: .medium))
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background((paused ? Color.gray : h.color).opacity(0.14), in: Capsule())
        }
    }
}

struct ToastView: View {
    let t: Model.Toast
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: t.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(t.ok ? .green : .orange)
            Text(t.text).font(.system(size: 11.5)).lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background((t.ok ? Color.green : Color.orange).opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

struct FooterView: View {
    @ObservedObject var m: Model
    var showWindowButton = true
    var body: some View {
        VStack(spacing: 8) {
        if let t = m.toast { ToastView(t: t) }
        HStack(spacing: 12) {
            Text(String(format: "MacMon 自身 %.1f%% CPU · %@ · 采样 %.1f ms", m.snap.me.cpuPct, bytes(m.snap.me.footprint), m.snap.me.tickMs))
                .font(.system(size: 10)).foregroundStyle(.tertiary).monospacedDigit()
                .help("看门狗守护中：MacMon 自身卡住超过 20 秒会自动重启")
            Spacer()
            if showWindowButton {
                Button { m.openWindow() } label: { Image(systemName: "macwindow") }.help("打开监控窗口")
            }
            Button { m.openSettings() } label: { Image(systemName: "gearshape") }.help("设置")
            Menu {
                Button(m.paused ? "恢复监控" : "暂停监控") { m.togglePause() }
                Toggle("守护模式（开机自启 + 卡死自动重启）", isOn: Binding(get: { m.agentOn }, set: { _ in m.toggleAgent() }))
                Divider()
                Button("发送测试通知") { m.testNotify() }
                Button("在访达中显示日志") { m.revealLog() }
                Divider()
                Button("退出 MacMon") { m.quit() }
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .buttonStyle(.borderless)
        .font(.system(size: 13))
        .foregroundStyle(.secondary)
        }
        .animation(.easeOut(duration: 0.2), value: m.toast)
    }
}

// MARK: - 菜单栏弹窗

struct PopoverView: View {
    @ObservedObject var m: Model
    @AppStorage("popoverSort") private var sortRaw = SortKey.cpu.rawValue

    var body: some View {
        let s = m.snap
        let sort = SortKey(rawValue: sortRaw) ?? .cpu
        VStack(alignment: .leading, spacing: 12) {
            HeaderView(s: s, paused: m.paused)
            Grid(horizontalSpacing: 10, verticalSpacing: 10) {
                GridRow { CPUCard(s: s); MemCard(s: s) }
                GridRow { netCard(s); ioCard(s) }
            }
            ThermalFanBar(m: m)
            VolumesView(vols: s.volumes)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    SectionTitle("应用")
                    Spacer()
                    Picker("", selection: $sortRaw) {
                        ForEach(SortKey.allCases) { Text($0.rawValue).tag($0.rawValue) }
                    }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 200).controlSize(.small)
                }
                Card {
                    let rows = items(s, byApp: true, sort: sort, limit: 6)
                    VStack(spacing: 0) {
                        if rows.isEmpty {
                            Text("正在采集数据…").font(.system(size: 11.5)).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity).padding(.vertical, 14)
                        } else {
                            ForEach(rows) { AppRow(m: m, r: $0, sort: sort) }
                        }
                    }
                    .padding(-6)
                }
            }
            Divider().opacity(0.5)
            FooterView(m: m)
        }
        .padding(14)
        .frame(width: 400)
    }
}

// MARK: - 监控窗口

struct DashboardView: View {
    @ObservedObject var m: Model
    @AppStorage("dashSort") private var sortRaw = SortKey.cpu.rawValue
    @AppStorage("dashByApp") private var byApp = true
    @State private var query = ""

    var body: some View {
        let s = m.snap
        let sort = SortKey(rawValue: sortRaw) ?? .cpu
        let rows = items(s, byApp: byApp, sort: sort, limit: query.isEmpty ? 40 : 100, query: query)
        VStack(alignment: .leading, spacing: 14) {
            HeaderView(s: s, paused: m.paused)
            Grid(horizontalSpacing: 12, verticalSpacing: 12) {
                GridRow { CPUCard(s: s, tall: true); MemCard(s: s, tall: true) }
                GridRow { netCard(s, tall: true); ioCard(s, tall: true) }
            }
            ThermalFanBar(m: m)
            HStack(alignment: .top, spacing: 12) {
                VolumesView(vols: s.volumes).frame(width: 300)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Picker("", selection: $byApp) {
                            Text("应用").tag(true)
                            Text("进程").tag(false)
                        }
                        .pickerStyle(.segmented).labelsHidden().frame(width: 110).controlSize(.small)
                        HStack(spacing: 4) {
                            Image(systemName: "magnifyingglass").font(.system(size: 10.5)).foregroundStyle(.secondary)
                            TextField("搜索名称或 PID", text: $query)
                                .textFieldStyle(.plain)
                                .font(.system(size: 11.5))
                            if !query.isEmpty {
                                Button { query = "" } label: {
                                    Image(systemName: "xmark.circle.fill").font(.system(size: 11)).foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 7).padding(.vertical, 3.5)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .frame(maxWidth: 180)
                        Spacer()
                        Picker("", selection: $sortRaw) {
                            ForEach(SortKey.allCases) { Text("按\($0.rawValue)").tag($0.rawValue) }
                        }
                        .pickerStyle(.segmented).labelsHidden().frame(width: 240).controlSize(.small)
                    }
                    Card {
                        VStack(spacing: 0) {
                            HStack(spacing: 8) {
                                Text("名称").padding(.leading, 30)
                                Spacer()
                                Text(byApp ? "进程" : "PID").frame(width: 60, alignment: .trailing)
                                Text("CPU").frame(width: 64, alignment: .trailing)
                                Text("内存").frame(width: 72, alignment: .trailing)
                                Text("磁盘").frame(width: 80, alignment: .trailing)
                                Text("连接").frame(width: 46, alignment: .trailing)
                                Color.clear.frame(width: 12, height: 1)
                                Color.clear.frame(width: 13, height: 1)
                            }
                            .font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                            .padding(.horizontal, 8).padding(.bottom, 4)
                            Divider().opacity(0.5)
                            ScrollView {
                                if rows.isEmpty {
                                    Text(query.isEmpty ? "正在采集数据…" : "没有匹配的\(byApp ? "应用" : "进程")")
                                        .font(.system(size: 12)).foregroundStyle(.secondary)
                                        .frame(maxWidth: .infinity).padding(.vertical, 28)
                                } else {
                                    LazyVStack(spacing: 0) {
                                        ForEach(rows) {
                                            AppRow(m: m, r: $0, sort: sort, wide: true)
                                        }
                                    }
                                }
                            }
                        }
                        .padding(-6)
                    }
                }
            }
            .frame(maxHeight: .infinity)
            FooterView(m: m, showWindowButton: false)
        }
        .padding(18)
        .padding(.top, 14)
        .frame(minWidth: 900, minHeight: 760)
        .background(VisualEffect().ignoresSafeArea())
    }
}

struct VisualEffect: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .sidebar
        v.blendingMode = .behindWindow
        v.state = .followsWindowActiveState
        return v
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

// MARK: - 设置（工具栏标签页：提醒 / 自动处理 / 通用；每页独立滚动）

/// 统一的数字设置行：左标签，右侧输入框 + 单位（单位列等宽，所有输入框对齐）
struct NumberRow: View {
    let label: String
    @Binding var value: Double
    let unit: String
    var body: some View {
        LabeledContent(label) {
            HStack(spacing: 6) {
                TextField("", value: $value, format: .number)
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 70)
                Text(unit).foregroundStyle(.secondary).frame(width: 34, alignment: .leading)
            }
        }
    }
}

struct SectionNote: View {
    let text: String
    init(_ t: String) { text = t }
    var body: some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct AlertSettingsView: View {
    @AppStorage(K.cpu) private var cpu = 85.0
    @AppStorage(K.cpuSustainSec) private var cpuSec = 30.0
    @AppStorage(K.mem) private var mem = 92.0
    @AppStorage(K.availMB) private var avail = 200.0
    @AppStorage(K.swapGrowMB) private var swap = 512.0
    @AppStorage(K.diskMinGB) private var diskMinGB = 10.0
    @AppStorage(K.procCpu) private var procCpu = 60.0
    @AppStorage(K.appCpu) private var appCpu = 100.0
    @AppStorage(K.appSustainSec) private var appSec = 60.0
    @AppStorage(K.appMemPct) private var appMemPct = 30.0
    @AppStorage(K.appConn) private var appConn = 500.0

    var body: some View {
        Form {
            Section {
                NumberRow(label: "CPU 占用超过", value: $cpu, unit: "%")
                NumberRow(label: "并持续", value: $cpuSec, unit: "秒")
                NumberRow(label: "内存占用超过", value: $mem, unit: "%")
                NumberRow(label: "或可用内存低于", value: $avail, unit: "MB")
                NumberRow(label: "Swap 3 秒内增长超过", value: $swap, unit: "MB")
                NumberRow(label: "系统盘剩余低于", value: $diskMinGB, unit: "GB")
            } header: { Text("整机") } footer: {
                SectionNote("内存占用只有在系统同时出现内存压力时才提醒——macOS 本来就会把空闲内存用作缓存。")
            }
            Section {
                NumberRow(label: "应用合计 CPU 超过", value: $appCpu, unit: "%")
                NumberRow(label: "并持续", value: $appSec, unit: "秒")
                NumberRow(label: "单个进程 CPU 超过", value: $procCpu, unit: "%")
                NumberRow(label: "应用合计内存超过物理内存", value: $appMemPct, unit: "%")
                NumberRow(label: "应用网络连接超过", value: $appConn, unit: "个")
            } header: { Text("应用") } footer: {
                SectionNote("「应用合计」把一个应用的全部 Helper 进程加在一起算，100% = 吃满 1 个核。单个进程需持续 3 分钟才提醒。")
            }
            Section {
                LabeledContent("") {
                    Button("恢复默认阈值") {
                        cpu = 85; cpuSec = 30; mem = 92; avail = 200; swap = 512; diskMinGB = 10
                        procCpu = 60; appCpu = 100; appSec = 60; appMemPct = 30; appConn = 500
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - 通知设置（本机通知 + Webhook）

struct NotifySettingsView: View {
    @ObservedObject var m: Model
    @AppStorage(Hooks.localOn) private var localOn = true
    @AppStorage(Hooks.alertsOn) private var alertsOn = false
    @AppStorage(K.soundOn) private var sound = true
    @AppStorage(K.cooldownMin) private var cooldown = 10.0
    @State private var hooks: [Webhook] = Hooks.load()
    @State private var expanded: Set<UUID> = []
    @State private var results: [UUID: (Bool, String)] = [:]
    @State private var testing: Set<UUID> = []

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $localOn) {
                    Text("系统通知")
                    Text("在本机通知中心弹出提醒")
                }
                Toggle("提示音", isOn: $sound).disabled(!localOn)
                LabeledContent("") { Button("发送测试通知") { m.testNotify() } }
            } header: { Text("本机") }

            Section {
                LabeledContent("即将自动结束应用") {
                    Text("始终通知").foregroundStyle(.secondary)
                }
                Toggle(isOn: $alertsOn) {
                    Text("资源报警")
                    Text("CPU / 内存 / Swap / 磁盘 / 应用占用过高、MacMon 自我恢复")
                }
                NumberRow(label: "同类报警至少间隔", value: $cooldown, unit: "分钟").disabled(!alertsOn)
            } header: { Text("通知哪些事") } footer: {
                SectionNote("默认只在自动结束应用前 10 秒通知一次，可在通知上点「保留」取消。资源报警关闭时仍会写入日志、显示在菜单栏弹窗里。")
            }

            Section {
                if hooks.isEmpty {
                    Text("还没有 Webhook。添加后，「通知哪些事」里开启的通知会同时推送到群里。")
                        .foregroundStyle(.secondary)
                }
                ForEach($hooks) { $h in hookRow($h) }
                Menu {
                    ForEach(HookKind.allCases) { k in
                        Button { add(k) } label: { Label(k.title, systemImage: k.symbol) }
                    }
                } label: { Label("添加 Webhook", systemImage: "plus") }
                .fixedSize()
            } header: { Text("Webhook 推送") } footer: {
                SectionNote("推送内容带电脑名称「\(computerName)」。请求在后台发送，8 秒超时，网络不通时直接放弃，不会影响 MacMon。地址里的密钥保存在本机偏好设置中。")
            }
        }
        .formStyle(.grouped)
        .onChange(of: hooks) { _, v in Hooks.save(v) }
    }

    private func add(_ k: HookKind) {
        let h = Webhook(kind: k)
        hooks.append(h)
        expanded.insert(h.id)
    }

    @ViewBuilder
    private func hookRow(_ h: Binding<Webhook>) -> some View {
        let id = h.wrappedValue.id
        let isOpen = Binding(get: { expanded.contains(id) },
                             set: { if $0 { expanded.insert(id) } else { expanded.remove(id) } })
        DisclosureGroup(isExpanded: isOpen) {
            VStack(alignment: .leading, spacing: 8) {
                Picker("类型", selection: h.kind) {
                    ForEach(HookKind.allCases) { Text($0.title).tag($0) }
                }
                TextField("地址", text: h.url, prompt: Text(h.wrappedValue.kind.placeholder))
                    .textFieldStyle(.roundedBorder)
                if h.wrappedValue.kind.hasSecret {
                    SecureField("加签密钥", text: h.secret, prompt: Text("可选：开了「加签 / 签名校验」才需要"))
                        .textFieldStyle(.roundedBorder)
                }
                SectionNote(h.wrappedValue.kind.howTo)
                HStack {
                    Button {
                        Task { await test(h.wrappedValue) }
                    } label: {
                        if testing.contains(id) { ProgressView().controlSize(.small) } else { Text("发送测试消息") }
                    }
                    .disabled(h.wrappedValue.url.isEmpty || testing.contains(id))
                    Spacer()
                    Button(role: .destructive) {
                        hooks.removeAll { $0.id == id }
                        results[id] = nil
                    } label: { Text("删除") }
                }
            }
            .padding(.top, 4)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: h.wrappedValue.kind.symbol).foregroundStyle(Color.accentColor).frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(h.wrappedValue.kind.title)
                    Text(h.wrappedValue.url.isEmpty ? "未填写地址" : shortURL(h.wrappedValue.url))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    if let r = results[id] {
                        Label(r.1, systemImage: r.0 ? "checkmark.circle.fill" : "xmark.octagon.fill")
                            .font(.caption).foregroundStyle(r.0 ? .green : .red).lineLimit(2)
                    }
                }
                Spacer()
                Toggle("", isOn: h.enabled).labelsHidden().toggleStyle(.switch).controlSize(.small)
            }
        }
    }

    private func test(_ h: Webhook) async {
        testing.insert(h.id)
        let r = await WebhookSender.shared.test(h)
        testing.remove(h.id)
        results[h.id] = r
    }

    /// 只显示主机名 + 路径开头，不把 key / token 明文露在列表里
    private func shortURL(_ s: String) -> String {
        guard let u = URL(string: s), let host = u.host else { return s }
        return host + (u.path.isEmpty ? "" : u.path.prefix(24)) + (u.query == nil ? "" : "?…")
    }
}

struct FanSettingsView: View {
    @ObservedObject var m: Model
    @AppStorage(FC.enabled) private var enabled = false
    @AppStorage(FC.trigger) private var triggerRaw = FanTriggerMode.both.rawValue
    @AppStorage(FC.speed) private var speedRaw = FanSpeedMode.auto.rawValue
    @AppStorage(FC.targetTemp) private var targetTemp = 70.0
    @AppStorage(FC.hysteresis) private var hysteresis = 5.0
    @AppStorage(FC.minSpeedPct) private var minSpeedPct = 35.0
    @AppStorage(FC.cooldownSec) private var cooldownSec = 20.0
    @AppStorage(PL.mode) private var perfModeRaw = PerfLockMode.passive.rawValue
    @AppStorage(PL.preventSleep) private var perfPreventSleep = true
    @AppStorage(PL.disableLowPower) private var perfDisableLowPower = true
    @AppStorage(PL.msrEnabled) private var msrEnabled = false
    @AppStorage(PL.msrDisableBDProchot) private var msrDisableBD = true
    @AppStorage(PL.msrPowerLock) private var msrPowerLock = true
    @AppStorage(PL.msrPL1) private var msrPL1 = 28.0
    @AppStorage(PL.msrPL2) private var msrPL2 = 45.0
    @AppStorage(PL.msrKeepTurbo) private var msrKeepTurbo = true
    @AppStorage(PL.msrSafePause) private var msrSafePause = false
    @AppStorage(PL.msrSafeTemp) private var msrSafeTemp = 95.0

    private var trigger: FanTriggerMode { FanTriggerMode(rawValue: triggerRaw) ?? .both }
    private var speed: FanSpeedMode { FanSpeedMode(rawValue: speedRaw) ?? .auto }
    private var perfMode: PerfLockMode { PerfLockMode(rawValue: perfModeRaw) ?? .passive }

    var body: some View {
        let t = m.snap.thermalSnap
        let fs = m.snap.fanStatus

        Form {
            Section {
                LabeledContent("CPU 温度") {
                    HStack(spacing: 6) {
                        if let temp = t.cpuTemp {
                            Text(String(format: "%.1f °C", temp))
                                .monospacedDigit()
                                .foregroundStyle(levelColor(temp, warn: 75, bad: 88, base: .primary))
                        } else {
                            Text("暂未读取到").foregroundStyle(.secondary)
                        }
                        if t.isThrottling {
                            if fs.msrActive {
                                Text("已拦截系统限频（原请求 \(t.speedLimit)%）")
                                    .font(.caption).foregroundStyle(.green)
                            } else {
                                Text(t.speedLimit < 100 ? "降频 \(t.speedLimit)%" : "过热降频")
                                    .font(.caption).foregroundStyle(.red)
                            }
                        }
                    }
                }
                LabeledContent("频率状态") {
                    HStack(spacing: 6) {
                        let statusText: String = {
                            if t.isThrottling && fs.msrActive {
                                return "硬件防降频生效（已拦截 \(min(t.speedLimit, t.schedulerLimit))% 限频）"
                            } else if t.isThrottling {
                                return "限频 \(min(t.speedLimit, t.schedulerLimit))%"
                            } else if t.lowPowerMode {
                                return "低电量限频中"
                            } else if let ghz = t.baseFreqGHz {
                                return String(format: "满血 100%%（标称 %.2f GHz）", ghz)
                            } else {
                                return "满血 100%"
                            }
                        }()
                        Text(statusText)
                            .monospacedDigit()
                            .foregroundStyle((t.isThrottling && !fs.msrActive) ? .red : (t.lowPowerMode ? .orange : .green))
                    }
                }
                if t.hasFans {
                    ForEach(t.fans, id: \.index) { f in
                        LabeledContent(t.fans.count > 1 ? "风扇 \(f.index + 1)" : "风扇转速") {
                            Text(String(format: "%.0f / %.0f RPM（%d%%%@）",
                                        f.currentRPM, f.maxRPM, f.pct, f.manual ? " · 接管中" : ""))
                                .monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                    LabeledContent("当前状态") {
                        HStack(spacing: 8) {
                            Text(fs.reason)
                                .foregroundStyle(fs.perfLocked ? .orange : (fs.active ? Color.accentColor : .secondary))
                            if m.fanAuthorized {
                                Button("测试全速 6 秒") { m.testFanMax() }
                                    .controlSize(.small)
                            }
                            if fs.active || t.anyManual || m.perfLockOn {
                                Button("恢复自动") { m.restoreFanAuto() }
                                    .controlSize(.small)
                            }
                        }
                    }
                } else {
                    Text("当前设备未检测到内置风扇（如无风扇 MacBook Air），仅展示温度与降频状态。")
                        .foregroundStyle(.secondary)
                }
            } header: { Text("实时散热与频率") }

            Section {
                Toggle(isOn: Binding(get: { m.perfLockOn }, set: { _ in m.togglePerfLock() })) {
                    Text("开启防降频（高温不降频）")
                    Text("空闲照常降频省电；高温/高负载时阻止系统强制降频")
                }
                if t.hasFans {
                    Picker("风扇策略", selection: $perfModeRaw) {
                        ForEach(PerfLockMode.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    .pickerStyle(.segmented)
                    .disabled(!m.perfLockOn)
                }
                Toggle("自动关闭低电量模式", isOn: $perfDisableLowPower)
                    .disabled(!m.perfLockOn)
                Toggle("防止系统空闲休眠", isOn: $perfPreventSleep)
                    .disabled(!m.perfLockOn)
            } header: { Text("防降频模式") } footer: {
                SectionNote("\(perfMode.summary)。关闭防降频、暂停监控、休眠或退出 MacMon 时会自动恢复原设置。")
            }

            #if arch(x86_64)
            Section {
                LabeledContent("SIP 状态") {
                    Label(m.sipKextAllowed ? "已允许内核扩展（可用）" : "SIP 已开启（需先关闭）",
                          systemImage: m.sipKextAllowed ? "checkmark.circle.fill" : "lock.shield")
                        .foregroundStyle(m.sipKextAllowed ? .green : .orange)
                }
                LabeledContent("MSR 驱动（VoltageShift）") {
                    HStack(spacing: 8) {
                        Label(m.msrDriverInstalled ? "已安装" : "未安装",
                              systemImage: m.msrDriverInstalled ? "checkmark.shield.fill" : "exclamationmark.triangle")
                            .foregroundStyle(m.msrDriverInstalled ? .green : .secondary)
                        if m.msrDriverInstalled {
                            Button("移除", role: .destructive) { m.removeMSRDriver() }
                                .controlSize(.small)
                        } else {
                            Button("下载") { m.openVoltageShiftDownload() }
                                .controlSize(.small)
                            Button("选择目录安装…") { m.installMSRDriver() }
                                .controlSize(.small)
                                .buttonStyle(.borderedProminent)
                        }
                    }
                }
                let msrReady = m.perfLockOn && m.fanAuthorized && m.sipKextAllowed && m.msrDriverInstalled
                Toggle(isOn: $msrEnabled) {
                    Text("启用硬件级 MSR 锁频")
                    Text("每 15 秒及降频瞬间自动重刷，防止系统/SMC 覆盖")
                }
                .disabled(!msrReady)
                Toggle(isOn: $msrDisableBD) {
                    Text("解除 BD PROCHOT 锁频（MSR 0x1FC）")
                    Text("消除 VRM/雷电口触发的 26%（800MHz）锁死，保留 CPU 内部 100°C 过热保护")
                }
                .disabled(!msrReady || !msrEnabled)
                Toggle("锁定功耗墙 PL1 / PL2", isOn: $msrPowerLock)
                    .disabled(!msrReady || !msrEnabled)
                if msrPowerLock {
                    NumberRow(label: "持续功耗墙 PL1", value: $msrPL1, unit: "W")
                        .disabled(!msrReady || !msrEnabled)
                    NumberRow(label: "短时加速墙 PL2", value: $msrPL2, unit: "W")
                        .disabled(!msrReady || !msrEnabled)
                }
                Toggle("强制保持 Turbo Boost 开启", isOn: $msrKeepTurbo)
                    .disabled(!msrReady || !msrEnabled)
                Toggle("超温时自动退让功耗墙", isOn: $msrSafePause)
                    .disabled(!msrReady || !msrEnabled)
                if msrSafePause {
                    LabeledContent("退让温度红线") {
                        HStack(spacing: 6) {
                            Text("\(Int(msrSafeTemp)) °C").monospacedDigit().frame(width: 48, alignment: .trailing)
                            Stepper("", value: $msrSafeTemp, in: 85...98, step: 1).labelsHidden()
                        }
                    }
                    .disabled(!msrReady || !msrEnabled)
                }
            } header: { Text("硬件级 MSR 防降频（Intel · 需关闭 SIP）") } footer: {
                SectionNote("关闭「超温时自动退让功耗墙」后，即使温度升高也不会主动撤销 PL1/PL2 锁定（芯片自身约 100°C 底层硬件保护仍始终有效）。空闲时 CPU 仍正常降频省电。")
            }
            #endif

            Section {
                Toggle(isOn: $enabled) {
                    Text("开启自动风扇控制")
                    Text("满足条件时自动提速散热，恢复后交回系统自动")
                }
                .disabled(!t.hasFans)

                Picker("触发条件", selection: $triggerRaw) {
                    ForEach(FanTriggerMode.allCases) { Text($0.title).tag($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .disabled(!enabled || !t.hasFans)

                Picker("速率策略", selection: $speedRaw) {
                    ForEach(FanSpeedMode.allCases) { Text($0.title).tag($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .disabled(!enabled || !t.hasFans)
            } header: { Text("控制策略") } footer: {
                SectionNote("\(trigger.summary)。\(speed.summary)。")
            }

            Section {
                if trigger == .temperature || trigger == .both {
                    LabeledContent("目标温度（超过即启动）") {
                        HStack(spacing: 6) {
                            Text("\(Int(targetTemp)) °C").monospacedDigit().frame(width: 48, alignment: .trailing)
                            Stepper("", value: $targetTemp, in: 45...95, step: 1).labelsHidden()
                        }
                    }
                    LabeledContent("回落温差（低于后恢复自动）") {
                        HStack(spacing: 6) {
                            Text("\(Int(hysteresis)) °C").monospacedDigit().frame(width: 48, alignment: .trailing)
                            Stepper("", value: $hysteresis, in: 2...15, step: 1).labelsHidden()
                        }
                    }
                }
                if speed == .auto {
                    NumberRow(label: "自动起步转速占比", value: $minSpeedPct, unit: "%")
                }
                if trigger == .throttle || trigger == .both {
                    NumberRow(label: "降频解除后继续冷却", value: $cooldownSec, unit: "秒")
                }
            } header: { Text("参数") } footer: {
                SectionNote("保持温度模式：温度 ≥ \(Int(targetTemp))°C 启动，降至 \(Int(max(30, targetTemp - hysteresis)))°C 以下交回系统自动；速率自动模式按平滑曲线循序渐进地加减速，超出目标 15°C 时达到全速。")
            }
            .disabled(!enabled || !t.hasFans)

            Section {
                LabeledContent("控制权限") {
                    HStack(spacing: 8) {
                        Label(m.fanAuthorized ? "已授权" : "未授权",
                              systemImage: m.fanAuthorized ? "checkmark.shield.fill" : "exclamationmark.shield")
                            .foregroundStyle(m.fanAuthorized ? .green : .orange)
                        if m.fanAuthorized {
                            Button("撤销授权", role: .destructive) { m.revokeFan() }
                        } else {
                            Button("授权风扇控制") { m.authorizeFan() }
                                .buttonStyle(.borderedProminent)
                        }
                    }
                }
            } header: { Text("系统权限") } footer: {
                SectionNote("读取温度与转速无需权限；调节风扇转速需要一次管理员密码安装极简助手（macmon-fan），仅操作风扇 SMC 键且严格限制在硬件安全转速内。退出、休眠或暂停监控时会自动恢复系统控制。")
            }
        }
        .formStyle(.grouped)
    }
}

#if arch(x86_64)
// MARK: - 键盘防连击（Unshaky 模式 · 仅 Intel）

struct KeyboardSettingsView: View {
    @ObservedObject var m: Model
    @AppStorage(KB.defaultDelayMs) private var defaultDelayMs = 40
    @State private var perKey: [Int: Int] = KBConfig.load().perKeyDelays

    private var sortedPerKey: [(Int, Int)] {
        perKey.sorted { KeyNames.label($0.key) < KeyNames.label($1.key) }
    }

    private var topBlocked: [(Int, Int)] {
        m.kbStats.byKey.sorted { ($0.value, $0.key) > ($1.value, $1.key) }
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("辅助功能权限") {
                    HStack(spacing: 8) {
                        Label(m.kbAccessibilityTrusted ? "已授权" : "未授权",
                              systemImage: m.kbAccessibilityTrusted ? "checkmark.shield.fill" : "exclamationmark.shield")
                            .foregroundStyle(m.kbAccessibilityTrusted ? .green : .orange)
                        if !m.kbAccessibilityTrusted {
                            Button("打开系统设置授权") { m.requestKBAccessibility() }
                                .controlSize(.small)
                                .buttonStyle(.borderedProminent)
                        }
                        Button("刷新") { m.reloadKBGuard() }
                            .controlSize(.small)
                    }
                }
                Toggle(isOn: Binding(get: { m.kbGuardOn }, set: { _ in m.toggleKBGuard() })) {
                    Text("开启键盘防连击（Unshaky 模式）")
                    Text("过滤蝶式键盘在极短时间内误触发的重复敲击，不影响长按连发")
                }
                LabeledContent("运行状态") {
                    if m.kbStats.running {
                        Label("已拦截 \(m.kbStats.totalBlocked) 次误连击", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .monospacedDigit()
                    } else if m.kbGuardOn && !m.kbAccessibilityTrusted {
                        Text("等待辅助功能授权").foregroundStyle(.orange)
                    } else {
                        Text("未开启").foregroundStyle(.secondary)
                    }
                }
                LabeledContent("全局默认去抖延迟") {
                    HStack(spacing: 6) {
                        Text("\(defaultDelayMs) ms").monospacedDigit().frame(width: 52, alignment: .trailing)
                        Stepper("", value: $defaultDelayMs, in: 0...150, step: 5).labelsHidden()
                    }
                }
                .disabled(!m.kbGuardOn)
                .onChange(of: defaultDelayMs) { _, _ in m.reloadKBGuard() }
            } header: { Text("防连击") } footer: {
                SectionNote("建议默认 40–60 ms（设为 0 表示只对下方单独配置的按键生效）。如果某个键依然连击，可在下方单独把该键调高到 70–100 ms。")
            }

            if !topBlocked.isEmpty {
                Section {
                    ForEach(topBlocked.prefix(8), id: \.0) { code, count in
                        HStack {
                            Text(KeyNames.label(code)).font(.system(size: 12, weight: .medium))
                            Spacer()
                            Text("已拦截 \(count) 次").foregroundStyle(.secondary).monospacedDigit()
                            Button("+20ms") {
                                let cur = perKey[code] ?? defaultDelayMs
                                perKey[code] = min(200, cur + 20)
                                savePerKey()
                            }
                            .controlSize(.small)
                            .help("把该键的防连击阈值提高 20ms")
                        }
                    }
                    LabeledContent("") {
                        Button("清空统计") { m.resetKBStats() }
                            .controlSize(.small)
                    }
                } header: { Text("本次运行拦截记录") }
            }

            Section {
                if sortedPerKey.isEmpty {
                    Text("暂无单键自定义（所有按键均使用全局默认 \(defaultDelayMs) ms）。")
                        .foregroundStyle(.secondary)
                }
                ForEach(sortedPerKey, id: \.0) { code, ms in
                    HStack(spacing: 8) {
                        Text(KeyNames.label(code))
                        Spacer()
                        Text("\(ms) ms").monospacedDigit().foregroundStyle(.secondary).frame(width: 48, alignment: .trailing)
                        Stepper("", value: Binding(
                            get: { perKey[code] ?? ms },
                            set: { perKey[code] = min(200, max(0, $0)); savePerKey() }
                        ), in: 0...200, step: 5).labelsHidden()
                        Button {
                            perKey[code] = nil
                            savePerKey()
                        } label: {
                            Image(systemName: "minus.circle.fill").foregroundStyle(.red)
                        }
                        .buttonStyle(.borderless)
                        .help("恢复跟随全局默认")
                    }
                }
                Menu {
                    ForEach(KeyNames.pickable.filter { perKey[$0.code] == nil }, id: \.code) { item in
                        Button(item.label) {
                            perKey[item.code] = max(60, defaultDelayMs + 20)
                            savePerKey()
                        }
                    }
                } label: { Label("为指定按键设置专属延迟", systemImage: "plus") }
                .fixedSize()
            } header: { Text("单键自定义阈值") } footer: {
                SectionNote("设为 0 ms 可对某个特定按键关闭防连击；例如经常快速双击的方向键或退格键可单独设为 0 或 25 ms。")
            }
            .disabled(!m.kbGuardOn)
        }
        .formStyle(.grouped)
    }

    private func savePerKey() {
        KBConfig.savePerKey(perKey)
        m.reloadKBGuard()
    }
}
#endif

struct AutoKillSettingsView: View {
    @ObservedObject var m: Model
    @AppStorage(AK.on) private var on = false
    @State private var scopeRaw: String = AK.currentScope().rawValue
    @AppStorage(AK.list) private var list = ""
    @AppStorage(AK.exclude) private var excludeList = ""
    @AppStorage(AK.stallRelief) private var stallRelief = true
    @AppStorage(AK.stallSec) private var stallSec = 60.0
    @AppStorage(AK.cpu) private var cpu = 200.0
    @AppStorage(AK.cpuSec) private var cpuSec = 180.0
    @AppStorage(AK.memGB) private var memGB = 3.0
    @State private var typed = ""

    private var scope: AutoKillScope { AutoKillScope(rawValue: scopeRaw) ?? .allApps }

    private var activeRaw: String {
        get { scope == .allApps ? excludeList : list }
    }
    private func setActiveRaw(_ v: String) {
        if scope == .allApps { excludeList = v } else { list = v }
    }
    private var names: [String] {
        activeRaw.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
    private func add(_ n: String) {
        let n = n.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, !names.contains(n), !AK.neverKill.contains(n) else { return }
        setActiveRaw((names + [n]).joined(separator: "\n"))
    }
    private func remove(_ n: String) { setActiveRaw(names.filter { $0 != n }.joined(separator: "\n")) }
    /// 可加入当前列表的：正在运行、是真正的 .app、不在系统禁止名单、还没加
    private var candidates: [AppUsage] {
        m.snap.apps.filter {
            guard let p = $0.appPath else { return false }
            if p.hasPrefix("/System/Library/") || p.hasPrefix("/Library/Apple/") { return false }
            return !AK.neverKill.contains($0.name) && !names.contains($0.name)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $on) {
                    Text("自动结束导致卡顿的应用")
                    Text("系统严重卡顿或降频过载时，经 10 秒倒计时通知后自动结束元凶应用")
                }
                Picker("处理范围", selection: $scopeRaw) {
                    ForEach(AutoKillScope.allCases) { Text($0.title).tag($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .disabled(!on)
                .onChange(of: scopeRaw) { _, v in
                    UserDefaults.standard.set(v, forKey: AK.scope)
                    typed = ""
                }
            } footer: {
                SectionNote(scope.summary)
            }

            Section {
                if names.isEmpty {
                    Text(scope == .allApps
                         ? "暂无排除应用（系统组件与当前前台应用始终自动受保护）。"
                         : "还没有应用。名单为空时不会自动结束任何应用。")
                        .foregroundStyle(.secondary)
                }
                ForEach(names, id: \.self) { n in
                    HStack(spacing: 8) {
                        AppIcon(m: m, path: m.snap.apps.first { $0.name == n }?.appPath, size: 20)
                        Text(n)
                        Spacer()
                        Button { remove(n) } label: { Image(systemName: "minus.circle.fill").foregroundStyle(.red) }
                            .buttonStyle(.borderless).help("移出名单")
                    }
                }
                HStack {
                    Menu {
                        if candidates.isEmpty { Text("没有可添加的应用") }
                        ForEach(candidates, id: \.name) { a in Button(a.name) { add(a.name) } }
                    } label: { Label(scope == .allApps ? "添加排除应用" : "添加正在运行的应用", systemImage: "plus") }
                    .fixedSize()
                    TextField("", text: $typed, prompt: Text("或输入应用名后回车"))
                        .labelsHidden().textFieldStyle(.roundedBorder)
                        .onSubmit { add(typed); typed = "" }
                }
            } header: {
                Text(scope == .allApps ? "排除白名单（永不自动结束）" : "自动处理名单")
            } footer: {
                SectionNote(scope == .allApps
                            ? "已自动保护 Finder、Dock、WindowServer、MacMon 等全部系统组件，以及你当前正在使用的前台应用。建议把代理软件、IDE 或不想被打断的应用加入排除白名单。"
                            : "Finder、Dock、WindowServer、MacMon 等系统组件即使加入也不会被处理。")
            }
            .disabled(!on)

            Section {
                Toggle(isOn: $stallRelief) {
                    Text("降频 / 高负载卡顿减负")
                    Text("系统严重降频或负载过载时，按有效算力动态下调阈值，避免单应用达不到 200% 而漏杀")
                }
                NumberRow(label: "卡顿减负持续", value: $stallSec, unit: "秒")
                    .disabled(!stallRelief)
                NumberRow(label: "常规应用合计 CPU 超过", value: $cpu, unit: "%")
                NumberRow(label: "并持续", value: $cpuSec, unit: "秒")
                NumberRow(label: "内存告急时应用占用超过", value: $memGB, unit: "GB")
            } header: { Text("触发条件") } footer: {
                SectionNote("安全阀：永不结束系统组件和你正在使用的前台应用 · 10 分钟内最多处理 1 个 · 动手前 10 秒通知你，点「保留」取消（30 分钟豁免），切到该应用也会取消（10 分钟豁免）· 先请求正常退出（可保存），5 秒后仍未退出才强制结束。")
            }
            .disabled(!on)
        }
        .formStyle(.grouped)
        .onAppear { scopeRaw = AK.currentScope().rawValue }
    }
}

struct GeneralSettingsView: View {
    @ObservedObject var m: Model
    @AppStorage(K.showTempInMenuBar) private var showTemp = false
    @AppStorage(K.showFanInMenuBar) private var showFan = true

    private var inputLockText: (String, Color) {
        switch m.inputLock.state {
        case .off: return ("未开启", .secondary)
        case .active: return ("已锁定 · 本次运行切回 \(m.inputLock.restored) 次", .green)
        case .secureInput: return ("正在输入密码，暂不切换", .secondary)
        case .backingOff: return ("有其他软件在反复切换输入法，稍后重试", .orange)
        case .notInstalled: return ("没有找到千问输入法", .orange)
        case .failed: return ("切换失败，稍后重试", .orange)
        }
    }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(get: { m.agentOn }, set: { _ in m.toggleAgent() })) {
                    Text("守护模式")
                    Text("开机自动启动；MacMon 崩溃或卡住时自动重启")
                }
                Toggle(isOn: Binding(get: { m.paused }, set: { _ in m.togglePause() })) {
                    Text("暂停监控")
                    Text("暂停期间不提醒、不自动处理，仍显示数据")
                }
                Toggle(isOn: $showTemp) {
                    Text("菜单栏显示 CPU 温度")
                    Text("在 CPU% 与内存% 右侧显示实时温度（如 54°）")
                }
                .onChange(of: showTemp) { _, _ in m.refreshStatusBar() }
                Toggle(isOn: $showFan) {
                    Text("菜单栏显示风扇转速")
                    Text("在顶部菜单栏显示当前最高风扇转速（如 6316rpm）")
                }
                .onChange(of: showFan) { _, _ in m.refreshStatusBar() }
            } header: { Text("运行") }
            Section {
                Toggle(isOn: Binding(get: { m.inputLock.state != .off }, set: { _ in m.toggleInputLock() })) {
                    Text("锁定千问输入法")
                    Text("输入法被切走时自动切回千问")
                }
                LabeledContent("状态") {
                    Text(inputLockText.0).foregroundStyle(inputLockText.1).monospacedDigit()
                }
            } header: { Text("输入法") } footer: {
                SectionNote("开启后手动切到其他输入法也会被切回；输入英文请用千问自带的中英文切换，要用别的输入法请先关闭此项。密码框由系统强制使用 ABC，期间不会干预。")
            }
            Section {
                LabeledContent("报警与诊断日志") {
                    Button("在访达中显示") { m.revealLog() }
                }
                LabeledContent("通知") {
                    Button("发送测试通知") { m.testNotify() }
                }
            } header: { Text("工具") }
            Section {
                LabeledContent("版本", value: "v\(VERSION) (\(ARCH_LABEL))")
                LabeledContent("特权助手", value: FanHelper.helperVersion().map { "macmon-fan v\($0)" } ?? "未授权")
                LabeledContent("MacMon 自身") {
                    Text(String(format: "CPU %.1f%% · 内存 %@", m.snap.me.cpuPct, bytes(m.snap.me.footprint)))
                        .monospacedDigit().foregroundStyle(.secondary)
                }
            } header: { Text("关于") } footer: {
                SectionNote("看门狗守护中：MacMon 自身卡住超过 20 秒会自动重启。")
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - 网络连接明细

struct ConnGroup: Identifiable {
    let id: String
    let proto: String
    let remote: String
    let port: UInt16
    let state: String
    let count: Int
}

struct ConnectionsView: View {
    @ObservedObject var m: Model
    @ObservedObject var dns: HostResolver
    let name: String
    let path: String?
    let pids: [pid_t]
    let appName: String?
    @State private var conns: [Conn] = []
    @State private var loaded = false
    @State private var copied = false
    var scrolls = true

    init(m: Model, dns: HostResolver, name: String, path: String?, pids: [pid_t], appName: String? = nil, initial: [Conn]? = nil) {
        self.m = m; self.dns = dns; self.name = name; self.path = path; self.pids = pids; self.appName = appName
        scrolls = initial == nil
        _conns = State(initialValue: initial ?? [])
        _loaded = State(initialValue: initial != nil)
    }

    private var currentPids: [pid_t] {
        if let appName = appName, let live = m.snap.apps.first(where: { $0.name == appName })?.pids, !live.isEmpty {
            return live
        }
        return pids
    }

    var body: some View {
        let active = conns.filter { !$0.listening && !$0.remote.isEmpty }
        let listens = Dictionary(grouping: conns.filter { $0.listening }, by: { "\($0.proto)-\($0.lport)-\($0.local)" })
            .values.compactMap { $0.first }.sorted { $0.lport < $1.lport }
        let groups = Dictionary(grouping: active, by: { "\($0.proto)|\($0.remote)|\($0.rport)" })
            .map { k, v in ConnGroup(id: k, proto: v[0].proto, remote: v[0].remote, port: v[0].rport,
                                     state: v.contains { $0.state == "已连接" } ? "已连接" : v[0].state, count: v.count) }
            .sorted { ($0.count, $0.remote) > ($1.count, $1.remote) }
        let viaProxy = active.contains { HostResolver.isProxyFakeIP($0.remote) }

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                AppIcon(m: m, path: path, size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).font(.system(size: 13, weight: .semibold))
                    Text(loaded ? "\(active.count) 个连接 · \(groups.count) 个远端 · \(listens.count) 个监听端口" : "读取中…")
                        .font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()
                }
                Spacer()
                if loaded && (!groups.isEmpty || !listens.isEmpty) {
                    Button {
                        copySummary(groups: groups, listens: listens)
                    } label: {
                        Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10.5))
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                }
            }
            if viaProxy {
                Label("经代理（TUN 虚拟 IP 198.18.x.x），真实域名只有代理软件知道", systemImage: "arrow.triangle.branch")
                    .font(.system(size: 10.5)).foregroundStyle(.secondary)
            }
            let list = VStack(alignment: .leading, spacing: 12) {
                    if !groups.isEmpty {
                        section("远端") {
                            ForEach(groups) { g in remoteRow(g) }
                        }
                    }
                    if !listens.isEmpty {
                        section("监听端口") {
                            ForEach(listens) { c in listenRow(c) }
                        }
                    }
                    if loaded && groups.isEmpty && listens.isEmpty {
                        Text("当前没有网络连接").font(.system(size: 12)).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity).padding(.vertical, 20)
                    }
                }
            if scrolls { ScrollView { list }.frame(maxHeight: 380) } else { list }
        }
        .padding(14)
        .frame(width: 440)
        .task {
            // 打开期间每 3 秒刷新（动态取应用最新 PID 列表）；关闭弹窗即停止
            while !Task.isCancelled {
                let r = await m.loadConns(currentPids)
                conns = r
                loaded = true
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    private func copySummary(groups: [ConnGroup], listens: [Conn]) {
        var lines = ["\(name) 网络连接（\(isoNow())）："]
        for g in groups {
            let h = HostResolver.isProxyFakeIP(g.remote) ? nil : dns.host(g.remote)
            let target = h.map { "\($0) (\(g.remote))" } ?? g.remote
            lines.append("  \(g.proto) \(target):\(g.port) ×\(g.count) [\(g.state)]")
        }
        for c in listens {
            let addr = c.local.isEmpty ? "*" : c.local
            lines.append("  LISTEN \(c.proto) \(addr):\(c.lport)")
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
    }

    private func section<C: View>(_ t: String, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(t).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            VStack(spacing: 0) { c() }
                .padding(4)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
    }

    private func remoteRow(_ g: ConnGroup) -> some View {
        let fake = HostResolver.isProxyFakeIP(g.remote)
        let host = fake ? nil : dns.host(g.remote)
        return HStack(spacing: 8) {
            Image(systemName: fake ? "arrow.triangle.branch" : (HostResolver.isPrivate(g.remote) ? "house" : "globe"))
                .font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 14)
            VStack(alignment: .leading, spacing: 1) {
                Text(host ?? (fake ? "代理虚拟地址" : g.remote)).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                Text(host != nil || fake ? g.remote : (HostResolver.isPrivate(g.remote) ? "局域网 / 本机" : "未解析到域名"))
                    .font(.system(size: 10)).foregroundStyle(.tertiary).lineLimit(1)
            }
            .textSelection(.enabled)
            Spacer(minLength: 6)
            Text(":\(g.port)\(serviceName(g.port).map { " " + $0 } ?? "")").font(.system(size: 11)).foregroundStyle(.secondary)
            Text(g.proto).font(.system(size: 9.5, weight: .medium)).foregroundStyle(.secondary)
                .padding(.horizontal, 4).padding(.vertical, 1).background(Color.secondary.opacity(0.12), in: Capsule())
            Text(g.count > 1 ? "×\(g.count)" : " ").font(.system(size: 11, weight: .medium)).monospacedDigit().frame(width: 32, alignment: .trailing)
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .help(g.state)
    }

    private func listenRow(_ c: Conn) -> some View {
        let anyIf = c.local.isEmpty || c.local == "0.0.0.0" || c.local == "::"
        let localOnly = c.local.hasPrefix("127.") || c.local == "::1"
        return HStack(spacing: 8) {
            Image(systemName: "antenna.radiowaves.left.and.right").font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 14)
            Text("\(c.proto) \(c.lport)").font(.system(size: 12)).monospacedDigit()
            if let s = serviceName(c.lport) { Text(s).font(.system(size: 10.5)).foregroundStyle(.secondary) }
            Spacer()
            Text(localOnly ? "仅本机" : (anyIf ? "局域网可访问" : c.local))
                .font(.system(size: 10.5, weight: anyIf ? .medium : .regular))
                .foregroundStyle(anyIf ? Color.orange : Color.secondary)
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .help(anyIf ? "监听所有网卡：同一局域网的设备可以连到这个端口" : "")
    }
}
