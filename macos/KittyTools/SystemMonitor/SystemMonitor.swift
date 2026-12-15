// 运行监控（插件）：快捷键在鼠标旁边调出一块面板，看这台 Mac 此刻的 CPU、内存、存储、网络、电池和系统状态。
// 面板开着时每秒采样一次，关掉立刻停，零常驻成本。采样在后台队列做（Mach / IOKit / getifaddrs 都是同步调用），
// 结果回主线程更新界面。CPU 和网络速率是两次采样的差分，第一帧没有速率、界面显示占位。
// 温度、风扇要读 SMC，普通权限读不到，不硬编、不显示（ponytail: 以后要加走 IOKit SMC 私有键）。

import AppKit
import CFNetwork
import CoreWLAN
import Darwin
import Foundation
import IOKit.ps
import Observation
import SystemConfiguration

/// 一次采样的全部读数（值类型，后台算好整份交给界面）
struct SystemSnapshot: Equatable, Sendable {
  /// CPU 总占用 0…1；第一帧 nil（差分还没出来）
  var cpuTotal: Double?
  /// 每核占用 0…1；第一帧为空
  var cpuCores: [Double] = []
  var loadAverage: [Double] = []
  var memoryUsed: UInt64 = 0
  var memoryTotal: UInt64 = 0
  var memoryFreeRatio: Double = 1
  var swapUsed: UInt64 = 0
  var diskUsed: UInt64 = 0
  var diskTotal: UInt64 = 0
  var diskFree: UInt64 = 0
  /// 上下行速率（字节/秒）；第一帧 nil
  var networkUp: Double?
  var networkDown: Double?
  var ipAddress: String?
  var wifiName: String?
  /// 网络代理：系统代理设置（HTTP / HTTPS / SOCKS / PAC）+ 默认路由走的隧道网卡（TUN / VPN）
  var proxy = SystemMonitorMath.ProxyStatus()
  /// 电池（台式机没有，nil）
  var batteryPercent: Int?
  var batteryCharging = false
  var batteryPlugged = false
  /// 还能用 / 还要充多久（分钟）；系统还在估算是 nil
  var batteryMinutes: Int?
  var osVersion = ""
  var uptime: TimeInterval = 0
  var processCount: Int?
  /// 进程占用排行（CPU 前几名和内存前几名的并集，界面按选的口径再排序取前 8）
  var processes: [SystemMonitorMath.ProcessUsage] = []
}

