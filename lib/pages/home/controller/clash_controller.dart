import 'dart:async';

import 'package:clash_service/clash_service.dart';
import 'package:clashy/event/clash_event.dart';
import 'package:clashy/pages/home/widget/dashboard/ip_addr.dart';
import 'package:common/common.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_nop/flutter_nop.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nop/nop.dart';

class ClashController extends ProviderBase {
  new();
  static final provider = PageInstanceCreator<ClashController>.shared(
    () => ClashController(),
  );

  ClashEvent get clashEvent => ClashEvent.provider.watchProvider(this);

  final handle1 = SliverOverlapAbsorberHandle();

  /// Controller lifetime, used to poll faster and to stay quiet while the core
  /// is still coming up.
  final _boot = Stopwatch()..start();

  bool get _isBooting => _boot.elapsed < const Duration(seconds: 30);
  final _mainChangedNotifier = <String, int>{}.aMap;

  final _delayQueue = TaskQueue(channels: 10);

  int getSelector(BuildContext context, String key) {
    return proxyDelay.watch(context, key);
  }

  void updateProxyDelay(String key, int delay) {
    _mainChangedNotifier[key] = delay;
  }

  late final proxyDelay = MultiNotifierRef<int, String>((ref) {
    final key = ref.params;

    int proxyDelay() {
      _delayQueue.run(() => getDelay(key));
      return -1;
    }

    return _mainChangedNotifier.watchRef(ref).putIfAbsent(key, proxyDelay);
  });

  final DataStatusScopeDy<ProxiesData> _data = .idle();
  ProxiesData? get data => _data.data.data;

  /// 代理数据的节点，`watch(context)` 后数据刷新时 widget 会重建。
  DataStatusScopeDy<ProxiesData> get dataRaw => _data;

  bool get isActived => _data.data is DataSuccess;

  /// 代理是否在跑：入站端口（mixed 等）在监听。与 TUN 开不开无关，App 自己
  /// 指向 mixed-port 时同样算「运行中」。
  final _isRunning = false.val;
  bool get isRunning => _isRunning.value;

  AV<bool> get isRunningRaw => _isRunning;

  /// TUN 是否装着，单独一列：关掉 TUN 后 [isRunning] 仍为 true，这里为 false。
  final _isVpnActive = false.val;
  bool get isVpnActive => _isVpnActive.value;

  AV<bool> get isVpnActiveRaw => _isVpnActive;

  final DataStatusScope<Null, Null> loading = .idle();
  bool get isLoading {
    return loading.data is StatusLoading;
  }

  Future<void> _initialization = Future<void>.value();

  String getName(String proxyName) {
    if (data case var data?) {
      for (var item in data.proxies) {
        if (item.name == proxyName && item.now != null) {
          return '$proxyName: ${item.now}';
        }
      }
    }
    return proxyName;
  }

  late AppLifecycleListener appLifecycleListener;

  /// core 通过控制 socket 推送的状态流；断线重连由 [ClashService.watchStatus]
  /// 负责，这里只把帧映射到 [isRunning] 与 [isVpnActive]。轮询
  /// [ClashService.isProxyActive] 仍保留，作为流没接上时的兜底。
  StreamSubscription<ClashStatus>? _status;

  IPInfo? get ipInfo => clashEvent.ipInfo.value;

  // val 在 Global 里是弱引用，监听器所在的对象必须自己持有它，否则它被释放后
  // 重新取到的是另一个对象，之前的监听就失效了（见 StorageEnum 的注释）。
  final tunEnabled = SettingsHive.tunEnabled.val;
  final mode = SettingsHive.mode.val;
  final currentProfile = BaseConfig.currentProfile.val;

