// 程序坞预览听程序坞（第九族，2026-10-22）：程序坞通过辅助功能公开了图标列表（AXList，每个图标一个 AXDockItem），鼠标停到哪个
// 图标上，它就把那一个设成选中、发 kAXSelectedChildrenChangedNotification——听这一条就知道停在哪，不用盯着鼠标，平时不耗电
// （DockDoor 的做法）。只认 App 图标（子角色 AXApplicationDockItem）和右边最小化的窗口那一格（AXMinimizedWindowDockItem，
// 2026-12-09；停上去程序坞照样报选中，本机探针）；文件夹、废纸篓、分隔线、最近使用里的都算「没停在 App 上」。
// 挂上之后体检（DockDoor 是每 5 秒一次）：程序坞重启过（进程号变了）、重建了界面（列表换了一份，旧对象不再发通知）、
// 上次没挂上（没授权、程序坞刚起来辅助功能树还没建好）都重挂。不靠 NSWorkspace 的启动通知：程序坞是 LSUIElement 的 App，
// 系统不为它发（Apple 文档写明，本机 Info.plist 核对过）。
// 体检只在鼠标在程序坞附近时跑（2026-12-16 省电优化）：平时定时器停着，靠全局 mouseMoved 监听（只听不拦、不要授权，
// 同 MenuBarReveal）看鼠标进没进程序坞附近那一条（DockPreviewLayout.dockBands），进来了立刻体检一次、之后每 5 秒一次，
// 离开了停。mouseMoved 里只做几条矩形的包含判断、状态没变直接返回；鼠标不动时一个事件都没有，空闲零轮询。
// 刚授权、程序坞刚重启这类变化都发生在鼠标走近之前或走近那一下，进区域那次体检就接上了，停上去不比原来慢。
// ponytail: 鼠标已经停在程序坞上、程序坞这时重启，要等下一次 5 秒体检（在区域里定时器跑着）；要更快再改成 KVO 盯
// runningApplications + 退避重试。
// 观察者的源挂在主运行循环上，回调在主线程来：C 回调本身 nonisolated，里面 assumeIsolated。要辅助功能授权。

import AppKit
import ApplicationServices

@MainActor final class DockWatcher {
  /// 鼠标停着的那个 App 图标（或最小化的窗口那一格）
  struct Item: Equatable {
    let title: String
    /// 图标指向的 App（程序坞给的 AXURL）；拿它找开着的进程
    let bundleURL: URL?
    /// 图标在屏幕上的位置（AppKit 全局坐标，原点在主屏左下）；开着放大时是放大后的。收到通知那一刻读的：
    /// 放大、自动隐藏滑出的动画可能还没走完，真用之前拿 currentFrame 重读一次
    var frame: CGRect
    /// 图标的辅助功能对象（重读位置用；不参与相等）
    let element: AXUIElement?
    /// 程序坞右边最小化的窗口那一格：没有 AXURL，只有标题（= 那扇窗口在窗口服务器里的名字），DockPreview 按它配窗口
    var minimizedWindow = false

    /// 认「是不是同一格」用（位置随放大变，不算）：App 图标按它指向的 App，最小化的那一格按标题
    var identity: String? { minimizedWindow ? "window:\(title)" : bundleURL?.absoluteString }

    static func == (lhs: Item, rhs: Item) -> Bool {
      lhs.title == rhs.title && lhs.bundleURL == rhs.bundleURL && lhs.frame == rhs.frame
        && lhs.minimizedWindow == rhs.minimizedWindow
    }
  }

  /// 图标现在的位置（AppKit 全局坐标）；读不到时 nil
  static func currentFrame(of item: Item) -> CGRect? {
    guard let element = item.element, let origin = point(element, kAXPositionAttribute),
      let size = size(element, kAXSizeAttribute)
    else { return nil }
    return appKitFrame(
      origin: origin, size: size, primaryHeight: NSScreen.screens.first?.frame.height ?? 0)
  }

  /// 停着的图标变了（nil = 离开了程序坞，或停在不是 App 的图标上）
  var onChange: ((Item?) -> Void)?
  private(set) var current: Item?

  private var observer: AXObserver?
  private var lists: [AXUIElement] = []
  /// 挂上时程序坞的进程号：体检时对不上 = 重启过
  private var dockPID: pid_t?
  private var checkup: Timer?
  static let checkupInterval: TimeInterval = 5
  /// 鼠标在程序坞附近没有（体检定时器只在这时跑）；附近那几条的缓存，屏幕参数变了重算
  private var near = false
  private var bands: [CGRect] = []
  /// 各块屏的 frame（贴边判断用，和 bands 一起重算，mouseMoved 里不现读 NSScreen）
  private var screenFrames: [CGRect] = []
  private var mouseMonitors: [Any] = []
  private var screenObserver: NSObjectProtocol?

  /// 观察者拿的是不持有的 self：放掉之前一定摘干净
  isolated deinit { stop() }

  static let bundleID = "com.apple.dock"