/// 差分与格式化的纯函数（单测锁住）
nonisolated enum SystemMonitorMath {
  /// 一核的累计 tick（user / system / idle / nice）
  struct CPUTicks: Equatable, Sendable {
    var user: UInt64
    var system: UInt64
    var idle: UInt64
    var nice: UInt64
    var total: UInt64 { user + system + idle + nice }
    var busy: UInt64 { user + system + nice }
  }

  /// 两次 tick 之间每核忙了多少（0…1）。核数对不上、总量没涨（计数回绕 / 刚开机）时那一核记 0
  static func cpuUsage(previous: [CPUTicks], current: [CPUTicks]) -> [Double] {
    guard previous.count == current.count else { return [] }
    return zip(previous, current).map { before, after in
      let total = after.total &- before.total
      guard total > 0, after.total >= before.total else { return 0 }
      let busy = after.busy &- before.busy
      return min(max(Double(busy) / Double(total), 0), 1)
    }
  }

  /// 字节差分速率（字节/秒）。计数回绕（接口重启）或时间没走时 nil，界面显示占位而不是一个假的大数
  static func rate(previous: UInt64, current: UInt64, seconds: TimeInterval) -> Double? {
    guard seconds > 0, current >= previous else { return nil }
    return Double(current - previous) / seconds
  }

  /// 内存压力：空闲占比粗分三档（活动监视器的压力图是内核算的，这里只是近似，界面上写清是空闲占比推出来的）
  enum MemoryPressure: Equatable, Sendable {
    case normal, tight, critical
    var title: String {
      switch self {
      case .normal: String(localized: "正常")
      case .tight: String(localized: "偏紧")
      case .critical: String(localized: "紧张")
      }
    }
  }

  static func memoryPressure(freeRatio: Double) -> MemoryPressure {
    if freeRatio < 0.05 { return .critical }
    if freeRatio < 0.15 { return .tight }
    return .normal
  }

  /// 网络代理状态：系统代理的入口列表（「SOCKS 127.0.0.1:7890」这样，同地址同端口的 HTTP/HTTPS 合并）
  /// 加默认路由走的隧道网卡。TUN 模式代理不写系统代理设置，只能靠默认路由认；
  /// 公司 VPN 也是隧道，所以界面写「隧道」不写死「代理」，免得误报
  struct ProxyStatus: Equatable, Sendable {
    var endpoints: [String] = []
    var tunnelInterface: String?
    var isOn: Bool { !endpoints.isEmpty || tunnelInterface != nil }

    /// 网络卡片上的小标签文案
    var label: String {
      var parts = endpoints
      if let tunnelInterface {
        parts.append(
          String(
            localized: "monitor.proxyTunnel", defaultValue: "隧道 \(tunnelInterface)",
            comment: "运行监控：默认路由走的隧道网卡，如 隧道 utun4"))
      }
      guard !parts.isEmpty else { return String(localized: "未开启代理") }
      return String(
        localized: "monitor.proxyOn", defaultValue: "代理已开启 · \(parts.joined(separator: "、"))",
        comment: "运行监控：代理小标签，如 代理已开启 · SOCKS 127.0.0.1:7890")
    }
  }

  /// CFNetworkCopySystemProxySettings 的字典 → 代理状态（纯函数，单测锁住）。
  /// 只认开关打开且地址非空的；PAC 只写「PAC」加脚本地址
  static func proxyStatus(settings: [String: Any], primaryInterface: String?) -> ProxyStatus {
    func enabled(_ key: String) -> Bool {
      (settings[key] as? NSNumber)?.boolValue ?? (settings[key] as? Bool) ?? false
    }
    // 同一 host:port 的几种代理合并成一条（Clash 类工具 HTTP/HTTPS 常共用一个端口）
    var kindsByAddress: [String: [String]] = [:]
    var order: [String] = []
    for (kind, enableKey, hostKey, portKey) in [
      ("HTTP", "HTTPEnable", "HTTPProxy", "HTTPPort"),
      ("HTTPS", "HTTPSEnable", "HTTPSProxy", "HTTPSPort"),
      ("SOCKS", "SOCKSEnable", "SOCKSProxy", "SOCKSPort"),
    ] {
      guard enabled(enableKey),
        let host = (settings[hostKey] as? String)?.trimmingCharacters(in: .whitespaces),
        !host.isEmpty
      else { continue }
      let port = (settings[portKey] as? NSNumber)?.intValue ?? 0
      let address = port > 0 ? "\(host):\(port)" : host
      if kindsByAddress[address] == nil { order.append(address) }
      kindsByAddress[address, default: []].append(kind)
    }
    var endpoints = order.map { "\(kindsByAddress[$0]!.joined(separator: "/")) \($0)" }
    if enabled("ProxyAutoConfigEnable"),
      let url = (settings["ProxyAutoConfigURLString"] as? String)?
        .trimmingCharacters(in: .whitespaces), !url.isEmpty
    {
      endpoints.append("PAC \(url)")
    }
    // 默认路由走 utun / ipsec / ppp = TUN 模式代理或 VPN（同启动器「ip」的认法）
    let tunnel = primaryInterface.flatMap { interface in
      ["utun", "ipsec", "ppp"].contains { interface.hasPrefix($0) } ? interface : nil
    }
    return ProxyStatus(endpoints: endpoints, tunnelInterface: tunnel)
  }

  /// 一个进程这一秒的占用（排行一行）。cpuPercent 照活动监视器口径：100% = 占满一核，
  /// 多线程能超过 100；第一帧差分没出来是 nil，界面显示「—」
  struct ProcessUsage: Equatable, Sendable, Identifiable {
    var pid: Int32
    var name: String
    var cpuPercent: Double?
    var memoryBytes: UInt64
    var id: Int32 { pid }
  }

  /// CPU 百分比：进程累计 CPU 时间的增量 / 墙钟增量 × 100。计数倒退（PID 被重用）、
  /// 时间没走时 nil，不给假数
  static func cpuPercent(
    previousTime: UInt64, currentTime: UInt64, seconds: TimeInterval
  ) -> Double? {
    guard seconds > 0, currentTime >= previousTime else { return nil }
    return Double(currentTime - previousTime) / (seconds * 1_000_000_000) * 100
  }

  /// 排行取前几名：按 CPU（没差分的排最后）或按内存，同值时内存大的在前、再按名字稳住顺序
  static func topProcesses(
    _ processes: [ProcessUsage], byMemory: Bool, limit: Int
  ) -> [ProcessUsage] {
    let sorted = processes.sorted { a, b in
      if byMemory {
        if a.memoryBytes != b.memoryBytes { return a.memoryBytes > b.memoryBytes }
      } else {
        let cpuA = a.cpuPercent ?? -1
        let cpuB = b.cpuPercent ?? -1
        if cpuA != cpuB { return cpuA > cpuB }
        if a.memoryBytes != b.memoryBytes { return a.memoryBytes > b.memoryBytes }
      }
      return a.name < b.name
    }
    return Array(sorted.prefix(limit))
  }

  /// 不能结束的进程：Kitty 自己和桌面会话的关键进程（杀了桌面就没了 / 会被系统立刻拉起）。
  /// 系统级进程多半属于 root，采样时已按当前用户过滤掉，这里再兜一层
  static func isProtectedProcess(pid: Int32, name: String, ownPID: Int32) -> Bool {
    if pid <= 1 || pid == ownPID { return true }
    return ["loginwindow", "Dock", "Finder", "SystemUIServer", "WindowServer", "launchd"]
      .contains(name)
  }

  /// 字节数写成人看的（GB / MB，保留一位小数；跟访达的十进制口径一致）
  static func bytes(_ value: UInt64) -> String {
    let units = ["B", "KB", "MB", "GB", "TB"]
    var size = Double(value)
    var unit = 0
    while size >= 1000, unit < units.count - 1 {
      size /= 1000
      unit += 1
    }
    if unit == 0 { return "\(value) B" }
    return String(format: "%.1f %@", size, units[unit])
  }

  /// 速率（字节/秒 → KB/s、MB/s）；nil 是第一帧还没差分
  static func rateText(_ value: Double?) -> String {
    guard let value else { return "—" }
    return bytes(UInt64(value.rounded())) + "/s"
  }

  /// 开机时长：3 天 4 小时 / 5 小时 20 分 / 12 分钟
  static func uptime(_ seconds: TimeInterval) -> String {
    let total = max(Int(seconds), 0)
    let days = total / 86_400
    let hours = total % 86_400 / 3600
    let minutes = total % 3600 / 60
    if days > 0 {
      return String(
        localized: "monitor.uptimeDays", defaultValue: "\(days) 天 \(hours) 小时",
        comment: "运行监控：开机时长，3 天 4 小时")
    }
    if hours > 0 {
      return String(
        localized: "monitor.uptimeHours", defaultValue: "\(hours) 小时 \(minutes) 分",
        comment: "运行监控：开机时长，5 小时 20 分")
    }
    return String(
      localized: "monitor.uptimeMinutes", defaultValue: "\(minutes) 分钟",
      comment: "运行监控：开机时长，12 分钟")
  }
}

