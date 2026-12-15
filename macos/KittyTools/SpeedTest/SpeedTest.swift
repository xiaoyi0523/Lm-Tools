// 网络测速（插件）：快捷键在鼠标旁边调出一块面板，点「开始测速」才真跑——打开面板不费流量。
// 测速走 Cloudflare 公开测速端点（speed.cloudflare.com 的 __down / __up，官方测速页同款）：
// 先几次小请求量延迟，再四条连接并行下载、上传，流式计数算实时速率，结果取跳过开头爬坡后的稳态速率。
// 代理：会话显式带上系统代理设置（CFNetworkCopySystemProxySettings），开着系统代理测的就是代理线路；
// TUN 模式流量自动进隧道，测的自然也是代理后的速度。面板顶上挂代理标签（复用运行监控的检测），
// 让用户知道这次测的是哪条线。只给单个 App 设的代理、环境变量代理认不出，也测不到（同运行监控的口径）。

import AppKit
import CFNetwork
import Foundation
import Observation

/// 一次测速的结果（上次记录只留内存，关面板不丢、退出 App 就没了）
struct SpeedTestResult: Equatable, Sendable {
  var downloadMbps: Double
  var uploadMbps: Double
  var latencyMs: Double
  var jitterMs: Double
  var finishedAt: Date
  /// 测的时候的代理状态文案（「代理已开启 · SOCKS …」/「未开启代理」），和结果一起留着对照
  var proxyLabel: String
}

/// 速率与延迟的纯函数（单测锁住）
nonisolated enum SpeedTestMath {
  /// 字节数 + 秒数 → Mbps（十进制兆比特，同测速站口径）
  static func mbps(bytes: Int64, seconds: TimeInterval) -> Double {
    guard bytes > 0, seconds > 0 else { return 0 }
    return Double(bytes) * 8 / seconds / 1_000_000
  }

  /// 中位数（延迟取中位，躲开偶发的一次慢请求）；空数组 nil
  static func median(_ values: [Double]) -> Double? {
    guard !values.isEmpty else { return nil }
    let sorted = values.sorted()
    let middle = sorted.count / 2
    return sorted.count % 2 == 1 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
  }

  /// 抖动：相邻两次延迟差的平均；不足两次是 0
  static func jitter(_ values: [Double]) -> Double {
    guard values.count > 1 else { return 0 }
    let diffs = zip(values, values.dropFirst()).map { abs($1 - $0) }
    return diffs.reduce(0, +) / Double(diffs.count)
  }

  /// 稳态速率：累计字节曲线跳过开头 warmup 秒的爬坡（TCP 慢启动、代理建连），
  /// 拿 warmup 时刻到结束的字节数除以时长。总时长太短（流量上限先到）时退回全程平均。
  /// points 是 (距开始秒数, 累计字节)，按时间排好
  static func steadyMbps(points: [(TimeInterval, Int64)], warmup: TimeInterval = 1) -> Double {
    guard let first = points.first, let last = points.last, last.0 > first.0 else { return 0 }
    let total = last.1 - first.1
    guard last.0 - first.0 > warmup + 0.5,
      let warm = points.last(where: { $0.0 - first.0 <= warmup })
    else {
      return mbps(bytes: total, seconds: last.0 - first.0)
    }
    return mbps(bytes: last.1 - warm.1, seconds: last.0 - warm.0)
  }

  /// 最近 window 秒的实时速率（面板上跳动的数字和曲线）；点不够时拿全程
  static func recentMbps(
    points: [(TimeInterval, Int64)], now: TimeInterval, window: TimeInterval = 1
  ) -> Double {
    guard let last = points.last else { return 0 }
    let base = points.last(where: { $0.0 <= now - window }) ?? points.first!
    guard last.0 > base.0 else { return 0 }
    return mbps(bytes: last.1 - base.1, seconds: last.0 - base.0)
  }

  /// Mbps 写成人看的：100 以上不带小数，100 以下一位
  static func mbpsText(_ value: Double?) -> String {
    guard let value else { return "—" }
    return value >= 100
      ? String(format: "%.0f", value) : String(format: "%.1f", value)
  }

  /// 延迟毫秒：一位小数以下四舍五入成整数，测速站都这么报
  static func msText(_ value: Double?) -> String {
    guard let value else { return "—" }
    return "\(Int(value.rounded()))"
  }
}

