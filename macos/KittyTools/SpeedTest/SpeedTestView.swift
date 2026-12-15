// 网络测速面板的内容：黑白极简。顶上代理标签（这次测的是代理线路还是直连），
// 中间大数字是当前阶段的实时 / 最终速率，下面下载、上传、延迟、抖动四格，
// 实时曲线一排小柱。打开不自动测，点「开始测速」才跑（费流量，先说清）。

import SwiftUI

struct SpeedTestView: View {
  let model: SpeedTestModel
  let start: () -> Void
  let cancel: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      header
      proxyBadge
      headline
      curve
      grid
      if case .failed(let message) = model.phase {
        Text(message)
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
      }
      if let last = model.lastResult, !model.isRunning {
        Text(
          "上次：下载 \(SpeedTestMath.mbpsText(last.downloadMbps)) · 上传 \(SpeedTestMath.mbpsText(last.uploadMbps)) Mbps · 延迟 \(SpeedTestMath.msText(last.latencyMs)) ms（\(last.proxyLabel)）"
        )
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .lineLimit(2)
      }
      Spacer(minLength: 0)
      footer
    }
    .padding(18)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
  }

  private var header: some View {
    HStack(spacing: 8) {
      Image(systemName: "speedometer")
        .font(.system(size: 16, weight: .semibold))
      Text("网络测速")
        .font(.system(size: 16, weight: .semibold))
      Spacer()
      Text("Esc 关闭")
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
    }
  }

  /// 代理小标签：同运行监控网络卡片那一颗（开着黑胶囊、没开灰胶囊）
  private var proxyBadge: some View {
    HStack(spacing: 5) {
      Circle()
        .fill(model.proxy.isOn ? Color(nsColor: .windowBackgroundColor) : Color.secondary)
        .frame(width: 6, height: 6)
      Text(model.proxy.label)
        .font(.system(size: 10.5).monospacedDigit())
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }
    .foregroundStyle(
      model.proxy.isOn ? Color(nsColor: .windowBackgroundColor) : Color.secondary)
    .padding(.horizontal, 8)
    .padding(.vertical, 3)
    .background(
      Capsule().fill(
        model.proxy.isOn ? Color.primary.opacity(0.85) : Color.primary.opacity(0.08)))
  }

  /// 大数字：测着时是实时速率，测完停在下载结果；旁边标当前阶段
  private var headline: some View {
    VStack(alignment: .leading, spacing: 2) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text(SpeedTestMath.mbpsText(headlineMbps))
          .font(.system(size: 44, weight: .semibold).monospacedDigit())
        Text("Mbps")
          .font(.system(size: 14))
          .foregroundStyle(.secondary)
      }
      Text(phaseTitle)
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
    }
  }

  private var headlineMbps: Double? {
    switch model.phase {
    case .download, .upload: model.liveMbps
    case .done: model.downloadMbps
    case .idle, .latency, .failed: model.downloadMbps
    }
  }

  private var phaseTitle: String {
    switch model.phase {
    case .idle: String(localized: "点开始测速，测下载、上传和延迟")
    case .latency: String(localized: "正在量延迟…")
    case .download: String(localized: "正在测下载…")
    case .upload: String(localized: "正在测上传…")
    case .done: String(localized: "测完了，这是下载速度")
    case .failed: String(localized: "这次没测成")
    }
  }

  /// 实时曲线：一排小柱，高度按本轮最大值归一；没数据时留一行占位高度，面板不跳
  private var curve: some View {
    let peak = max(model.samples.max() ?? 0, 1)
    return HStack(alignment: .bottom, spacing: 2) {
      if model.samples.isEmpty {
        Capsule().fill(Color.primary.opacity(0.08))
          .frame(height: 4)
      } else {
        ForEach(Array(model.samples.enumerated()), id: \.offset) { _, value in
          Capsule().fill(Color.primary.opacity(0.75))
            .frame(width: 5, height: max(4, 44 * value / peak))
        }
      }
    }
    .frame(height: 48, alignment: .bottomLeading)
    .animation(.easeOut(duration: 0.2), value: model.samples.count)
  }

  private var grid: some View {
    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 14) {
      cell("下载", "\(SpeedTestMath.mbpsText(model.downloadMbps)) Mbps")
      cell("上传", "\(SpeedTestMath.mbpsText(model.uploadMbps)) Mbps")
      cell("延迟", "\(SpeedTestMath.msText(model.latencyMs)) ms")
      cell("抖动", "\(SpeedTestMath.msText(model.jitterMs)) ms")
    }
  }

  private func cell(_ title: LocalizedStringKey, _ value: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(title)
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(.secondary)
      Text(value)
        .font(.system(size: 17, weight: .semibold).monospacedDigit())
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(12)
    .background(
      RoundedRectangle(cornerRadius: Style.Radius.card)
        .fill(Color.primary.opacity(0.05)))
  }

  private var footer: some View {
    HStack(spacing: 10) {
      if model.isRunning {
        Button("取消", action: cancel)
      } else {
        if model.phase == .done {
          Button("再测一次", action: start).keyboardShortcut(.defaultAction)
        } else {
          Button("开始测速", action: start).keyboardShortcut(.defaultAction)
        }
      }
      Spacer()
      Text("走 Cloudflare 测速节点 · 最多约 120 MB 流量")
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
    }
  }
}