  /// 挂上，并开始看鼠标在不在程序坞附近（在附近才体检）。这一下没挂上（没有辅助功能授权、程序坞没在跑）返回
  /// false，之后鼠标走近程序坞时体检接着试
  @discardableResult func start() -> Bool {
    if mouseMonitors.isEmpty {
      // 全局监听收不到发给本 App 窗口的移动（设置窗开着、鼠标在它里面靠近程序坞那一条），本地的补上，同 MenuBarReveal
      let global = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
        MainActor.assumeIsolated { self?.mouseMoved() }
      }
      let local = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
        MainActor.assumeIsolated { self?.mouseMoved() }
        return event
      }
      mouseMonitors = [global, local].compactMap { $0 }
      // 接拔显示器、改分辨率：附近那几条重算，鼠标正停在新区域里就立刻体检（程序坞换边不发这个通知，
      // 靠进区域时重算 bands 兜底，见 updateNear）
      screenObserver = NotificationCenter.default.addObserver(
        forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated { self?.refreshBands() }
      }
    }
    let attached = attach()
    refreshBands()
    return attached
  }

  func stop() {
    for monitor in mouseMonitors { NSEvent.removeMonitor(monitor) }
    mouseMonitors = []
    if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
    screenObserver = nil
    near = false
    bands = []
    screenFrames = []
    checkup?.invalidate()
    checkup = nil
    detach()
  }

  /// 程序坞在哪一边（系统设置 › 桌面与程序坞「在屏幕上的位置」，存在 com.apple.dock 的 orientation）
  static func orientation() -> String? {
    UserDefaults.standard.persistentDomain(forName: bundleID)?["orientation"] as? String
  }

  /// 重算程序坞附近那几条，并按鼠标现在的位置决定体检跑不跑
  private func refreshBands() {
    screenFrames = NSScreen.screens.map(\.frame)
    bands = Self.currentBands()
    updateNear(DockPreviewLayout.nearDock(NSEvent.mouseLocation, bands: bands))
  }

  private static func currentBands() -> [CGRect] {
    DockPreviewLayout.dockBands(
      screens: NSScreen.screens.map { (frame: $0.frame, visible: $0.visibleFrame) },
      edge: DockPreviewLayout.Edge(orientation: orientation()))
  }

  /// 鼠标动了：只看进没进附近那几条，状态没变什么都不做（这一句是空闲成本的全部）。
  /// 没进、但贴到了屏幕边：程序坞可能换了边、bands 还指着老位置，重算一次再判断
  private func mouseMoved() {
    let point = NSEvent.mouseLocation
    if DockPreviewLayout.nearDock(point, bands: bands) { return updateNear(true) }
    if !near, DockPreviewLayout.touchesScreenEdge(point, frames: screenFrames) {
      return refreshBands()
    }
    updateNear(false)
  }

  /// 进了附近：立刻体检一次（刚授权、程序坞重启都在这一下接上），之后每 5 秒一次；离开了：定时器停掉
  private func updateNear(_ now: Bool) {
    guard now != near else { return }
    near = now
    checkup?.invalidate()
    checkup = nil
    guard now else { return }
    // 进区域时顺手重算 bands：程序坞换边、自动隐藏开关这类变化不发屏幕参数通知，旧 bands 可能偏一截；
    // 重算后鼠标其实不在新区域里就别体检了（下一次移动会把 near 关掉，这里先关）
    screenFrames = NSScreen.screens.map(\.frame)
    bands = Self.currentBands()
    guard DockPreviewLayout.nearDock(NSEvent.mouseLocation, bands: bands) else {
      near = false
      return
    }
    examine()
    let timer = Timer(timeInterval: Self.checkupInterval, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.examine() }
    }
    timer.tolerance = 1
    RunLoop.main.add(timer, forMode: .common)
    checkup = timer
  }

  /// 挂着没有
  var isAttached: Bool { observer != nil }

  /// 体检：还挂在同一个程序坞的同一份列表上就什么都不做（一次辅助功能调用），否则重挂
  private func examine() {
    let pid = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).first?
      .processIdentifier
    if observer != nil, pid == dockPID, let dock = Self.dockElement() {
      let now = Self.lists(of: dock)
      if now.count == lists.count, zip(now, lists).allSatisfy({ CFEqual($0, $1) }) { return }
    }
    attach()
  }

  /// 程序坞的辅助功能对象（探针、拿方位用）；没授权或没在跑时 nil
  static func dockElement() -> AXUIElement? {
    guard Permissions.isAccessibilityTrusted,
      let dock = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
    else { return nil }
    return AXUIElementCreateApplication(dock.processIdentifier)
  }

  /// 程序坞里的图标列表（一般就一个 AXList）
  static func lists(of dock: AXUIElement) -> [AXUIElement] {
    let children = Self.value(dock, kAXChildrenAttribute) as? [AXUIElement] ?? []
    return children.filter { Self.value($0, kAXRoleAttribute) as? String == kAXListRole }
  }

  @discardableResult private func attach() -> Bool {
    detach()
    guard let dock = Self.dockElement(),
      let pid = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID)
        .first?.processIdentifier
    else { return false }
    // 程序坞刚起来时辅助功能树可能还是空的：这次不挂，下次体检再来
    let found = Self.lists(of: dock)
    guard !found.isEmpty else { return false }
    var created: AXObserver?
    guard AXObserverCreate(pid, dockSelectionChanged, &created) == .success, let created else {
      return false
    }
    let context = Unmanaged.passUnretained(self).toOpaque()
    let subscribed = found.filter {
      AXObserverAddNotification(
        created, $0, kAXSelectedChildrenChangedNotification as CFString, context) == .success
    }
    guard !subscribed.isEmpty else { return false }
    CFRunLoopAddSource(
      CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), CFRunLoopMode.commonModes)
    observer = created
    lists = subscribed
    dockPID = pid
    return true
  }

  private func detach() {
    if let observer {
      for list in lists {
        AXObserverRemoveNotification(
          observer, list, kAXSelectedChildrenChangedNotification as CFString)
      }
      CFRunLoopRemoveSource(
        CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), CFRunLoopMode.commonModes)
    }
    observer = nil
    lists = []
    dockPID = nil
    if current != nil {
      current = nil
      onChange?(nil)
    }
  }

  fileprivate func selectionChanged() {
    let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
    // 每个列表只读一次（firstNonNil）：惰性 compactMap 的 first 会读两次，程序坞的选中在两次之间变了就闪退
    let item = lists.firstNonNil { Self.selectedItem(in: $0, primaryHeight: primaryHeight) }
    guard item != current else { return }
    current = item
    onChange?(item)
  }

  /// 列表里选中的那个图标（只认 App 图标和最小化的窗口那一格）
  private static func selectedItem(in list: AXUIElement, primaryHeight: CGFloat) -> Item? {
    guard let selected = (value(list, kAXSelectedChildrenAttribute) as? [AXUIElement])?.first,
      let subrole = value(selected, kAXSubroleAttribute) as? String,
      subrole == kAXApplicationDockItemSubrole || subrole == kAXMinimizedWindowDockItemSubrole,
      let origin = point(selected, kAXPositionAttribute),
      let size = size(selected, kAXSizeAttribute)
    else { return nil }
    return Item(
      title: value(selected, kAXTitleAttribute) as? String ?? "",
      bundleURL: value(selected, kAXURLAttribute) as? URL,
      frame: appKitFrame(origin: origin, size: size, primaryHeight: primaryHeight),
      element: selected, minimizedWindow: subrole == kAXMinimizedWindowDockItemSubrole)
  }

  /// 辅助功能的坐标（原点主屏左上、y 向下）→ AppKit 全局坐标（原点主屏左下）。纯函数，配单测
  nonisolated static func appKitFrame(origin: CGPoint, size: CGSize, primaryHeight: CGFloat)
    -> CGRect
  {
    CGRect(
      x: origin.x, y: primaryHeight - origin.y - size.height, width: size.width, height: size.height
    )
  }

  // MARK: 读属性

  /// 读别的进程的辅助功能最多等多久（秒）
  static let messagingTimeout: Float = 0.3

  /// 读一个属性。先给这个对象设超时：超时只管设了的那一个对象（取回来的子对象照样默认等 6 秒），所以每次读都设，
  /// 卡住的程序坞 / App 最多把主线程拖住这么久
  static func value(_ element: AXUIElement, _ attribute: String) -> AnyObject? {
    AXUIElementSetMessagingTimeout(element, messagingTimeout)
    var value: AnyObject?
    return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success
      ? value : nil
  }

  static func point(_ element: AXUIElement, _ attribute: String) -> CGPoint? {
    guard let raw = value(element, attribute), CFGetTypeID(raw) == AXValueGetTypeID() else {
      return nil
    }
    var point = CGPoint.zero
    return AXValueGetValue(raw as! AXValue, .cgPoint, &point) ? point : nil
  }

  static func size(_ element: AXUIElement, _ attribute: String) -> CGSize? {
    guard let raw = value(element, attribute), CFGetTypeID(raw) == AXValueGetTypeID() else {
      return nil
    }
    var size = CGSize.zero
    return AXValueGetValue(raw as! AXValue, .cgSize, &size) ? size : nil
  }
}

/// 辅助功能观察者的 C 回调：源挂在主运行循环上，所以就在主线程（context 是不持有的 DockWatcher，stop / 重挂前先摘掉）
nonisolated private func dockSelectionChanged(
  _ observer: AXObserver, _ element: AXUIElement, _ notification: CFString,
  _ context: UnsafeMutableRawPointer?
) {
  guard let context else { return }
  let watcher = Unmanaged<DockWatcher>.fromOpaque(context).takeUnretainedValue()
  MainActor.assumeIsolated { watcher.selectionChanged() }
}
