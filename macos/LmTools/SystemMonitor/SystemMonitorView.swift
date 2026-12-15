// 运行监控面板的内容：黑白极简，七组读数——CPU（总占用 + 每核小条）、进程占用排行（带应用图标）、
// 内存、存储、网络、电池、系统。内容高过面板时整块可滚。
// 每秒换一份 SystemSnapshot 重画；第一帧差分没出来，速率和 CPU 显示「—」。

import SwiftUI

struct SystemMonitorView: View {
  let model: SystemMonitorModel

  var body: some View {
    ScrollView(.vertical, showsIndicators: false) {
      content
    }
  }

  private var content: some View {
    VStack(alignment: .leading, spacing: 14) {
      header
      if let snapshot = model.snapshot {
        cpu(snapshot)
        processes(snapshot)
        HStack(alignment: .top, spacing: 14) {
          memory(snapshot)
          disk(snapshot)
        }
        HStack(alignment: .top, spacing: 14) {
          network(snapshot)
          battery(snapshot)
        }
        system(snapshot)
      } else {
        Text("正在读取…")
          .font(.system(size: 13))
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
    .padding(18)
    .frame(maxWidth: .infinity, alignment: .topLeading)
  }

  private var header: some View {
    HStack(spacing: 8) {
      Image(systemName: "gauge.with.dots.needle.33percent")
        .font(.system(size: 16, weight: .semibold))
      Text("运行监控")
        .font(.system(size: 16, weight: .semibold))
      Spacer()
      Text("每秒刷新 · Esc 关闭")
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
    }
  }

  // MARK: 各组

  private func cpu(_ snapshot: SystemSnapshot) -> some View {
    section("CPU") {
      HStack(alignment: .firstTextBaseline, spacing: 10) {
        Text(percent(snapshot.cpuTotal))
          .font(.system(size: 28, weight: .semibold).monospacedDigit())
        if !snapshot.loadAverage.isEmpty {
          Text(
            "负载 \(snapshot.loadAverage.map { String(format: "%.2f", $0) }.joined(separator: " / "))"
          )
          .font(.system(size: 11).monospacedDigit())
          .foregroundStyle(.secondary)
        }
        Spacer()
        Text("\(snapshot.cpuCores.count) 核")
          .font(.system(size: 11))
          .foregroundStyle(.secondary)
      }
      if !snapshot.cpuCores.isEmpty {
        LazyVGrid(
          columns: [GridItem(.adaptive(minimum: 52), spacing: 8)], spacing: 6
        ) {
          ForEach(Array(snapshot.cpuCores.enumerated()), id: \.offset) { index, value in
            VStack(alignment: .leading, spacing: 3) {
              bar(value)
              Text("\(index + 1) · \(percent(value))")
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.secondary)
            }
          }
        }
      }
    }
  }

  /// 进程占用排行：图标 + 名字 + CPU% + 内存，可切换按 CPU / 内存排；
  /// 行尾结束按钮两下确认（第一下上膛变「确认结束？」），受保护的进程不给按钮
  private func processes(_ snapshot: SystemSnapshot) -> some View {
    let ranked = SystemMonitorMath.topProcesses(
      snapshot.processes, byMemory: model.sortByMemory, limit: 8)
    return section("进程占用") {
      HStack(spacing: 8) {
        Picker("", selection: Binding(
          get: { model.sortByMemory },
          set: { model.sortByMemory = $0 })
        ) {
          Text("按 CPU").tag(false)
          Text("按内存").tag(true)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: 150)
        Spacer()
        if let notice = model.notice {
          Text(notice)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
      }
      if ranked.isEmpty {
        Text("正在读取…")
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
      }
      ForEach(ranked) { process in
        processRow(process)
      }
      Text("只显示当前用户的进程")
        .font(.system(size: 10))
        .foregroundStyle(.secondary)
    }
  }

  private func processRow(_ process: SystemMonitorMath.ProcessUsage) -> some View {
    let ownPID = ProcessInfo.processInfo.processIdentifier
    let protected = SystemMonitorMath.isProtectedProcess(
      pid: process.pid, name: process.name, ownPID: ownPID)
    let armed = model.armedPID == process.pid
    return HStack(spacing: 8) {
      // 应用图标（模型里缓存）；守护进程 / 命令行取不到图标时给齿轮符号，不留空白
      if let icon = model.icons[process.pid] {
        Image(nsImage: icon)
          .resizable()
          .frame(width: 18, height: 18)
      } else {
        Image(systemName: "gearshape.fill")
          .font(.system(size: 13))
          .foregroundStyle(.secondary)
          .frame(width: 18, height: 18)
      }
      Text(model.displayName(for: process))
        .font(.system(size: 12))
        .lineLimit(1)
        .truncationMode(.tail)
      Spacer(minLength: 4)
      Text(process.cpuPercent.map { String(format: "%.1f%%", $0) } ?? "—")
        .font(.system(size: 12).monospacedDigit())
        .frame(width: 58, alignment: .trailing)
      Text(SystemMonitorMath.bytes(process.memoryBytes))
        .font(.system(size: 12).monospacedDigit())
        .foregroundStyle(.secondary)
        .frame(width: 72, alignment: .trailing)
      if protected {
        Color.clear.frame(width: 22, height: 18)
      } else if armed {
        Button("确认结束？") { model.endProcess(process) }
          .buttonStyle(.plain)
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(.red)
          .help("再点一下结束这个进程")
      } else {
        Button {
          model.endProcess(process)
        } label: {
          Image(systemName: "xmark.circle.fill")
            .font(.system(size: 14))
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .frame(width: 22)
        .help("结束这个进程（要点两下确认）")
      }
    }
    .frame(height: 22)
  }

  private func memory(_ snapshot: SystemSnapshot) -> some View {
    let pressure = SystemMonitorMath.memoryPressure(freeRatio: snapshot.memoryFreeRatio)
    return section("内存") {
      row(
        "已用",
        "\(SystemMonitorMath.bytes(snapshot.memoryUsed)) / \(SystemMonitorMath.bytes(snapshot.memoryTotal))"
      )
      bar(
        snapshot.memoryTotal > 0
          ? Double(snapshot.memoryUsed) / Double(snapshot.memoryTotal) : 0)
      row("压力", pressure.title)
      row("交换", SystemMonitorMath.bytes(snapshot.swapUsed))
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func disk(_ snapshot: SystemSnapshot) -> some View {
    section("存储") {
      row(
        "已用",
        "\(SystemMonitorMath.bytes(snapshot.diskUsed)) / \(SystemMonitorMath.bytes(snapshot.diskTotal))"
      )
      bar(
        snapshot.diskTotal > 0 ? Double(snapshot.diskUsed) / Double(snapshot.diskTotal) : 0)
      row("可用", SystemMonitorMath.bytes(snapshot.diskFree))
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func network(_ snapshot: SystemSnapshot) -> some View {
    section("网络") {
      proxyBadge(snapshot.proxy)
      row("下载", "↓ \(SystemMonitorMath.rateText(snapshot.networkDown))")
      row("上传", "↑ \(SystemMonitorMath.rateText(snapshot.networkUp))")
      row("本机 IP", snapshot.ipAddress ?? "—")
      if let wifi = snapshot.wifiName {
        row("Wi-Fi", wifi)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  /// 代理小标签：开着是黑胶囊白字、没开是灰胶囊（黑白极简，不上彩色）
  private func proxyBadge(_ proxy: SystemMonitorMath.ProxyStatus) -> some View {
    HStack(spacing: 5) {
      Circle()
        .fill(proxy.isOn ? Color(nsColor: .windowBackgroundColor) : Color.secondary)
        .frame(width: 6, height: 6)
      Text(proxy.label)
        .font(.system(size: 10.5).monospacedDigit())
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }
    .foregroundStyle(
      proxy.isOn ? Color(nsColor: .windowBackgroundColor) : Color.secondary)
    .padding(.horizontal, 8)
    .padding(.vertical, 3)
    .background(
      Capsule().fill(
        proxy.isOn ? Color.primary.opacity(0.85) : Color.primary.opacity(0.08)))
  }

  private func battery(_ snapshot: SystemSnapshot) -> some View {
    section("电池") {
      if let percent = snapshot.batteryPercent {
        row("电量", "\(percent)%")
        bar(Double(percent) / 100)
        row("状态", batteryState(snapshot))
        if let minutes = snapshot.batteryMinutes {
          row(
            snapshot.batteryCharging ? "充满还要" : "还能用",
            minutes >= 60 ? "\(minutes / 60) 小时 \(minutes % 60) 分" : "\(minutes) 分钟")
        }
      } else {
        Text("没有内建电池")
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func batteryState(_ snapshot: SystemSnapshot) -> String {
    if snapshot.batteryCharging { return String(localized: "充电中") }
    if snapshot.batteryPlugged { return String(localized: "接着电源") }
    return String(localized: "使用电池")
  }

  private func system(_ snapshot: SystemSnapshot) -> some View {
    section("系统") {
      HStack(spacing: 18) {
        row("版本", snapshot.osVersion)
        row("开机", SystemMonitorMath.uptime(snapshot.uptime))
        if let count = snapshot.processCount {
          row("进程", "\(count)")
        }
        Spacer()
      }
    }
  }

  // MARK: 小件

  private func section<Content: View>(
    _ title: LocalizedStringKey, @ViewBuilder content: () -> Content
  ) -> some View {
    VStack(alignment: .leading, spacing: 7) {
      Text(title)
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(.secondary)
      content()
    }
    .padding(12)
    .background(
      RoundedRectangle(cornerRadius: Style.Radius.card)
        .fill(Color.primary.opacity(0.05)))
  }

  private func row(_ label: LocalizedStringKey, _ value: String) -> some View {
    HStack(spacing: 8) {
      Text(label)
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
      Spacer(minLength: 4)
      Text(value)
        .font(.system(size: 12).monospacedDigit())
        .lineLimit(1)
    }
  }

  /// 一根占用条：黑底填充、灰底衬（黑白极简，不上彩色）
  private func bar(_ fraction: Double) -> some View {
    GeometryReader { geometry in
      ZStack(alignment: .leading) {
        Capsule().fill(Color.primary.opacity(0.12))
        Capsule().fill(Color.primary.opacity(0.75))
          .frame(width: geometry.size.width * min(max(fraction, 0), 1))
      }
    }
    .frame(height: 5)
    .animation(.easeOut(duration: 0.3), value: fraction)
  }

  private func percent(_ value: Double?) -> String {
    guard let value else { return "—" }
    return "\(Int((value * 100).rounded()))%"
  }
}
