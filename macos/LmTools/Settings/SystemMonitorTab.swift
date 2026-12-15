// 设置 › 运行监控：面板里看什么、快捷键在哪改，最后「关于这个插件」（移除）。
// 本身没有要调的开关——面板开着才采样，关掉零常驻。

import SwiftUI

struct SystemMonitorTab: View {
  var body: some View {
    Form {
      Section {
        LabeledContent {
          Text(HotKeyAction.systemMonitor.hotKey?.display ?? String(localized: "没设"))
            .foregroundStyle(.secondary)
        } label: {
          Text("打开面板")
          Text("CPU、内存、存储、网络、电池和系统状态，每秒刷新；Esc 或再按一次快捷键关闭")
        }
        .settingsAnchor(.systemMonitorOpen)
      } header: {
        InfoHeader(
          "面板",
          info: "快捷键在 设置 › 快捷键 里改。面板开着时才采样，关掉就停，不占后台。温度和风扇普通权限读不到，面板里没有这两项。")
      }
      PluginAboutSection(plugin: .systemMonitor)
    }
    .formStyle(.grouped)
    .settingsScrollTarget()
  }
}