/// 采样器：记住上一次的 CPU tick 和网络字节数算差分。只在后台队列上调（面板开着时每秒一次）
final class SystemSampler: @unchecked Sendable {
  private var previousCPU: [SystemMonitorMath.CPUTicks]?
  private var previousNetwork: (up: UInt64, down: UInt64, at: Date)?
  /// 上一帧每个进程的累计 CPU 时间（纳秒）和名字：算差分，也防 PID 重用认错进程
  private var previousProcesses: [Int32: (cpuTime: UInt64, name: String)] = [:]
  private var previousProcessAt: Date?

  func sample(now: Date = .now) -> SystemSnapshot {
    var snapshot = SystemSnapshot()
    let ticks = Self.cpuTicks()
    if let previousCPU, let ticks {
      let cores = SystemMonitorMath.cpuUsage(previous: previousCPU, current: ticks)
      snapshot.cpuCores = cores
      snapshot.cpuTotal = cores.isEmpty ? nil : cores.reduce(0, +) / Double(cores.count)
    }
    if let ticks { previousCPU = ticks }
    var loads = [Double](repeating: 0, count: 3)
    if getloadavg(&loads, 3) == 3 { snapshot.loadAverage = loads }
    Self.memory(into: &snapshot)
    Self.disk(into: &snapshot)
    let network = Self.networkBytes()
    if let previousNetwork, let network {
      let seconds = now.timeIntervalSince(previousNetwork.at)
      snapshot.networkUp = SystemMonitorMath.rate(
        previous: previousNetwork.up, current: network.up, seconds: seconds)
      snapshot.networkDown = SystemMonitorMath.rate(
        previous: previousNetwork.down, current: network.down, seconds: seconds)
    }
    if let network { previousNetwork = (network.up, network.down, now) }
    snapshot.ipAddress = Self.ipAddress()
    snapshot.wifiName = CWWiFiClient.shared().interface()?.ssid()
    snapshot.proxy = Self.proxyStatus()
    Self.battery(into: &snapshot)
    snapshot.osVersion = ProcessInfo.processInfo.operatingSystemVersionString
    snapshot.uptime = ProcessInfo.processInfo.systemUptime
    snapshot.processCount = Self.processCount()
    snapshot.processes = processes(now: now)
    return snapshot
  }

