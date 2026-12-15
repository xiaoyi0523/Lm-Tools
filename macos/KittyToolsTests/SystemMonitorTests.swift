// 运行监控的纯函数：CPU 差分、网络速率、内存压力分档、字节 / 速率 / 开机时长格式化，
// 以及面板在鼠标旁边的定位（复用 OverlayPanel.frame(near:)）。
// 采样本身（Mach、IOKit、getifaddrs）不测，靠真机看面板。

import AppKit
import Foundation
import Testing

@testable import KittyTools

struct SystemMonitorTests {
  private typealias Ticks = SystemMonitorMath.CPUTicks

  @Test func cpuUsageDiff() {
    let before = [
      Ticks(user: 100, system: 50, idle: 800, nice: 50),
      Ticks(user: 0, system: 0, idle: 1000, nice: 0),
    ]
    let after = [
      Ticks(user: 200, system: 100, idle: 1600, nice: 100),
      Ticks(user: 250, system: 250, idle: 1500, nice: 0),
    ]
    // 第一核忙 200 / 总 1000，第二核忙 500 / 总 1000
    #expect(SystemMonitorMath.cpuUsage(previous: before, current: after) == [0.2, 0.5])
    // 核数对不上（热插拔 / 读错）不给数
    #expect(SystemMonitorMath.cpuUsage(previous: before, current: [after[0]]).isEmpty)
    // 总量没涨记 0，不除出一个假数
    #expect(SystemMonitorMath.cpuUsage(previous: before, current: before) == [0, 0])
  }

  @Test func networkRate() {
    #expect(SystemMonitorMath.rate(previous: 1000, current: 3000, seconds: 2) == 1000)
    // 接口重启计数回绕、时间没走：nil（界面显示占位）
    #expect(SystemMonitorMath.rate(previous: 3000, current: 1000, seconds: 1) == nil)
    #expect(SystemMonitorMath.rate(previous: 1000, current: 3000, seconds: 0) == nil)
  }

  @Test func memoryPressureBands() {
    #expect(SystemMonitorMath.memoryPressure(freeRatio: 0.5) == .normal)
    #expect(SystemMonitorMath.memoryPressure(freeRatio: 0.15) == .normal)
    #expect(SystemMonitorMath.memoryPressure(freeRatio: 0.1) == .tight)
    #expect(SystemMonitorMath.memoryPressure(freeRatio: 0.05) == .tight)
    #expect(SystemMonitorMath.memoryPressure(freeRatio: 0.01) == .critical)
  }

  @Test func formatting() {
    #expect(SystemMonitorMath.bytes(0) == "0 B")
    #expect(SystemMonitorMath.bytes(999) == "999 B")
    #expect(SystemMonitorMath.bytes(1500) == "1.5 KB")
    #expect(SystemMonitorMath.bytes(16_000_000_000) == "16.0 GB")
    #expect(SystemMonitorMath.rateText(nil) == "—")
    #expect(SystemMonitorMath.rateText(2500) == "2.5 KB/s")
    #expect(SystemMonitorMath.uptime(12 * 60).contains("12"))
    #expect(SystemMonitorMath.uptime(5 * 3600 + 20 * 60).contains("5"))
    #expect(SystemMonitorMath.uptime(3 * 86_400 + 4 * 3600).contains("3"))
  }

  @Test func proxyParsing() {
    typealias Math = SystemMonitorMath
    // 没开：空字典、默认路由走 Wi-Fi
    let off = Math.proxyStatus(settings: [:], primaryInterface: "en0")
    #expect(!off.isOn)
    #expect(off.endpoints.isEmpty)
    #expect(off.tunnelInterface == nil)
    // 开关关着但地址留着（代理软件关掉时的常见残留）不算开
    let stale = Math.proxyStatus(
      settings: ["SOCKSEnable": 0, "SOCKSProxy": "127.0.0.1", "SOCKSPort": 7890],
      primaryInterface: "en0")
    #expect(!stale.isOn)
    // HTTP/HTTPS 共用一个端口合并成一条，SOCKS 单列
    let on = Math.proxyStatus(
      settings: [
        "HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": 7890,
        "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 7890,
        "SOCKSEnable": 1, "SOCKSProxy": "127.0.0.1", "SOCKSPort": 7891,
      ], primaryInterface: "en0")
    #expect(on.isOn)
    #expect(on.endpoints == ["HTTP/HTTPS 127.0.0.1:7890", "SOCKS 127.0.0.1:7891"])
    #expect(on.label.contains("127.0.0.1:7890"))
    // 地址为空、端口缺失：空地址跳过，没端口只写地址
    let partial = Math.proxyStatus(
      settings: [
        "HTTPEnable": 1, "HTTPProxy": "  ", "HTTPPort": 8080,
        "SOCKSEnable": true, "SOCKSProxy": "10.0.0.2",
      ], primaryInterface: nil)
    #expect(partial.endpoints == ["SOCKS 10.0.0.2"])
    // PAC
    let pac = Math.proxyStatus(
      settings: [
        "ProxyAutoConfigEnable": 1,
        "ProxyAutoConfigURLString": "http://127.0.0.1:7890/pac",
      ], primaryInterface: "en0")
    #expect(pac.endpoints == ["PAC http://127.0.0.1:7890/pac"])
    // TUN：系统代理没开，默认路由走 utun 也算开，并标出网卡
    let tun = Math.proxyStatus(settings: [:], primaryInterface: "utun4")
    #expect(tun.isOn)
    #expect(tun.tunnelInterface == "utun4")
    #expect(tun.label.contains("utun4"))
    // 系统代理 + 隧道同时开：两样都列
    let both = Math.proxyStatus(
      settings: ["SOCKSEnable": 1, "SOCKSProxy": "127.0.0.1", "SOCKSPort": 7890],
      primaryInterface: "ipsec0")
    #expect(both.endpoints == ["SOCKS 127.0.0.1:7890"])
    #expect(both.tunnelInterface == "ipsec0")
  }