  /// 自持的监听 ref：设置项变化时回调本对象，而不是把整个 controller 重建。
  late final _tunRef = Ref(onChanged: _onTunChanged);
  late final _modeRef = Ref(onChanged: _onModeChanged);
  late final _isRunningRef = Ref(onChanged: () => clashEvent.ipInfo.refresh());
  late final _clearDelays = Ref(onChanged: removeProxyDelay);
  @override
  void onInit() {
    super.onInit();

    _initialization = _loadInitialState();
    _status = ClashService.watchStatus().listen((status) {
      if (isLoading) return;
      if (isRunning != status.proxy) _isRunning.value = status.proxy;
      if (isVpnActive != status.vpn) _isVpnActive.value = status.vpn;
      if (status.mode case var mode?) _syncMode(mode);
    }, onError: (Object error) => Log.w('status stream: $error'));

    tunEnabled.watchRef(_tunRef);
    mode.watchRef(_modeRef);
    _isRunning.watchRef(_isRunningRef);
    currentProfile.watchRef(_clearDelays);

    startLoop();
    _loop();
    appLifecycleListener = .new(onHide: _onHide, onResume: _onResume);
  }

  @override
  void onDispose() {
    _log?.cancel();
    _traffic?.cancel();
    _timer?.cancel();
    _status?.cancel();
    _tunRef.dispose();
    _modeRef.dispose();
    _isRunningRef.dispose();
    _clearDelays.dispose();

    appLifecycleListener.dispose();
    super.onDispose();
  }

  final _shown = true.val;
  void _onHide() {
    _timer?.cancel();
    _shown.value = false;
    stopListen();
  }

  void _onResume() {
    _shown.value = true;
    startLoop();
  }

  Timer? _timer;

  void startLoop() {
    if (!mounted) return;
    if (_timer case var timer? when timer.isActive) return;
    if (!_shown.value) return;

    // While the core is still coming up on the first run, poll quickly so the
    // proxy list is not blank for a full 5s round trip; settle afterwards.
    _timer = Timer(
      isActived
          ? const .new(seconds: 30)
          : (_isBooting ? const .new(seconds: 1) : const .new(seconds: 5)),
      _loop,
    );
  }

  final _timerQueue = TaskQueue();
  Future<void> _loop() async {
    if (_timerQueue.actived) return _timerQueue.runner;
    await _timerQueue.run(() async {
      await _data.load(() async {
        try {
          final remoteData = await clashEvent.clashApi.getProxies();
          if (remoteData != null) {
            _data.success(remoteData);
          } else if (!_isBooting) {
            _data.failure("get null.");
          }
        } catch (e, s) {
          // The core needs a moment to come up on launch; a refused socket in
          // that window is expected, so keep the state and retry silently.
          if (!_isBooting) _data.failure(e.toString(), s);
        }
        await _queryRunningState();
      });
    });

    startLoop();
  }

  Future<void> _loadInitialState() async {
    try {
      await _startCoreForInitialization();
      await _pushProfileToService();
    } catch (error, stackTrace) {
      Log.e('Load Clash state failed: $error\n$stackTrace');
      showMsg('Load Clash state failed: $error');
    }
    _loop();
  }

  Future<void> _startCoreForInitialization() async {
    final platform = defaultTargetPlatform;
    if (platform != TargetPlatform.android && !platform.isDesktop) return;

    // Only desktop installs a daemon; Android starts the core inside the app.
    if (platform.isDesktop) {
      await ClashService.updateDesktopServiceIfOutdated(
        controllerSocketPath: G.unixSocketPath,
      );
    }

    final profile = await _currentProfile();
    final started = await ClashService.startCore(
      profile,
      controllerSocketPath: G.unixSocketPath,
    );
    if (!started) {
      throw StateError(
        'Failed to start the Clash core (service startup failed).',
      );
    }
    if (platform == TargetPlatform.android) {
      // The intent only asks the :vpn process to start; its control socket
      // appears once the core is up, so do not announce the profile before.
      // A slow core is not a failure: the status stream and the poll both keep
      // following it, so only skip this profile push instead of failing the
      // whole start-up. Upgrading to a full VPN start here would open a tunnel
      // the user never asked for, so that is not an option either.
      if (!await ClashService.waitForService(
        timeout: const Duration(seconds: 6),
      )) {
        Log.w('the Clash core has not answered yet; profile push skipped');
        return;
      }
    }
  }

  final _queue = TaskQueue();
  Future<void> start() async {
    final task = loading.load(() => _queue.run(_start))..whenComplete(_loop);
    await task;
  }