  /// 面板关掉时忘掉差分基线：下次打开第一帧照旧显示占位，不拿关着的那段时间算速率
  func reset() {
    previousCPU = nil
    previousNetwork = nil
    previousProcesses = [:]
    previousProcessAt = nil
  }

  // MARK: CPU

  private static func cpuTicks() -> [SystemMonitorMath.CPUTicks]? {
    var count: natural_t = 0
    var info: processor_info_array_t?
    var infoCount: mach_msg_type_number_t = 0
    let result = host_processor_info(
      mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &count, &info, &infoCount)
    guard result == KERN_SUCCESS, let info else { return nil }
    defer {
      vm_deallocate(
        mach_task_self_, vm_address_t(bitPattern: info),
        vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.stride))
    }
    // 每核 CPU_STATE_MAX 个 integer_t：user、system、idle、nice
    return (0..<Int(count)).map { core in
      let base = core * Int(CPU_STATE_MAX)
      func tick(_ state: Int32) -> UInt64 {
        UInt64(UInt32(bitPattern: info[base + Int(state)]))
      }
      return .init(
        user: tick(CPU_STATE_USER), system: tick(CPU_STATE_SYSTEM), idle: tick(CPU_STATE_IDLE),
        nice: tick(CPU_STATE_NICE))
    }
  }

  // MARK: 内存

  private static func memory(into snapshot: inout SystemSnapshot) {
    snapshot.memoryTotal = ProcessInfo.processInfo.physicalMemory
    var stats = vm_statistics64()
    var count = mach_msg_type_number_t(
      MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
    let result = withUnsafeMutablePointer(to: &stats) { pointer in
      pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
      }
    }
    guard result == KERN_SUCCESS else { return }
    let page = UInt64(vm_page_size)
    let free = (UInt64(stats.free_count) + UInt64(stats.speculative_count)) * page
    // 已用照活动监视器的口径近似：活跃 + 不活跃 + 联动 + 压缩
    let used =
      (UInt64(stats.active_count) + UInt64(stats.inactive_count) + UInt64(stats.wire_count)
        + UInt64(stats.compressor_page_count)) * page
    snapshot.memoryUsed = min(used, snapshot.memoryTotal)
    snapshot.memoryFreeRatio =
      snapshot.memoryTotal > 0 ? Double(free) / Double(snapshot.memoryTotal) : 1
    var swap = xsw_usage()
    var size = MemoryLayout<xsw_usage>.stride
    if sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 {
      snapshot.swapUsed = swap.xsu_used
    }
  }

  // MARK: 存储

  private static func disk(into snapshot: inout SystemSnapshot) {
    let values = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [
      .volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey,
    ])
    if let total = values?.volumeTotalCapacity { snapshot.diskTotal = UInt64(total) }
    if let free = values?.volumeAvailableCapacityForImportantUsage {
      snapshot.diskFree = UInt64(max(free, 0))
    }
    snapshot.diskUsed =
      snapshot.diskTotal > snapshot.diskFree ? snapshot.diskTotal - snapshot.diskFree : 0
  }

  // MARK: 网络

  /// 非回环接口的累计收发字节（AF_LINK 的 if_data）。代理 TUN 的 utun 也算在内：流量确实从那里过
  private static func networkBytes() -> (up: UInt64, down: UInt64)? {
    var head: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head) == 0, let head else { return nil }
    defer { freeifaddrs(head) }
    var up: UInt64 = 0
    var down: UInt64 = 0
    var found = false
    for pointer in sequence(first: head, next: { $0.pointee.ifa_next }) {
      let entry = pointer.pointee
      guard let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_LINK),
        entry.ifa_flags & UInt32(IFF_UP) != 0, entry.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
        let data = entry.ifa_data
      else { continue }
      let counters = data.assumingMemoryBound(to: if_data.self).pointee
      up += UInt64(counters.ifi_obytes)
      down += UInt64(counters.ifi_ibytes)
      found = true
    }
    return found ? (up, down) : nil
  }

  /// 第一个非回环 IPv4（同启动器「ip」的口径：169.254 自分配和 198.18 假地址不算）
  private static func ipAddress() -> String? {
    var head: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head) == 0, let head else { return nil }
    defer { freeifaddrs(head) }
    for pointer in sequence(first: head, next: { $0.pointee.ifa_next }) {
      let entry = pointer.pointee
      guard let socket = entry.ifa_addr, socket.pointee.sa_family == UInt8(AF_INET),
        entry.ifa_flags & UInt32(IFF_UP) != 0, entry.ifa_flags & UInt32(IFF_LOOPBACK) == 0
      else { continue }
      let bytes = socket.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
        withUnsafeBytes(of: $0.pointee.sin_addr.s_addr, Array.init)
      }
      guard bytes.prefix(2) != [169, 254], !(bytes[0] == 198 && bytes[1] & 0xFE == 18) else {
        continue
      }
      return bytes.map(String.init).joined(separator: ".")
    }
    return nil
  }

  /// 系统代理设置 + 默认路由网卡 → 代理状态。每秒读一次只是读一份偏好字典，便宜；
  /// TUN 模式不写系统代理，靠默认路由走没走隧道网卡认（IPv4 没有再看 IPv6）
  /// 网络测速面板也读它（打开和开始测速时各读一次，标明测的是哪条线）
  static func proxyStatus() -> SystemMonitorMath.ProxyStatus {
    let settings =
      CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] ?? [:]
    func primaryInterface(_ family: String) -> String? {
      let global = SCDynamicStoreCopyValue(nil, "State:/Network/Global/\(family)" as CFString)
      return (global as? [String: Any])?["PrimaryInterface"] as? String
    }
    return SystemMonitorMath.proxyStatus(
      settings: settings,
      primaryInterface: primaryInterface("IPv4") ?? primaryInterface("IPv6"))
  }

  // MARK: 电池与进程

  private static func battery(into snapshot: inout SystemSnapshot) {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
      let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
    else { return }
    for source in list {
      guard
        let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue()
          as? [String: Any],
        description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
        let current = description[kIOPSCurrentCapacityKey] as? Int,
        let max = description[kIOPSMaxCapacityKey] as? Int, max > 0
      else { continue }
      snapshot.batteryPercent = Int((Double(current) / Double(max) * 100).rounded())
      snapshot.batteryPlugged =
        description[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue
      snapshot.batteryCharging = description[kIOPSIsChargingKey] as? Bool ?? false
      let minutes =
        snapshot.batteryCharging
        ? description[kIOPSTimeToFullChargeKey] as? Int
        : description[kIOPSTimeToEmptyKey] as? Int
      // -1 是系统还在估算，不显示
      snapshot.batteryMinutes = minutes.flatMap { $0 > 0 ? $0 : nil }
      return
    }
  }

  private static func processCount() -> Int? {
    let bytes = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
    guard bytes > 0 else { return nil }
    return Int(bytes) / MemoryLayout<pid_t>.stride
  }

  /// 进程占用排行：只看当前用户的进程（普通权限本来也读不到别的用户的任务信息，
  /// 明确按 uid 过滤，免得把读不到的系统进程误报成 0）。每秒全表扫一遍 proc_pidinfo，
  /// 几百个进程是几百次便宜的系统调用，面板关掉就停
  private func processes(now: Date) -> [SystemMonitorMath.ProcessUsage] {
    let bytes = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
    guard bytes > 0 else { return [] }
    var pids = [pid_t](repeating: 0, count: Int(bytes) / MemoryLayout<pid_t>.stride + 16)
    let filled = proc_listpids(
      UInt32(PROC_ALL_PIDS), 0, &pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
    guard filled > 0 else { return [] }
    let uid = getuid()
    let seconds = previousProcessAt.map { now.timeIntervalSince($0) } ?? 0
    var current: [Int32: (cpuTime: UInt64, name: String)] = [:]
    var usages: [SystemMonitorMath.ProcessUsage] = []
    for pid in pids.prefix(Int(filled) / MemoryLayout<pid_t>.stride) where pid > 0 {
      var bsd = proc_bsdinfo()
      let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.stride)
      guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, bsdSize) == bsdSize,
        bsd.pbi_uid == uid
      else { continue }
      var task = proc_taskinfo()
      let taskSize = Int32(MemoryLayout<proc_taskinfo>.stride)
      guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &task, taskSize) == taskSize else {
        continue
      }
      let name = Self.processName(pid: pid, bsd: bsd)
      let cpuTime = Self.nanoseconds(task.pti_total_user + task.pti_total_system)
      current[pid] = (cpuTime, name)
      // 上一帧没有、或同号换了进程（名字对不上）：这一帧不给 CPU 数，下一帧再算
      let percent = previousProcesses[pid].flatMap { previous in
        previous.name == name
          ? SystemMonitorMath.cpuPercent(
            previousTime: previous.cpuTime, currentTime: cpuTime, seconds: seconds)
          : nil
      }
      usages.append(
        .init(
          pid: pid, name: name, cpuPercent: percent,
          memoryBytes: UInt64(task.pti_resident_size)))
    }
    previousProcesses = current
    previousProcessAt = now
    // CPU 和内存两种排法的前 12 名取并集交给界面，切换排序时不用重新采样
    let byCPU = SystemMonitorMath.topProcesses(usages, byMemory: false, limit: 12)
    let byMemory = SystemMonitorMath.topProcesses(usages, byMemory: true, limit: 12)
    var seen: Set<Int32> = []
    return (byCPU + byMemory).filter { seen.insert($0.pid).inserted }
  }

  /// 进程名：可执行文件名的最后一截（比 proc_name 的截断名全）；读不到路径退回 bsd 里的短名
  static func processName(pid: pid_t, bsd: proc_bsdinfo? = nil) -> String {
    var buffer = [CChar](repeating: 0, count: 4096)
    if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 {
      let path = String(cString: buffer)
      let name = (path as NSString).lastPathComponent
      if !name.isEmpty { return name }
    }
    if var bsd {
      return withUnsafePointer(to: &bsd.pbi_name) {
        $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN)) {
          String(cString: $0)
        }
      }
    }
    return "PID \(pid)"
  }

  /// proc_taskinfo 的 CPU 时间是 mach absolute time，要换成纳秒（Apple 芯片上两者不等）
  private static func nanoseconds(_ ticks: UInt64) -> UInt64 {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    guard info.denom > 0 else { return ticks }
    return ticks * UInt64(info.numer) / UInt64(info.denom)
  }
}

