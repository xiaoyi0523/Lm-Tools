// 划词图标（对标 Easydict 的划词后小图标）：在别的 App 里划选文字、松手后，选区旁冒一个小图标，
// 鼠标停上去（约 0.25 s）就弹出翻译浮窗，点一下也行。设置 › 翻译「划词图标」开关，默认关。
// - 只走 AX 读选区（SelectionReader.accessibilitySelectionDetail），不发 ⌘C：每次松手都问，
//   ⌘C 会污染剪贴板也太重。读不到选区的 App（Chromium / Electron 系常见）不出图标，划词热键照旧兜底
// - 起停只有一个口子 apply（启动时、偏好变了时 AppDelegate 调，同 SmoothScroll）：翻译功能开着、
//   开关开着才挂全局鼠标监听；没辅助功能授权时监听挂着也不出图标（AX 读不到），授权给了自动生效
// - 图标是不抢焦点的小面板（borderless + nonactivating，同便签药丸）：永不当 key、不激活本 App，
//   前台一直是划词的那个 App，「替换原文」才粘得回去
// - 消失：点别处、按键、滚动、超时（3.5 s）、再划一次（换新选区）；自家窗口当 key、状态屏 / 截图
//   进行中、剪贴板排除名单里的 App（密码管理器等）、密码框都不出

import AppKit

@MainActor final class SelectionIcon {
  /// 悬停触发：选中的文字、划词的 App（AppDelegate 接：开翻译会话 + 露浮窗）
  var onTranslate: (String, pid_t?) -> Void = { _, _ in }
  /// 此刻不该出图标（状态屏开着、截图框选中、划词取词进行中）：AppDelegate 接
  var isBusy: () -> Bool = { false }

  private let defaults: UserDefaults
  private var monitors: [Any] = []
  private var panel: NSPanel?
  /// 图标正对着的选区
  private var shown: (text: String, pid: pid_t?)?
  /// 按下时在哪、点了几下：松手时分清「划选 / 双击选词 / ⇧ 扩选」和「点一下放光标」
  private var press: (point: NSPoint, clicks: Int, shift: Bool)?
  /// 松手后等选区稳下来的检测、悬停触发、超时收起：新动作一来就取消旧的
  private var detectTask: Task<Void, Never>?
  private var hoverTask: Task<Void, Never>?
  private var hideTask: Task<Void, Never>?
  /// 检测到第几轮：慢的 AX 读回来时用户已经点了别处，旧结果不许再冒图标
  private var generation = 0

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
  }

  /// 这段选区出不出图标（纯函数，配单测）：去空白后 1–2000 字。太长多半是全选了整篇，
  /// 翻译浮窗有 32 KB 上限，图标不替它接
  nonisolated static func worthShowing(_ text: String) -> Bool {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return !trimmed.isEmpty && trimmed.count <= 2000
  }

  /// 这次松手算不算划选（纯函数，配单测）：拖动划过、双击选词、⇧ 点击扩选都算；
  /// 原地单击只是放光标，不去读选区（免得旧选区还在时乱冒图标）
  nonisolated static func isSelectionGesture(
    from press: NSPoint, to release: NSPoint, clicks: Int, shift: Bool
  ) -> Bool {
    clicks >= 2 || shift || hypot(release.x - press.x, release.y - press.y) >= 4
  }

  /// 图标摆哪（纯函数，配单测）：选区框的右下外侧，读不到框就摆鼠标右下；夹进所在屏的可见区
  nonisolated static func iconFrame(
    bounds: CGRect?, mouse: NSPoint, size: CGFloat, visible: CGRect
  ) -> CGRect {
    let anchor = bounds.map { NSPoint(x: $0.maxX + 6, y: $0.minY - size - 4) }
      ?? NSPoint(x: mouse.x + 10, y: mouse.y - size - 6)
    return CGRect(
      x: min(max(anchor.x, visible.minX + 4), visible.maxX - size - 4),
      y: min(max(anchor.y, visible.minY + 4), visible.maxY - size - 4),
      width: size, height: size)
  }

  /// 照翻译功能开关、划词图标开关起 / 停监听（启动时、偏好变了时调）：没变不动
  func apply() {
    let wanted = Feature.translate.isOn && defaults.bool(forKey: Prefs.translateSelectionIcon)
    guard wanted != !monitors.isEmpty else { return }
    if wanted { start() } else { stop() }
  }

  private func start() {
    // 全局监听听别的 App 里的鼠标；本地监听听自家窗口里的（图标自己那一下除外，见 handle）
    let mask: NSEvent.EventTypeMask = [
      .leftMouseDown, .leftMouseUp, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel,
    ]
    if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] in
      let event = $0
      MainActor.assumeIsolated { self?.handle(event, own: false) }
    }) {
      monitors.append(global)
    }
    if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] in
      let event = $0
      MainActor.assumeIsolated { self?.handle(event, own: true) }
      return event
    }) {
      monitors.append(local)
    }
  }

  private func stop() {
    for monitor in monitors { NSEvent.removeMonitor(monitor) }
    monitors = []
    hide()
  }

  private func handle(_ event: NSEvent, own: Bool) {
    // 点在图标自己身上：悬停 / 点击由图标视图处理，这里不当「点了别处」
    if own, let panel, event.window === panel { return }
    switch event.type {
    case .leftMouseDown:
      press = (
        NSEvent.mouseLocation, event.clickCount,
        event.modifierFlags.contains(.shift)
      )
      hide()
    case .leftMouseUp:
      let release = NSEvent.mouseLocation
      defer { press = nil }
      guard !own, let press,
        Self.isSelectionGesture(
          from: press.point, to: release, clicks: press.clicks, shift: press.shift)
      else { return }
      scheduleDetect(mouse: release)
    case .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel:
      hide()
    default:
      break
    }
  }

  /// 松手后等一小会儿再读选区：有些 App 松手那一刻选区还没落定，马上读会读到上一段
  private func scheduleDetect(mouse: NSPoint) {
    detectTask?.cancel()
    generation += 1
    let round = generation
    detectTask = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(250))
      guard let self, !Task.isCancelled, generation == round else { return }
      await detect(mouse: mouse, round: round)
    }
  }

  private func detect(mouse: NSPoint, round: Int) async {
    guard Permissions.isAccessibilityTrusted, !isBusy() else { return }
    // 自家窗口当 key（设置窗、翻译浮窗、便签）：选区多半在 Kitty 里，不出图标。
    // 前台是本 App（设置窗开着）同理
    guard NSApp.keyWindow == nil,
      let front = NSWorkspace.shared.frontmostApplication,
      front.processIdentifier != ProcessInfo.processInfo.processIdentifier
    else { return }
    // 剪贴板排除名单（密码管理器等）里的 App 不出：那份名单本来就是「别碰这个 App 的内容」
    let excluded = Set(defaults.stringArray(forKey: Prefs.clipboardExcludedBundleIDs) ?? [])
    guard !ClipboardFilter.isExcluded(bundleID: front.bundleIdentifier, excluded: excluded)
    else { return }
    guard let selection = await SelectionReader.accessibilitySelectionDetail(),
      generation == round, Self.worthShowing(selection.text)
    else { return }
    // 选区框读到了、鼠标却离它很远：多半是别处留下的旧选区，不是刚划的这段
    if let bounds = selection.bounds,
      !bounds.insetBy(dx: -48, dy: -48).contains(mouse)
    {
      return
    }
    show(text: selection.text, pid: front.processIdentifier, bounds: selection.bounds, mouse: mouse)
  }

  private func show(text: String, pid: pid_t?, bounds: CGRect?, mouse: NSPoint) {
    let panel = self.panel ?? makePanel()
    self.panel = panel
    shown = (text, pid)
    let size: CGFloat = 30
    let screen =
      NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
    let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
    panel.setFrame(
      Self.iconFrame(bounds: bounds, mouse: mouse, size: size, visible: visible), display: false)
    panel.orderFrontRegardless()
    hideTask?.cancel()
    hideTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(3.5))
      guard !Task.isCancelled else { return }
      self?.hide()
    }
  }

  private func hide() {
    detectTask?.cancel()
    hoverTask?.cancel()
    hideTask?.cancel()
    generation += 1
    shown = nil
    panel?.orderOut(nil)
  }

  /// 鼠标停上图标：停满约 0.25 s 才触发（路过不算），移开取消
  private func hoverChanged(_ inside: Bool) {
    hoverTask?.cancel()
    guard inside, shown != nil else { return }
    hoverTask = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(250))
      guard let self, !Task.isCancelled else { return }
      trigger()
    }
  }

  private func trigger() {
    guard let shown else { return }
    hide()
    onTranslate(shown.text, shown.pid)
  }

  private func makePanel() -> NSPanel {
    // styleMask 必须在 init 里一次写全：.nonactivatingPanel 初始化后再加不生效（同便签药丸）
    let panel = NSPanel(
      contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
      defer: false)
    panel.level = .statusBar
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    panel.animationBehavior = .none
    panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
    panel.becomesKeyOnlyIfNeeded = true
    let view = IconView()
    view.onHover = { [weak self] in self?.hoverChanged($0) }
    view.onClick = { [weak self] in self?.trigger() }
    panel.contentView = view
    return panel
  }
}