/// 面板模型：阶段、实时速率、曲线采样、上次结果、当前代理状态
@Observable final class SpeedTestModel {
  enum Phase: Equatable {
    case idle
    case latency
    case download
    case upload
    case done
    case failed(String)
  }

  var phase: Phase = .idle
  /// 实时速率（Mbps），下载 / 上传阶段每 0.25 秒更新
  var liveMbps: Double = 0
  /// 实时曲线采样（当前阶段的速率序列，换阶段清掉）
  var samples: [Double] = []
  var latencyMs: Double?
  var jitterMs: Double?
  var downloadMbps: Double?
  var uploadMbps: Double?
  var lastResult: SpeedTestResult?
  var proxy = SystemMonitorMath.ProxyStatus()

  var isRunning: Bool {
    switch phase {
    case .latency, .download, .upload: true
    case .idle, .done, .failed: false
    }
  }
}

/// 一次传输的字节计数：四条连接并行，委托回调只记累计字节和时间点，数据本身直接丢掉。
/// 回调投递到主队列（同 LinkPreview.Fetcher）：只加计数、不存数据，主线程成本是每次回调一次加法
@MainActor private final class TransferCounter: NSObject, URLSessionDataDelegate {
  private(set) var totalBytes: Int64 = 0
  private(set) var points: [(TimeInterval, Int64)] = []
  private(set) var failure: String?
  private let startedAt = Date.now
  private var sentByTask: [Int: Int64] = [:]
  private var remaining = 0
  private var continuation: CheckedContinuation<Void, Never>?
  private var stopped = false
  /// 流量上限：到了就停（快线路不用真跑满时长，省流量）
  var byteCap: Int64 = .max
  var onCapReached: (() -> Void)?

  var elapsed: TimeInterval { Date.now.timeIntervalSince(startedAt) }

  /// 等全部连接结束（正常跑完、到上限被停、或被取消都算结束；失败原因看 failure）
  func wait(forTasks count: Int) async {
    remaining = count
    guard remaining > 0 else { return }
    await withCheckedContinuation { continuation = $0 }
  }

  private func record() {
    let now = elapsed
    // 时间点最多每 0.1 秒记一个：曲线和稳态计算够用，不攒几万个点
    if let last = points.last, now - last.0 < 0.1 {
      points[points.count - 1] = (now, totalBytes)
    } else {
      points.append((now, totalBytes))
    }
    if totalBytes >= byteCap, !stopped {
      stopped = true
      onCapReached?()
    }
  }

  private func finishOne(error: (any Error)?) {
    // 自己停的（到上限 / 取消）完成回调带「已取消」，不算失败
    if let error, !stopped, failure == nil,
      (error as? URLError)?.code != .cancelled
    {
      failure = error.localizedDescription
    }
    remaining -= 1
    if remaining <= 0 {
      continuation?.resume()
      continuation = nil
    }
  }

  nonisolated func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
  ) {
    MainActor.assumeIsolated {
      if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode),
        failure == nil
      {
        failure = String(
          localized: "speedTest.httpError", defaultValue: "测速服务器返回 \(http.statusCode)",
          comment: "网络测速：端点返回非 2xx，如 测速服务器返回 403")
        completionHandler(.cancel)
      } else {
        completionHandler(.allow)
      }
    }
  }

  nonisolated func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data
  ) {
    MainActor.assumeIsolated {
      totalBytes += Int64(data.count)
      record()
    }
  }

  nonisolated func urlSession(
    _ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
    totalBytesSent: Int64, totalBytesExpectedToSend: Int64
  ) {
    MainActor.assumeIsolated {
      // totalBytesSent 是这条连接的累计，几条连接各记各的、加增量
      let previous = sentByTask[task.taskIdentifier] ?? 0
      sentByTask[task.taskIdentifier] = totalBytesSent
      totalBytes += max(totalBytesSent - previous, 0)
      record()
    }
  }

  nonisolated func urlSession(
    _ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?
  ) {
    MainActor.assumeIsolated { finishOne(error: error) }
  }
}

