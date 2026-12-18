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

  final proxyDelays = <String, int>{}.aMap;

  final _delayQueue = TaskQueue(channels: 10);

  int getSelector(BuildContext context, String key) {
    return proxyDelay.watch(context, key);
  }

  void updateProxyDelay(String key, int delay) {
    proxyDelays[key] = delay;
  }

  late final proxyDelay = MultiNotifierRef<int, String>((ref) {
    final key = ref.params;

    int proxyDelay() {
      _delayQueue.run(() => getDelay(key));
      return -1;
    }

    return proxyDelays.watchRef(ref).putIfAbsent(key, proxyDelay);
  });

  ProxiesData? get data => clashEvent.proxyData.scope.data;

  /// Proxy data node; widgets that `watch(context)` rebuild when data refreshes.
  NotifierRefAsyncScope<ProxiesData?, dynamic> get dataRaw =>
      clashEvent.proxyData;

  bool get isActived => dataRaw.scope is DataSuccess;

  /// Whether the proxy is running: inbound ports (mixed, etc.) are listening. Independent of TUN: the app
  /// pointing at mixed-port itself also counts as running.
  final _isRunning = false.val;
  bool get isRunning => _isRunning.value;

  AV<bool> get isRunningRaw => _isRunning;

  /// Whether TUN is installed, as a separate flag: after turning TUN off [isRunning] stays true while this is false.
  final _isVpnActive = false.val;
  bool get isVpnActive => _isVpnActive.value;

  AV<bool> get isVpnActiveRaw => _isVpnActive;

  final DataStatusScope<Null, Null> loading = .idle();
  bool get isLoading {
    return loading.scope is StatusLoading;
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

  /// Status stream pushed by the core over the control socket; reconnection is handled by [ClashService.watchStatus],
  /// and here we only map frames to [isRunning] and [isVpnActive]. Polling
  /// [ClashService.isProxyActive] is kept as a fallback when the stream is not connected.
  StreamSubscription<ClashStatus>? _status;

  IPInfo? get ipInfo => clashEvent.ipInfo.value;

  // val is a weak reference in Global; the listener's owner must hold it itself, otherwise after it is collected
  // the lookup returns a different object and the previous listener stops working (see StorageEnum's comment).
  final tunEnabled = SettingsHive.tunEnabled.val;
  final mode = SettingsHive.mode.val;
  final currentProfile = BaseConfig.currentProfile.val;

  /// Self-held listener ref: call back into this object when the setting changes instead of rebuilding the whole controller.
  late final _tunRef = Ref(onChanged: _onTunChanged);
  late final _modeRef = Ref(onChanged: _onModeChanged);
  late final _isRunningRef = Ref(onChanged: () => clashEvent.ipInfo.refresh());
  late final _clearDelays = Ref(onChanged: removeProxyDelay);
  @override
  void onInit() {
    super.onInit();

    _initialization = _loadInitialState();
    _status = ClashService.watchStatus().listen((status) {
      if (isRunning != status.proxy) {
        clashEvent.proxyData.refresh();
        _isRunning.value = status.proxy;
      }
      if (isVpnActive != status.vpn) _isVpnActive.value = status.vpn;
      if (isLoading) return;
      if (status.mode case var mode?) _syncMode(mode);
    }, onError: (Object error) => Log.w('status stream: $error'));

    tunEnabled.watchRef(_tunRef);
    mode.watchRef(_modeRef);
    _isRunning.watchRef(_isRunningRef);
    currentProfile.watchRef(_clearDelays);

    _loop();
  }

  @override
  void onDispose() {
    _log?.cancel();
    _traffic?.cancel();
    _status?.cancel();
    _tunRef.dispose();
    _modeRef.dispose();
    _isRunningRef.dispose();
    _clearDelays.dispose();

    super.onDispose();
  }

  Future<void> _loop() async {
    clashEvent.proxyData.refresh();
    await clashEvent.proxyData.future;
  }

  Future<void> _loadInitialState() async {
    try {
      await _startCoreForInitialization();
      await _pushProfileToService();
    } catch (error, stackTrace) {
      Log.e('Load Clash state failed: $error\n$stackTrace');
      showMsg('Load Clash state failed: $error');
    }
    // _loop();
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

      // Opening ports without TUN does not need an exclusive VPN, so another active VPN must not block startup.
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
    await _loop();
    removeProxyDelay();
  }

  /// Syncs the mode changed by the tray (service) back to the app settings.
  ///
  /// Only acts when the two sides differ: when the app itself changed the mode, the restarted core reports the new value,
  /// so this does not trigger and there is no back-and-forth fight. After writing, the existing flow rewrites config.yaml as usual,
  /// so the next reload will not override the tray's choice with an old mode.
  void _syncMode(String name) {
    if (SettingsHive.mode.value.name == name) return;
    for (final mode in SettingMode.values) {
      if (mode.name != name) continue;
      Log.w('mode changed outside the app: $name');
      SettingsHive.mode.value = mode;
      return;
    }
  }

  /// When the mode changes in the app, tell the service immediately: it remembers the value and switches the core in place without waiting
  /// for a core restart. Every reload re-reports it as well (see ClashEvent reload),
  /// so even if this request fails, the next reload fills in the value.
  void _onModeChanged() {
    if (defaultTargetPlatform == TargetPlatform.iOS) return;
    unawaited(ClashService.setMode(SettingsHive.mode.value.name));
  }

  /// Toggling TUN differs by platform:
  ///
  /// - Desktop: requires a restart; reload replays the config with the last submitted tun state;
  /// - Android: TUN and 'proxy only' are two forms of the same start, so just run start-proxy again
  ///   (the service removes or creates TUN; inbound ports stay up);
  /// - iOS: the core only lives with the tunnel; no such toggle.
  void _onTunChanged() async {
    if (defaultTargetPlatform == TargetPlatform.iOS) return;
    if (defaultTargetPlatform.isDesktop) {
      restart();
      return;
    }
    // When the proxy is off, only record the setting: the next start naturally uses the new switch without touching the service now.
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
    proxyDelays.clear();
  }

  Future<void> selectProxy(String selector, String proxy) async {
    await _initialization;
    return EventQueue.runOne([selector, proxy], () async {
      await clashEvent.clashApi.selectProxy(selector, proxy);
      _loop();
      clashEvent.ipInfo.refresh();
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