  Future<void> _start() async {
    try {
      await _initialization;

      // 只开端口不装 TUN 时不需要独占 VPN，也就不必因为别的 VPN 而拒绝启动。
      final tun = SettingsHive.tunEnabled.value;
      if (tun &&
          defaultTargetPlatform.isDesktop &&
          await ClashService.hasOtherVpnConnection()) {
        _reportError(
          'Another VPN connection or tunnel route is active. '
          'Disconnect the other VPN and try again.',
          warning: true,
        );
        return;
      }

      final profile = await _currentProfile();
      final mode = SettingsHive.applicationListMode.value;
      final started = await ClashService.startVpn(
        profile,
        allowList: mode == .whiteList,
        tun: tun,
        allowedApplications: mode == .whiteList
            ? SettingsHive.allowApplications.value
            : const <String>[],
        disallowedApplications: mode == .blackList
            ? SettingsHive.disAllowApplications.value
            : const <String>[],
        controllerSocketPath: G.unixSocketPath,
      );
      if (!started) {
        _reportError('Start VPN failed.');
        return;
      }
      if (!defaultTargetPlatform.isDesktop) {
        // The tunnel now serves the control API: hand it the schedule, so it
        // keeps refreshing while the app is in the background. Only the
        // schedule is stored — the app already wrote config.yaml.
        await ClashService.waitForService();
        await ClashService.updateProfile(
          profile,
          refresh: false,
          controllerSocketPath: G.unixSocketPath,
        );
      }
    } catch (e) {
      _reportError('Start Clash failed: $e');
    }
  }

  Future<ClashProfile> _currentProfile() => clashEvent.currentClashProfile();

  void _reportError(String message, {bool warning = false}) {
    if (warning) {
      Log.w(message);
    } else {
      Log.e(message);
    }
    showMsg(message);
  }

  /// Pushes the profile the app currently uses to the running service so it
  /// refreshes `config.yaml` from the right subscription while the app is in
  /// the background.
  Future<void> syncProfileWithService() async {
    await _initialization;
    await _pushProfileToService();
  }

  Future<void> _pushProfileToService() async {
    final profile = BaseConfig.currentProfileData.value;
    if (profile.url == null) return;

    final clashProfile = profile.toClashProfile(configYaml.parent.path);
    try {
      // Announce the profile and its schedule only. The service owns the timer
      // and downloads the subscription when it is actually due; asking it to
      // download here would block startup for seconds and re-apply the config
      // right after the core came up. A false result only means the service is
      // not up yet, and the profile is picked up on the next start.
      final pushed = await ClashService.updateProfile(
        clashProfile,
        refresh: false,
        controllerSocketPath: G.unixSocketPath,
      );
      if (!pushed) {
        Log.w('the service does not accept profiles yet; profile kept');
        return;
      }
      Log.i('profile refreshed through the service control API');
    } catch (e) {
      Log.e('sync profile with service failed: $e');
    }
  }

  Future<void> getData() async {
    await _initialization;
    return _loop();
  }

  /// 查询代理与 TUN 两条状态。两者独立：关了 TUN 只有 [isVpnActive] 为 false。
  Future<bool> _queryRunningState() async {
    var running = false;
    try {
      running = await ClashService.isProxyActive();
    } catch (e) {
      Log.e('check Clash status failed: $e');
    }
    if (isRunning != running) {
      _isRunning.value = running;
    }

    var vpn = false;
    try {
      vpn = await ClashService.isVpnActive();
    } catch (e) {
      Log.e('check TUN status failed: $e');
    }
    if (isVpnActive != vpn) {
      _isVpnActive.value = vpn;
    }
    return running;
  }

  /// 把托盘（服务端）改的模式同步回 App 的设置。
  ///
  /// 只在两边不一致时才动手：App 自己改模式时，重启后的内核报的就是新值，
  /// 这里不会触发，所以不会来回打架。写入后照常走既有流程重写 config.yaml，
  /// 下次 reload 才不会用旧模式把托盘的选择冲掉。
  void _syncMode(String name) {
    if (SettingsHive.mode.value.name == name) return;
    for (final mode in SettingMode.values) {
      if (mode.name != name) continue;
      Log.w('mode changed outside the app: $name');
      SettingsHive.mode.value = mode;
      return;
    }
  }