/// 网络测速插件本体：快捷键调出 / 收起面板，点开始才测，关面板取消正在跑的测速
final class SpeedTest {
  private let model = SpeedTestModel()
  private var run: Task<Void, Never>?
  private var session: URLSession?
  /// 面板收起（空闲回收排一轮，同运行监控）
  var onHide: (() -> Void)?

  // 不传 frameName：每次调出都重新摆到鼠标旁边（同运行监控）
  private lazy var panel = TransientPanel { [unowned self] in
    let panel = OverlayPanel(
      size: NSSize(width: 420, height: 500),
      autoHide: .clickOutside, isPinned: { false },
      content: SpeedTestView(
        model: model, start: { [unowned self] in start() },
        cancel: { [unowned self] in cancel() }))
    panel.onHide = { [unowned self] in
      cancel()
      onHide?()
    }
    return panel
  }

  var isOpen: Bool { panel.panel?.isVisible == true }

  func toggle() {
    if isOpen {
      panel.panel?.dismiss()
    } else {
      model.proxy = SystemSampler.proxyStatus()
      panel.open().present(anchor: NSEvent.mouseLocation)
    }
  }

  /// 插件移除：面板收起、测速取消
  func stop() {
    panel.panel?.hide()
    cancel()
  }

  func cancel() {
    run?.cancel()
    run = nil
    session?.invalidateAndCancel()
    session = nil
    if model.isRunning { model.phase = .idle }
  }

  // MARK: 测速流程

  /// 端点与规模：四条连接并行把线路跑满；每方向最多约 6 秒，流量上限先到先停。
  /// 最坏流量下载约 80 MB + 上传约 40 MB，慢线路按时长截断、实际花的少得多
  private enum Plan {
    static let streams = 4
    static let downloadBytesPerStream = 25_000_000
    static let uploadBytesPerStream = 25_000_000
    static let downloadCap: Int64 = 80_000_000
    static let uploadCap: Int64 = 40_000_000
    static let phaseSeconds: TimeInterval = 6
    static let pingCount = 5
  }

  private func start() {
    guard !model.isRunning else { return }
    model.proxy = SystemSampler.proxyStatus()
    model.latencyMs = nil
    model.jitterMs = nil
    model.downloadMbps = nil
    model.uploadMbps = nil
    model.samples = []
    model.liveMbps = 0
    let session = Self.makeSession()
    self.session = session
    run = Task { [weak self] in
      guard let self else { return }
      await perform(session: session)
    }
  }

