// 网络测速的纯函数：Mbps 换算、延迟中位与抖动、稳态速率（跳过爬坡）、实时速率、格式化。

import Foundation
import Testing

@testable import KittyTools

struct SpeedTestTests {
  @Test func mbpsConversion() {
    // 12.5 MB 用 1 秒 = 100 Mbps
    #expect(SpeedTestMath.mbps(bytes: 12_500_000, seconds: 1) == 100)
    #expect(SpeedTestMath.mbps(bytes: 0, seconds: 1) == 0)
    #expect(SpeedTestMath.mbps(bytes: 1000, seconds: 0) == 0)
  }

  @Test func medianAndJitter() {
    #expect(SpeedTestMath.median([]) == nil)
    #expect(SpeedTestMath.median([30, 10, 20]) == 20)
    #expect(SpeedTestMath.median([10, 20, 30, 40]) == 25)
    // 相邻差 10、20、10，平均约 13.3
    let jitter = SpeedTestMath.jitter([10, 20, 40, 30])
    #expect(abs(jitter - 40.0 / 3) < 0.001)
    #expect(SpeedTestMath.jitter([10]) == 0)
  }

  @Test func steadyRateSkipsWarmup() {
    // 第 1 秒只跑了 1 MB（爬坡），之后每秒 12.5 MB：稳态应是 100 Mbps，不是全程平均
    let points: [(TimeInterval, Int64)] = [
      (0, 0), (1, 1_000_000), (2, 13_500_000), (3, 26_000_000),
    ]
    #expect(SpeedTestMath.steadyMbps(points: points) == 100)
  }

  @Test func steadyRateShortRunUsesWholeSpan() {
    // 总时长 1 秒（流量上限先到）：退回全程平均，12.5 MB / 1 秒 = 100 Mbps
    let points: [(TimeInterval, Int64)] = [(0, 0), (1, 12_500_000)]
    #expect(SpeedTestMath.steadyMbps(points: points) == 100)
    #expect(SpeedTestMath.steadyMbps(points: []) == 0)
    #expect(SpeedTestMath.steadyMbps(points: [(0, 0)]) == 0)
  }

  @Test func recentRate() {
    let points: [(TimeInterval, Int64)] = [
      (0, 0), (1, 1_000_000), (2, 13_500_000), (3, 26_000_000),
    ]
    // 最近 1 秒（2→3 秒）跑了 12.5 MB = 100 Mbps
    #expect(SpeedTestMath.recentMbps(points: points, now: 3) == 100)
    #expect(SpeedTestMath.recentMbps(points: [], now: 3) == 0)
  }

  @Test func formatting() {
    #expect(SpeedTestMath.mbpsText(nil) == "—")
    #expect(SpeedTestMath.mbpsText(9.96) == "10.0")
    #expect(SpeedTestMath.mbpsText(123.4) == "123")
    #expect(SpeedTestMath.msText(nil) == "—")
    #expect(SpeedTestMath.msText(23.6) == "24")
  }
}