/// 图标本体：HUD 毛玻璃圆角底 + 翻译符号，悬停进出和点击报给 SelectionIcon。
/// 追踪区 activeAlways：本 App 从不激活，普通追踪区收不到进出（同便签药丸）
private final class IconView: NSView {
  var onHover: (Bool) -> Void = { _ in }
  var onClick: () -> Void = {}

  override init(frame: NSRect) {
    super.init(frame: frame)
    let effect = NSVisualEffectView()
    effect.material = .hudWindow
    effect.blendingMode = .behindWindow
    effect.state = .active
    effect.appearance = NSAppearance(named: .vibrantDark)
    effect.wantsLayer = true
    effect.layer?.cornerRadius = 9
    effect.layer?.cornerCurve = .continuous
    effect.layer?.masksToBounds = true
    effect.autoresizingMask = [.width, .height]
    addSubview(effect)
    let symbol = NSImageView()
    symbol.image = NSImage(
      systemSymbolName: "character.bubble.fill", accessibilityDescription: "翻译选中的文字")
    symbol.contentTintColor = .white
    symbol.symbolConfiguration = .init(pointSize: 15, weight: .medium)
    symbol.translatesAutoresizingMaskIntoConstraints = false
    effect.addSubview(symbol)
    NSLayoutConstraint.activate([
      symbol.centerXAnchor.constraint(equalTo: effect.centerXAnchor),
      symbol.centerYAnchor.constraint(equalTo: effect.centerYAnchor),
    ])
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel("翻译选中的文字")
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    for area in trackingAreas where area.owner === self { removeTrackingArea(area) }
    addTrackingArea(
      NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseEnteredAndExited], owner: self))
  }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func mouseEntered(with event: NSEvent) { onHover(true) }
  override func mouseExited(with event: NSEvent) { onHover(false) }
  override func mouseDown(with event: NSEvent) { onClick() }

  override func accessibilityPerformPress() -> Bool {
    onClick()
    return true
  }
}
