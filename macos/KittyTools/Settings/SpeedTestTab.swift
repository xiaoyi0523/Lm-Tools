// 设置 › 网络测速：面板测什么、快捷键在哪改，最后「关于这个插件」（移除）。
// 本身没有要调的开关——打开面板不测，点开始才跑，关掉取消。

import SwiftUI

struct SpeedTestTab: View {
  var body: some View {
    Form {
      Section {
        LabeledContent {
          Text(HotKeyAction.speedTest.hotKey?.display ?? String(localized: "没设"))
            .foregroundStyle(.secondary)
        } label: {
          Text("打开面板")
          Text("测下载、上传速度和延迟；开着系统代理就测代理线路，面板上会标出来")
        }
        .settingsAnchor(.speedTestOpen)
      } header: {
        InfoHeader(
          "面板",
          info: "快捷键在 设置 › 快捷键 里改。打开面板不自动测速，点开始才跑，一次最多约 120 MB 流量（慢线路按时长停、花的少）。测速走 Cloudflare 公开节点，会带上系统代理设置。")
      }
      PluginAboutSection(plugin: .speedTest)
    }
    .formStyle(.grouped)
    .settingsScrollTarget()
  }
}