  @Test func processRanking() {
    typealias Math = SystemMonitorMath
    // 1 秒里烧了 0.5 秒 CPU = 50%，多线程烧 2.5 秒 = 250%（照活动监视器口径）
    #expect(Math.cpuPercent(previousTime: 1_000_000_000, currentTime: 1_500_000_000, seconds: 1) == 50)
    #expect(Math.cpuPercent(previousTime: 0, currentTime: 2_500_000_000, seconds: 1) == 250)
    // 计数倒退（PID 重用）、时间没走：nil
    #expect(Math.cpuPercent(previousTime: 200, currentTime: 100, seconds: 1) == nil)
    #expect(Math.cpuPercent(previousTime: 0, currentTime: 100, seconds: 0) == nil)

    let list = [
      Math.ProcessUsage(pid: 10, name: "甲", cpuPercent: 30, memoryBytes: 100),
      Math.ProcessUsage(pid: 11, name: "乙", cpuPercent: nil, memoryBytes: 900),
      Math.ProcessUsage(pid: 12, name: "丙", cpuPercent: 80, memoryBytes: 200),
      Math.ProcessUsage(pid: 13, name: "丁", cpuPercent: 30, memoryBytes: 500),
    ]
    // 按 CPU：高的在前，同值内存大的在前，没差分的排最后
    #expect(Math.topProcesses(list, byMemory: false, limit: 8).map(\.pid) == [12, 13, 10, 11])
    // 按内存；limit 截断
    #expect(Math.topProcesses(list, byMemory: true, limit: 2).map(\.pid) == [11, 13])

    // 受保护：自己、系统关键进程、pid 1；普通进程不保护
    #expect(Math.isProtectedProcess(pid: 42, name: "Kitty Tools", ownPID: 42))
    #expect(Math.isProtectedProcess(pid: 1, name: "launchd", ownPID: 42))
    #expect(Math.isProtectedProcess(pid: 99, name: "Dock", ownPID: 42))
    #expect(!Math.isProtectedProcess(pid: 99, name: "微信", ownPID: 42))
  }

  /// 面板悬浮在鼠标旁边（560×720）：默认光标右下 12 pt，贴右 / 下边翻到另一侧，
  /// 始终整块落在鼠标所在屏的可见区里（内缩 8 pt）
  @Test func panelBesideMouse() {
    let visible = NSRect(x: 0, y: 0, width: 1512, height: 900)
    let size = NSSize(width: 560, height: 720)
    // 屏幕中间：左上角在光标右下 12 pt，不压住指针
    #expect(
      OverlayPanel.frame(near: NSPoint(x: 700, y: 700), size: size, in: visible)
        == NSRect(x: 712, y: 172, width: 560, height: 720))
    // 贴右边缘：翻到光标左侧
    #expect(
      OverlayPanel.frame(near: NSPoint(x: 1450, y: 700), size: size, in: visible)
        == NSRect(x: 878, y: 172, width: 560, height: 720))
    // 贴下边缘：翻到光标上方
    #expect(
      OverlayPanel.frame(near: NSPoint(x: 700, y: 100), size: size, in: visible)
        == NSRect(x: 712, y: 112, width: 560, height: 720))
    // 右下角：两侧都翻，整块仍在可见区内
    let corner = OverlayPanel.frame(near: NSPoint(x: 1450, y: 100), size: size, in: visible)
    #expect(corner == NSRect(x: 878, y: 112, width: 560, height: 720))
    #expect(visible.insetBy(dx: 8, dy: 8).contains(corner))
    // 多屏：可见区原点不在 (0,0) 时按那块屏算
    let second = NSRect(x: 1512, y: 0, width: 1920, height: 1080)
    #expect(
      OverlayPanel.frame(near: NSPoint(x: 1600, y: 900), size: size, in: second)
        == NSRect(x: 1612, y: 168, width: 560, height: 720))
  }
}