/// 面板的模型：最新一份读数（界面读它），加进程排行的图标缓存、排序口径和结束进程的上膛状态
@Observable final class SystemMonitorModel {
  var snapshot: SystemSnapshot?
  /// 排行按内存排还是按 CPU 排（默认 CPU）
  var sortByMemory = false
  /// 已上膛待确认结束的进程：第一下只上膛、行里变「确认结束？」，再点一下才真结束（同启动器的规矩）
  private(set) var armedPID: Int32?
  /// 结束进程的结果一句话，显示在排行标题旁，直到下一次结束进程
  private(set) var notice: String?
  /// 应用图标和显示名缓存（按 pid）：每秒刷新不重取，进程不在排行里了就清掉
  private(set) var icons: [Int32: NSImage] = [:]
  private(set) var displayNames: [Int32: String] = [:]
  private var checkedPIDs: Set<Int32> = []
  private var disarmTask: Task<Void, Never>?

  /// 新一帧读数到了：补齐排行里新进程的图标、清掉已消失进程的缓存
  func update(snapshot: SystemSnapshot) {
    self.snapshot = snapshot
    let alive = Set(snapshot.processes.map(\.pid))
    icons = icons.filter { alive.contains($0.key) }
    displayNames = displayNames.filter { alive.contains($0.key) }
    checkedPIDs.formIntersection(alive)
    if let armedPID, !alive.contains(armedPID) { disarm() }
    for process in snapshot.processes where !checkedPIDs.contains(process.pid) {
      checkedPIDs.insert(process.pid)
      // 前台应用类进程有 NSRunningApplication，图标和本地化名都从它拿；
      // 守护进程 / 命令行取不到，界面给默认符号图标，不留空白
      guard let app = NSRunningApplication(processIdentifier: process.pid), !app.isTerminated
      else { continue }
      if let icon = app.icon?.copy() as? NSImage {
        icon.size = NSSize(width: 18, height: 18)
        icons[process.pid] = icon
      }
      if let name = app.localizedName, !name.isEmpty {
        displayNames[process.pid] = name
      }
    }
  }

