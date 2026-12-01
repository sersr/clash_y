import Cocoa
import FlutterMacOS
import QuartzCore

@main
class AppDelegate: FlutterAppDelegate {
    override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        #if DEBUG
            return false
        #else
            return true
        #endif
    }

    override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        return true
    }



  var engine: FlutterEngine?
  var appChannel: FlutterMethodChannel?
  private var terminationRequested = false
  private var quitAnimationStarted = false

  /// 关闭动画时长。
  private let closeAnimationDuration: TimeInterval = 0.16

  /// 窗口红点原来的 target/action，动画播完后要转发回去。
  private struct CloseButtonHook {
    weak var target: AnyObject?
    let action: Selector?
  }

  private var closeHooks: [ObjectIdentifier: CloseButtonHook] = [:]

  /// 退出前先让 Dart 摘掉原生窗口事件监听、再播关闭动画，最后关闭窗口。
  ///
  /// nativeapi 的窗口事件会在 `terminate:` 关闭窗口时回调 Dart，此时引擎
  /// 已在销毁，回调会访问失效状态并以 SIGSEGV 崩溃。
  ///
  /// 动画必须等 Dart 摘完监听再开始：窗口缩放会触发 moved/resized 事件，
  /// 一旦被 Dart 收到就会被当作窗口位置变化写进 WindowHive，下次启动窗口
  /// 就会带位移。
  override func applicationShouldTerminate(
    _ sender: NSApplication
  ) -> NSApplication.TerminateReply {
    if terminationRequested {
      return .terminateNow
    }
    terminationRequested = true

    let windows = sender.windows.filter { $0.isVisible }
    guard let channel = appChannel else {
      startQuitAnimation(windows)
      return .terminateCancel
    }

    channel.invokeMethod("willTerminate", arguments: nil) { [weak self] _ in
      self?.startQuitAnimation(windows)
    }
    // Dart 没响应时兜底，不能因此卡住退出。
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
      self?.startQuitAnimation(windows)
    }
    return .terminateCancel
  }

  /// 动画播完后重新发起退出；重复调用只生效一次。
  private func startQuitAnimation(_ windows: [NSWindow]) {
    guard !quitAnimationStarted else { return }
    quitAnimationStarted = true

    fadeOutWindows(windows) {
      DispatchQueue.main.async {
        NSApp.terminate(nil)
      }
    }
  }

  override func applicationDidFinishLaunching(_ notification: Notification) {
    engine = FlutterEngine(name: "project", project: nil)
    RegisterGeneratedPlugins(registry: engine!)
    registerAppChannel()
    engine?.run(withEntrypoint:nil)

    // 窗口由引擎在 Dart 侧创建，等窗口成为 key window 后再挂红点关闭动画。
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(windowDidBecomeKey(_:)),
      name: NSWindow.didBecomeKeyNotification,
      object: nil
    )
  }

  /// 应用级通道。
  ///
  /// 退出必须由原生侧发起：在 Dart 回调里直接调用 `NSApp.terminate` 会在
  /// 同一个调用栈里销毁引擎，触发 Dart_EnterIsolate 断言（SIGABRT）。
  private func registerAppChannel() {
    guard let engine else { return }
    let channel = FlutterMethodChannel(
      name: "clashy/app",
      binaryMessenger: engine.binaryMessenger
    )
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "quit":
        result(nil)
        DispatchQueue.main.async {
          NSApp.terminate(nil)
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    appChannel = channel
  }

  // MARK: - 关闭动画

  @objc private func windowDidBecomeKey(_ notification: Notification) {
    guard let window = notification.object as? NSWindow else { return }
    installCloseHook(on: window)
  }

  /// 接管红点按钮：先播淡出缩小动画，再转发原来的关闭动作。
  private func installCloseHook(on window: NSWindow) {
    // 只要主窗口，别接管保存/打开面板这类 NSPanel。
    guard !(window is NSPanel), window.styleMask.contains(.titled) else { return }
    let key = ObjectIdentifier(window)
    guard closeHooks[key] == nil else { return }
    guard let button = window.standardWindowButton(.closeButton) else { return }

    closeHooks[key] = CloseButtonHook(target: button.target, action: button.action)
    // 动画自己控制，避免窗口关闭时系统再叠一层。
    window.animationBehavior = .none
    button.target = self
    button.action = #selector(handleCloseButton(_:))
  }

  @objc private func handleCloseButton(_ sender: NSButton) {
    guard let window = sender.window else { return }
    let hook = closeHooks[ObjectIdentifier(window)]
    fadeOutWindows([window]) {
      if let target = hook?.target, let action = hook?.action {
        NSApp.sendAction(action, to: target, from: sender)
      } else {
        window.performClose(sender)
      }
    }
  }

  /// 窗口整体淡出并向中心轻微缩小。
  ///
  /// 红点关闭这条路径上 Dart 的监听还在，缩放出的 moved/resized 会被记进
  /// WindowHive，所以动画结束后先把 frame 精确还原，保证存下来的是原始位置。
  private func fadeOutWindows(_ windows: [NSWindow], completion: (() -> Void)? = nil) {
    let targets = windows.filter { $0.isVisible && $0.alphaValue > 0 }
    guard !targets.isEmpty else {
      completion?()
      return
    }

    let originalFrames = targets.map { ($0, $0.frame) }
    for window in targets {
      window.animationBehavior = .none
    }

    NSAnimationContext.runAnimationGroup({ context in
      context.duration = closeAnimationDuration
      context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
      for (window, frame) in originalFrames {
        let inset = frame.insetBy(dx: frame.width * 0.03, dy: frame.height * 0.03)
        window.animator().alphaValue = 0
        window.animator().setFrame(inset, display: true)
      }
    }, completionHandler: {
      for (window, frame) in originalFrames {
        window.setFrame(frame, display: true)
      }
      completion?()
    })
  }

}