  /// 会话显式带系统代理设置：开着系统代理就走代理测，关着就直连——不绕过、也不自己猜。
  /// 每次开始测速新建会话，代理开关刚切过也认最新的
  private static func makeSession() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpCookieAcceptPolicy = .never
    configuration.httpShouldSetCookies = false
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.timeoutIntervalForRequest = 15
    configuration.timeoutIntervalForResource = 30
    configuration.httpMaximumConnectionsPerHost = Plan.streams + 2
    if let proxy = CFNetworkCopySystemProxySettings()?.takeRetainedValue() {
      configuration.connectionProxyDictionary = proxy as [AnyHashable: Any]
    }
    return URLSession(configuration: configuration)
  }

  private func perform(session: URLSession) async {
    defer {
      session.finishTasksAndInvalidate()
      if self.session === session { self.session = nil }
    }
    // 延迟：几次小请求，取中位；一次都通不了就报失败（多半是代理或网络本身不通）
    model.phase = .latency
    var pings: [Double] = []
    for _ in 0..<Plan.pingCount {
      if Task.isCancelled { return }
      if let ms = await ping(session: session) { pings.append(ms) }
    }
    guard let latency = SpeedTestMath.median(pings) else {
      if !Task.isCancelled {
        model.phase = .failed(
          String(localized: "连不上测速服务器，检查网络或代理设置"))
      }
      return
    }
    model.latencyMs = latency
    model.jitterMs = SpeedTestMath.jitter(pings)

    model.phase = .download
    guard let download = await transfer(session: session, uploading: false) else { return }
    model.downloadMbps = download

    model.phase = .upload
    guard let upload = await transfer(session: session, uploading: true) else { return }
    model.uploadMbps = upload

    model.phase = .done
    model.lastResult = SpeedTestResult(
      downloadMbps: download, uploadMbps: upload, latencyMs: latency,
      jitterMs: model.jitterMs ?? 0, finishedAt: .now, proxyLabel: model.proxy.label)
  }

  /// 一次小请求量往返毫秒；失败 nil（不重试，几次里取中位本来就容错）
  private func ping(session: URLSession) async -> Double? {
    var request = URLRequest(url: Self.url(path: "__down", bytes: 1000))
    request.timeoutInterval = 10
    let started = Date.now
    guard let (_, response) = try? await session.data(for: request),
      (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) == true
    else { return nil }
    return Date.now.timeIntervalSince(started) * 1000
  }

  /// 一个方向的并行传输：起四条连接、每 0.25 秒刷实时速率，到时长或流量上限停。
  /// 返回稳态 Mbps；失败时把阶段设成 failed 并返回 nil，取消时直接 nil
  private func transfer(session: URLSession, uploading: Bool) async -> Double? {
    model.samples = []
    model.liveMbps = 0
    let counter = TransferCounter()
    counter.byteCap = uploading ? Plan.uploadCap : Plan.downloadCap
    // 委托会话单独建：计数器当代理；代理设置照抄主会话（系统代理，测代理线路的关键）
    let transferSession = URLSession(
      configuration: session.configuration, delegate: counter, delegateQueue: .main)
    defer { transferSession.finishTasksAndInvalidate() }
    counter.onCapReached = { transferSession.invalidateAndCancel() }

    let body = uploading ? Data(count: Plan.uploadBytesPerStream) : nil
    var tasks: [URLSessionTask] = []
    for _ in 0..<Plan.streams {
      let task: URLSessionTask
      if let body {
        var request = URLRequest(url: Self.url(path: "__up", bytes: nil))
        request.httpMethod = "POST"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        task = transferSession.uploadTask(with: request, from: body)
      } else {
        task = transferSession.dataTask(
          with: Self.url(path: "__down", bytes: Plan.downloadBytesPerStream))
      }
      tasks.append(task)
      task.resume()
    }

    // 实时速率刷新 + 到时停：和传输本身并行
    let ticker = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(250))
        guard let self, !Task.isCancelled else { return }
        let rate = SpeedTestMath.recentMbps(points: counter.points, now: counter.elapsed)
        model.liveMbps = rate
        model.samples.append(rate)
        if counter.elapsed >= Plan.phaseSeconds {
          transferSession.invalidateAndCancel()
          return
        }
      }
    }
    await withTaskCancellationHandler {
      await counter.wait(forTasks: tasks.count)
    } onCancel: {
      transferSession.invalidateAndCancel()
    }
    ticker.cancel()

    if Task.isCancelled { return nil }
    if let failure = counter.failure, counter.totalBytes == 0 {
      model.phase = .failed(failure)
      return nil
    }
    // 中途断了一条但已经有数据：按已有曲线算，不整轮作废
    return SpeedTestMath.steadyMbps(points: counter.points)
  }

  private static func url(path: String, bytes: Int?) -> URL {
    var components = URLComponents(string: "https://speed.cloudflare.com/\(path)")!
    var query = [URLQueryItem(name: "measId", value: UUID().uuidString)]
    if let bytes { query.append(URLQueryItem(name: "bytes", value: String(bytes))) }
    components.queryItems = query
    return components.url!
  }
}