  /// App 里改模式时立刻告诉服务端：它记住这个值并在内核上就地切换，不用等
  /// 内核重启。之后任何一次重载也都会重新上报一次（见 ClashEvent 的重载），
  /// 所以即使这次请求失败，下一次重载也会把值补上。
  void _onModeChanged() {
    if (defaultTargetPlatform == TargetPlatform.iOS) return;
    unawaited(ClashService.setMode(SettingsHive.mode.value.name));
  }

  /// TUN 开关的切换方式按平台走：
  ///
  /// - 桌面：只能重启，reload 是拿上一次提交的 tun 状态重放配置；
  /// - Android：TUN 与「只开代理」是同一次启动的两种形态，重新走一遍开代理
  ///   即可（服务端会撤掉或建立 TUN，入站端口始终保留）；
  /// - iOS：core 只能跟隧道一起活，没有这个开关。
  void _onTunChanged() async {
    if (defaultTargetPlatform == TargetPlatform.iOS) return;
    if (defaultTargetPlatform.isDesktop) {
      restart();
      return;
    }
    // 代理没开着时只记设置：下次开代理自然按新开关走，不必现在动服务。
    if (!isRunning) return;
    await start();
  }

  Iterable<String> get proxyKeys sync* {
    if (data?.proxies case var list?) {
      for (var item in list) {
        if (item.all case var all?) {
          for (var i in all) {
            yield i;
          }
        }
      }
    }
  }

  Future<void> stop() {
    return _stopAfterInitialization();
  }

  Future<void> _stopAfterInitialization() async {
    await _initialization;
    final task = loading.load(() => _queue.run(_stop));
    await task;
  }

  Future<void> _stop() async {
    try {
      final success = await ClashService.stopVpn();
      await _loop();
      Log.w('close vpn: $success');
    } catch (_) {}
  }

  Future<void> restart() async {
    if (_queue.runner case var r?) {
      await r;
    }
    if (!isRunning) return;
    await ClashService.stopVpn();
    await start();
  }

  Future<void> uninstall() async {
    if (!defaultTargetPlatform.isDesktop) return;
    await _initialization;
    final success = await ClashService.uninstall();
    _loop();
    Log.w('close vpn: $success');
  }

  void removeProxyDelay() {
    _mainChangedNotifier.clear();
  }

  Future<void> selectProxy(String selector, String proxy) async {
    await _initialization;
    return EventQueue.runOne([selector, proxy], () async {
      await clashEvent.clashApi.selectProxy(selector, proxy);
      _loop();
    });
  }

  Future<void> getDelay(String proxy) async {
    await _initialization;
    final delay = await clashEvent.clashApi.getDelay(proxy, 3000, testUrl);

    updateProxyDelay(proxy, delay?.delay ?? 0);
  }

  StreamSubscription? _log;
  StreamSubscription? _traffic;

  void _logListen(LogModel log) {
    Log.w('l.xl: ${log.type} | ${log.payload}');
  }

  void _trafficListen(TrafficModel traffic) {
    // Log.w('${traffic.up} | ${traffic.down}');
  }

  void stopListen() {
    _log?.cancel();
    _traffic?.cancel();
    _log = null;
    _traffic = null;
  }

  void startListen() {
    if (_log != null) return;
    unawaited(listenLogTraffic());
  }

  Future<void> listenLogTraffic() async {
    await _initialization;
    _log?.cancel();
    _traffic?.cancel();
    _log = clashEvent.clashApi
        .watchLogs('debug')
        .listen(
          _logListen,
          cancelOnError: true,
          onDone: () => _log = null,
          onError: (e) => _log = null,
        );

    _traffic = clashEvent.clashApi.watchTraffic().listen(
      _trafficListen,
      onDone: () => _traffic = null,
      onError: (e) => _traffic = null,
    );
  }
}