  func displayName(for process: SystemMonitorMath.ProcessUsage) -> String {
    displayNames[process.pid] ?? process.name
  }

  /// 点了某行的结束按钮：没上膛就上膛（3 秒没确认自动撤），上膛了就真结束
  func endProcess(_ process: SystemMonitorMath.ProcessUsage) {
    let ownPID = ProcessInfo.processInfo.processIdentifier
    guard
      !SystemMonitorMath.isProtectedProcess(
        pid: process.pid, name: process.name, ownPID: ownPID)
    else { return }
    guard armedPID == process.pid else {
      armedPID = process.pid
      disarmTask?.cancel()
      disarmTask = Task { [weak self] in
        try? await Task.sleep(for: .seconds(3))
        guard !Task.isCancelled else { return }
        self?.armedPID = nil
      }
      return
    }
    disarm()
    // 发信号前核对还是同一个进程（排行到点击之间 PID 被重用的概率极低，但防一下）
    guard SystemSampler.processName(pid: process.pid) == process.name else {
      notice = String(localized: "进程已经换了，没有结束")
      return
    }
    let name = displayName(for: process)
    // 应用类走 terminate 优雅退出（给它保存的机会），后台进程发 SIGTERM；都不强杀
    let sent: Bool
    if let app = NSRunningApplication(processIdentifier: process.pid), !app.isTerminated {
      sent = app.terminate()
    } else {
      sent = kill(process.pid, SIGTERM) == 0
    }
    notice =
      sent
      ? String(
        localized: "monitor.endedProcess", defaultValue: "已结束「\(name)」",
        comment: "运行监控：结束进程后的一句话")
      : String(
        localized: "monitor.endProcessFailed", defaultValue: "没能结束「\(name)」",
        comment: "运行监控：结束进程失败后的一句话")
  }

  private func disarm() {
    armedPID = nil
    disarmTask?.cancel()
    disarmTask = nil
  }
}

/// 运行监控插件本体：快捷键调出 / 收起面板，面板开着才采样
final class SystemMonitor {
  private let model = SystemMonitorModel()
  private let sampler = SystemSampler()
  private var sampling: Task<Void, Never>?
  /// 面板收起（空闲回收排一轮，同 App 快捷键）
  var onHide: (() -> Void)?

  // 不传 frameName：不记上次拖到的位置，每次调出都重新摆到鼠标旁边（present 的 anchor）
  private lazy var panel = TransientPanel { [unowned self] in
    let panel = OverlayPanel(
      size: NSSize(width: 560, height: 720),
      autoHide: .clickOutside, isPinned: { false },
      content: SystemMonitorView(model: model))
    panel.onHide = { [unowned self] in
      stopSampling()
      onHide?()
    }
    return panel
  }

  var isOpen: Bool { panel.panel?.isVisible == true }

  func toggle() {
    if isOpen {
      panel.panel?.dismiss()
    } else {
      // 悬浮在鼠标旁边：光标右下 12 pt，贴边翻到另一侧并夹进鼠标所在屏的可见区
      // （OverlayPanel.frame(near:) 的现成口径，同翻译浮窗「跟随鼠标」）
      panel.open().present(anchor: NSEvent.mouseLocation)
      startSampling()
    }
  }

  /// 插件移除：面板收起、采样停掉
  func stop() {
    panel.panel?.hide()
    stopSampling()
  }

  private func startSampling() {
    sampling?.cancel()
    let sampler = sampler
    sampling = Task { [weak self] in
      while !Task.isCancelled {
        let snapshot = await Task.detached(priority: .utility) { sampler.sample() }.value
        guard !Task.isCancelled else { return }
        self?.model.update(snapshot: snapshot)
        try? await Task.sleep(for: .seconds(1))
      }
    }
  }

  private func stopSampling() {
    sampling?.cancel()
    sampling = nil
    sampler.reset()
  }
}
