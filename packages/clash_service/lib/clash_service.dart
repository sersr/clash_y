import 'dart:io';

import 'package:clash_service_android/clash_service_android.dart' as android;
import 'package:file/local.dart' as f;
import 'package:nop/nop.dart';
import 'package:path/path.dart' as p;

import 'src/service/api.dart';
import 'src/service/clash_profile.dart';
import 'src/service/clash_service_ios.dart';
import 'src/service/clash_service_linux.dart';
import 'src/service/clash_service_macos_cmd.dart';
import 'src/service/clash_service_windows.dart' as win;
import 'src/service/config.dart';
import 'src/service/response.dart';

export 'src/service/api.dart' show ClashStatus;
export 'src/service/clash_profile.dart';
export 'src/service/response.dart';

const fs = f.LocalFileSystem();

/// The app's only entry point to clashyService.
///
/// clashyService is the Go process that owns mihomo: on desktop it is the
/// installed daemon behind `clashSocket`, on mobile it is the tunnel process
/// behind the socket [initTunnelSocket] resolves at start-up. Its wire protocol
/// lives in [ClashServiceApi], which stays inside this package: callers use the
/// methods below and never reach for the API object, so the socket choice, the
/// platform split and the response envelope are handled in one place.
///
/// Two groups of methods are deliberately platform-bound and no-op elsewhere:
/// desktop ones ([updateDesktopServiceIfOutdated], [hasOtherVpnConnection],
/// [stopService], [uninstall]) and mobile ones ([initTunnelSocket]). The rest either
/// route to the right platform backend or talk to whichever service the client
/// currently points at.
abstract final class ClashService {
  static bool get _isDesktop =>
      Platform.isMacOS || Platform.isLinux || Platform.isWindows;

  /// Points [ClashServiceApi] at the mobile tunnel's control socket, once, at
  /// app start: the directory comes from the platform (the app's own on
  /// Android, the App Group copy on iOS, which the tunnel cannot reach from the
  /// app sandbox). Desktop keeps the daemon socket it already defaults to.
  static Future<void> initTunnelSocket({String? configDir}) async {
    final String? directory;
    if (Platform.isIOS) {
      directory = await IOSVpnService.sharedConfigDirectory;
    } else if (Platform.isAndroid) {
      directory = configDir;
    } else {
      directory = null;
    }
    if (directory == null) return;

    ClashServiceApi.socketPath = _clashControlSocket(directory);
  }

  /// Waits until the service answers. Android starts its core inside the
  /// `:vpn` process asynchronously (and may still be fetching GeoIP data), so
  /// the control socket shows up later than the start request returns.
  static Future<bool> waitForService({
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      if (await ClashServiceApi.isReady()) return true;
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    return false;
  }

  static String _clashControlSocket(String configDir) {
    final direct = p.join(configDir, _controlSocketName);
    if (direct.length <= _maxUnixSocketPath) return direct;
    return p.join(p.dirname(configDir), _controlSocketName);
  }

  static const _controlSocketName = 'cs.sock';
  static const _maxUnixSocketPath = 100;

  /// iOS control socket path shared with the Packet Tunnel extension.
  static Future<String> get iosControlSocketPath =>
      IOSVpnService.controlSocketPath;

  /// 桌面端后台服务是否已安装。
  static Future<bool> isInstalled() async {
    if (Platform.isMacOS) return MacOSServiceProcess.isInstalled();
    if (Platform.isLinux) return isSystemdServiceInstalled();
    if (Platform.isWindows) return win.isServiceInstalled();
    if (Platform.isAndroid) return true;
    if (Platform.isIOS) return IOSVpnService.isConfigured();
    return false;
  }

  /// Whether macOS has an active VPN connection or a route through a utun
  /// interface that could conflict with Clashy.
  static Future<bool> hasOtherVpnConnection() async {
    if (!Platform.isMacOS) return false;
    return MacOSServiceProcess.hasOtherVpnConnection();
  }

  /// Reinstalls the desktop service if its running version is older than this app.
  static Future<void> updateDesktopServiceIfOutdated({
    required String controllerSocketPath,
  }) async {
    if (!_isDesktop) return;
    if (!await _isDesktopServiceRunning()) return;

    var serviceVersion = await ClashServiceApi.getServiceVersion();
    if (serviceVersion != null && !_isVersionOlder(serviceVersion, version)) {
      return;
    }
    if (serviceVersion == null) {
      // socket 还没就绪时读不到版本（守护进程刚被 launchd 拉起、或者正在
      // 重装）。这时候重装会把一个正在跑的代理掐断一次，先等它把 socket
      // 交出来再问一次。
      if (await waitForService(timeout: const Duration(seconds: 3))) {
        serviceVersion = await ClashServiceApi.getServiceVersion();
      }
      if (serviceVersion != null &&
          !_isVersionOlder(serviceVersion, version)) {
        return;
      }
    }

    if (serviceVersion == null) {
      Log.e('Could not read clashyService version; reinstalling the service.');
    } else {
      Log.e(
        'clashyService $serviceVersion is older than $version; '
        'reinstalling the service.',
      );
    }

    await _reinstallDesktopService(controllerSocketPath);
  }

  static Future<bool> _isDesktopServiceRunning() async {
    if (Platform.isMacOS) return MacOSServiceProcess.isRunning();
    if (Platform.isLinux) return isSystemdServiceRunning();
    if (Platform.isWindows) return win.isServiceRunning();
    return false;
  }

  static Future<void> _reinstallDesktopService(
    String controllerSocketPath,
  ) async {
    if (Platform.isMacOS) {
      await MacOSServiceProcess.install(
        clashSocketPath: controllerSocketPath,
        forceRestart: true,
      );
      return;
    }

    if (Platform.isLinux) {
      final exitCode = await installSystemdService(forceRestart: true);
      if (exitCode != 0) {
        throw StateError(
          'Failed to reinstall the Linux clashyService (exit code $exitCode).',
        );
      }
      return;
    }

    if (Platform.isWindows) {
      if (!await win.stopService()) {
        throw StateError('Failed to stop the outdated Windows clashyService.');
      }
      if (!await win.startService()) {
        throw StateError('Failed to reinstall the Windows clashyService.');
      }
    }
  }

  static bool _isVersionOlder(String installed, String required) {
    final installedParts = _versionParts(installed);
    final requiredParts = _versionParts(required);
    if (installedParts == null) return true;
    if (requiredParts == null) {
      throw FormatException('Invalid bundled clashyService version: $required');
    }

    for (
      var index = 0;
      index < installedParts.length || index < requiredParts.length;
      index++
    ) {
      final installedPart = index < installedParts.length
          ? installedParts[index]
          : 0;
      final requiredPart = index < requiredParts.length
          ? requiredParts[index]
          : 0;
      if (installedPart != requiredPart) {
        return installedPart < requiredPart;
      }
    }
    return false;
  }

  static List<int>? _versionParts(String value) {
    final parts = value.split('.');
    final result = <int>[];
    for (final part in parts) {
      final number = int.tryParse(part);
      if (number == null || number < 0) return null;
      result.add(number);
    }
    return result;
  }

  /// Starts the Clash core and enables the VPN for [profile].
  ///
  /// Desktop platforms ensure their service is running, start the core, then
  /// enable and verify the VPN.
  ///
  /// [profile] carries the configuration directory, subscription, and optional
  /// script the service uses while the app is not running.
  ///
  /// [allowList] 为 `true` 时仅将 [allowedApplications]（以及 Android VPN
  /// 自身包名）纳入 VPN；为 `false` 时使用全局路由和
  /// [disallowedApplications] 排除列表。
  ///
  /// Returns `false` if the platform has no VPN backend or startup fails.
  /// 一键开代理：[startCore] 起内核后立刻 [startVpn]。
  ///
  /// 需要分开控制就单独调用这两个方法；[stopVpn] 只关代理，[stop] 才停内核。
  static Future<bool> start(
    ClashProfile profile, {
    bool allowList = false,
    bool tun = true,
    List<String> allowedApplications = const [],
    List<String> disallowedApplications = const [],
    required String controllerSocketPath,
  }) async {
    if (Platform.isIOS) {
      // iOS 的 core 只能跟隧道一起活，没有 core-only 阶段。
      return IOSVpnService.start(profile);
    }

    if (Platform.isAndroid) {
      // Android 的「开代理」命令在 `:vpn` 进程里一次把内核和代理（或 TUN）
      // 建起来。先走 startCore 只会把内核起两遍，中间还会把入站端口关掉。
      return startVpn(
        profile,
        allowList: allowList,
        tun: tun,
        allowedApplications: allowedApplications,
        disallowedApplications: disallowedApplications,
        controllerSocketPath: controllerSocketPath,
      );
    }

    final coreReady = await startCore(
      profile,
      controllerSocketPath: controllerSocketPath,
    );
    if (!coreReady) return false;
    return startVpn(
      profile,
      allowList: allowList,
      tun: tun,
      allowedApplications: allowedApplications,
      disallowedApplications: disallowedApplications,
      controllerSocketPath: controllerSocketPath,
    );
  }

  /// 开代理：打开入站端口（mixed 等），[tun] 为 `true` 时再装 TUN 接管系统
  /// 流量。内核没起会先起。
  ///
  /// `tun: false` 是「只有端口」的代理：App 自己把流量指到 mixed-port 即可，
  /// 系统路由不变。移动端目前没有这条路径（Android 的 start 一定 establish
  /// TUN，iOS 的 core 只能跟隧道一起活），[tun] 会被忽略。
  ///
  /// 只想要「内核可用、API 可用、但不开代理」用 [startCore]。
  static Future<bool> startVpn(
    ClashProfile profile, {
    bool allowList = false,
    bool tun = true,
    List<String> allowedApplications = const [],
    List<String> disallowedApplications = const [],
    required String controllerSocketPath,
  }) async {
    // iOS 的 core 只能跟隧道一起活，没有「只开端口」的形态。
    if (Platform.isIOS && !tun) {
      Log.w('proxy-only start is not supported on iOS; TUN stays on');
    }

    if (Platform.isAndroid) {
      // tun=false：只开代理。core 按 config.yaml 拉起 mixed-port 等入站端口，
      // 不建 TUN、不走 VPN 授权；客户端自己把代理指到这个端口。
      final requested = tun
          ? await android.AndroidVpnService.start(
              profile.configDir,
              profileName: profile.name,
              controllerSocketPath: controllerSocketPath,
              allowList: allowList,
              allowedApplications: allowedApplications,
              disallowedApplications: disallowedApplications,
            )
          : await android.AndroidVpnService.startProxy(
              profile.configDir,
              profileName: profile.name,
              controllerSocketPath: controllerSocketPath,
            );
      if (!requested) return false;
      // Android establishes the TUN inside the `:vpn` process after the intent
      // returns, and cs.sock only appears once the core (and the TUN) are up.
      // Wait for the socket first so the status below is answered by the core
      // that is actually running, then confirm the state that was asked for.
      if (!await waitForService()) return false;
      return tun ? _waitForVpnState(true) : _waitForProxyState(true);
    }

    if (Platform.isIOS) {
      return IOSVpnService.start(profile);
    }

    if (_isDesktop) {
      if (!await _startDesktopService(
        controllerSocketPath: controllerSocketPath,
      )) {
        return false;
      }
      try {
        await _startDesktopCore(profile);
      } catch (e) {
        Log.e('starting the desktop core failed: $e');
        return false;
      }
      final vpnResponse = await ClashServiceApi.startVpn(profile, tun: tun);
      if (!vpnResponse.success) return false;
      // 关掉 TUN 时只能按代理判成功：入站端口起来了就算开起来了。
      return tun ? await ClashServiceApi.isVpnActive() : await isProxyActive();
    }

    return false;
  }

  static Future<bool> _startDesktopService({
    required String controllerSocketPath,
  }) async {
    if (Platform.isMacOS) {
      await MacOSServiceProcess.install(clashSocketPath: controllerSocketPath);
      return MacOSServiceProcess.isRunning();
    }

    if (Platform.isLinux) {
      if (await installSystemdService() != 0) return false;
      return isSystemdServiceRunning();
    }

    if (Platform.isWindows) {
      // A developer may run clashyservice directly from an elevated terminal
      // while testing. Reuse that API server instead of asking SCM to launch a
      // second instance that collides on the same named pipe.
      if (await ClashServiceApi.getServiceVersion() != null) return true;
      if (!await win.startService()) return false;
      // 服务已经在 RUNNING，但命名管道可能还没开始监听；先短轮询到管道可用，
      // 免得紧接着的 status 请求走进 2 秒一次的重试退避。
      await _waitUntilWindowsServiceReady();
      return true;
    }
    return false;
  }

  /// 等待 Windows 服务的控制管道可用，最多 2 秒。管道迟迟不就绪时由
  /// `_RetryInterceptor` 的重试退避兜底，所以这里只等、不判失败。
  static Future<void> _waitUntilWindowsServiceReady() async {
    for (var i = 0; i < 20; i++) {
      if (await ClashServiceApi.getServiceVersion() != null) return;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  static Future<ApiResp> reloadClashConfig() =>
      ClashServiceApi.reloadClashConfig();

  /// Which TUN state the platform reports. Waits until it reports [active].
  ///
  /// Android starts and stops its TUN asynchronously inside the `:vpn`
  /// process, so the state read right after the intent still belongs to the
  /// previous session. Callers that flip a switch would otherwise show the old
  /// value for a few seconds.
  /// Which proxy state the platform reports. Waits until it reports [active].
  ///
  /// 只开代理时 core 先交出 socket、再 ApplyConfig 拉起端口，读早了会拿到
  /// 「还没开」，开关就会自己弹回去。
  static Future<bool> _waitForProxyState(
    bool active, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      if (await isProxyActive() == active) return true;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return false;
  }

  static Future<bool> _waitForVpnState(
    bool active, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      if (await isVpnActive() == active) return true;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return false;
  }

  /// core 推送的实时状态：连接建立、TUN 开合、每 30 秒心跳各一帧。
  ///
  /// 移动端与桌面的 core 都在 `cs.sock` 上提供这条流；iOS 的隧道跟着系统
  /// 走，没有控制 socket，返回空流，调用方回到轮询。
  static Stream<ClashStatus> watchStatus() {
    if (Platform.isIOS) return Stream<ClashStatus>.empty();
    return ClashServiceApi.watchStatus();
  }

  /// 把路由模式交给服务端。桌面端的服务会就地生效并记进状态文件——App 关闭
  /// 期间托盘改的模式就是这么存下来的，下次起内核 App 靠状态流先对齐它。
  ///
  /// Android 的 core 也在 cs.sock 后面，走同一个接口：就地切换，不重启内核；
  /// 重载（含订阅刷新）之后由服务端重放这次选择，config.yaml 里的旧值不会盖回来。
  /// iOS 的隧道没有控制 socket，返回 `false`，mode 只能随配置重载生效。
  static Future<bool> setMode(String mode) async {
    if (Platform.isIOS) return false;
    try {
      final response = await ClashServiceApi.setMode(mode);
      if (!response.success) {
        Log.w('set Clash mode failed: ${response.msg}');
      }
      return response.success;
    } catch (e) {
      Log.e('set Clash mode failed: $e');
      return false;
    }
  }

  /// 代理是否在跑：入站端口在监听即为真，与 TUN 开不开无关。首页的运行
  /// 状态用这个，TUN 的有无用 [isVpnActive]。
  static Future<bool> isProxyActive() async {
    // iOS 没有控制 socket，core 只能跟隧道一起活，隧道的状态就是代理的状态。
    if (Platform.isIOS) return IOSVpnService.isActive();
    if (Platform.isAndroid || _isDesktop) {
      return ClashServiceApi.isClashRunning();
    }
    return false;
  }

  /// TUN 是否装着（与代理是否在跑无关）。
  static Future<bool> isVpnActive() async {
    // Android 也问 cs.sock：状态由 core 依据真实 TUN 回答。之前是读服务进程
    // 落盘的标记，进程被杀或手机重启后它仍写着「1」，首页就会一直转圈。
    if (Platform.isAndroid) return ClashServiceApi.isVpnActive();
    if (Platform.isIOS) return IOSVpnService.isActive();
    if (_isDesktop) return ClashServiceApi.isVpnActive();
    return false;
  }

  /// 起内核，但不开代理：控制器 API 就绪（/proxies 可用），不监听入站端口、
  /// 不装 TUN。开代理用 [startVpn]。
  ///
  /// iOS 的 core 只能跟隧道一起活，这里恒返回 false。
  static Future<bool> startCore(
    ClashProfile profile, {
    required String controllerSocketPath,
  }) async {
    if (Platform.isAndroid) {
      return android.AndroidVpnService.startCore(
        profile.configDir,
        profileName: profile.name,
        controllerSocketPath: controllerSocketPath,
      );
    }

    if (_isDesktop) {
      if (!await _startDesktopService(
        controllerSocketPath: controllerSocketPath,
      )) {
        return false;
      }
      await _startDesktopCore(profile);
      return true;
    }

    return false;
  }

  /// Starts the daemon's core unless it already runs; throws with the service's
  /// own message so callers can surface it.
  static Future<void> _startDesktopCore(ClashProfile profile) async {
    if (await ClashServiceApi.isCoreRunning()) return;

    final response = await ClashServiceApi.startClashCore(profile);
    if (response.success) return;

    final details = response.data ?? response.msg;
    throw StateError(
      details == null || '$details'.isEmpty
          ? 'Desktop service failed to start the Clash core.'
          : 'Desktop service failed to start the Clash core: $details',
    );
  }

  /// Reloads the Android core configuration without changing VPN state.
  static Future<bool> reloadCoreConfig(
    ClashProfile profile, {
    String? controllerSocketPath,
  }) async {
    if (!Platform.isAndroid) return false;
    return android.AndroidVpnService.reloadConfig(
      profile.configDir,
      profileName: profile.name,
      controllerSocketPath: controllerSocketPath,
    );
  }

  /// Hands [profile] to the running service and updates what it shows.
  ///
  /// The service owns the config and the refresh schedule, so the profile is
  /// only announced: Android also renames its notification title, while iOS and
  /// desktop have nothing else to update. Returns false when the service
  /// rejects the call, which means it is not running yet.
  static Future<bool> updateProfile(
    ClashProfile profile, {
    bool refresh = true,
    String? controllerSocketPath,
  }) async {
    final response = await ClashServiceApi.updateProfile(
      profile,
      refresh: refresh,
    );
    if (response?.success != true) return false;

    if (Platform.isAndroid) {
      await android.AndroidVpnService.updateProfile(
        profileName: profile.name ?? '',
        controllerSocketPath: controllerSocketPath,
      );
    }
    return true;
  }

  /// 停桌面服务（launchd / systemd / SCM）；移动端没有「服务」这个概念，
  /// 恒返回 `true`——要停移动端的内核请用 [stop]。
  ///
  /// Linux 只停止 systemd 服务、保留安装；Windows 停止 SCM 服务（未提权时
  /// 弹 UAC）。已停止时直接返回 `true`，不触发提权。
  static Future<bool> stopService() async {
    if (!_isDesktop) return true;

    if (Platform.isMacOS) {
      if (!await MacOSServiceProcess.isRunning()) return true;

      await MacOSServiceProcess.stop();
      return !await MacOSServiceProcess.isRunning();
    }

    if (Platform.isLinux) {
      if (!await isSystemdServiceRunning()) return true;
      await stopSystemdService();
      return !await isSystemdServiceRunning();
    }

    if (Platform.isWindows) {
      return win.stopService();
    }

    return false;
  }

  /// 关代理：撤 TUN 并关掉所有入站端口（mixed 等），内核与控制器继续存活，
  /// 所以关掉之后 /proxies 仍然可用。要连内核一起停用 [stop]。
  ///
  /// iOS 没有「只关代理」的形态：它的 core 跑在隧道进程里，关代理就等于
  /// [stop]。
  static Future<bool> stopVpn() async {
    if (Platform.isAndroid) {
      final stopped = await android.AndroidVpnService.stopVpn();
      if (!stopped) return false;
      return _waitForVpnState(false);
    }
    if (Platform.isIOS) {
      return stop();
    }

    if (!_isDesktop) return false;

    try {
      return (await ClashServiceApi.stopVpn()).success;
    } catch (e) {
      Log.e('stopping the desktop VPN failed: $e');
      return false;
    }
  }

  /// 关代理：撤 TUN、关掉所有入站端口，但内核与控制器继续存活，所以
  /// /proxies 等 API 仍然可用（托盘、UI 还能切节点）。要停内核用 [stopCore]。
  ///
  /// 移动端：Android 走 VPN 服务的「只关代理」路径，内核留在进程里；
  /// iOS 的 core 跑在隧道进程里，关代理只能停隧道。
  static Future<bool> stop() async {
    if (Platform.isAndroid) {
      final stopped = await android.AndroidVpnService.stopVpn();
      if (!stopped) return false;
      return _waitForVpnState(false);
    }
    // iOS 的 core 跑在隧道进程里，没有「内核活着但代理关着」的形态：
    // 关代理只能停隧道（内核随之结束），所以这里等价于 [stopCore]。
    if (Platform.isIOS) {
      return IOSVpnService.close();
    }

    if (!_isDesktop) return false;

    try {
      return (await ClashServiceApi.stopClash()).success;
    } catch (e) {
      Log.e('stopping the desktop proxy failed: $e');
      return false;
    }
  }

  /// 停内核：代理与内核一起结束。桌面端只停内核，服务进程还在（停服务用
  /// [stopService]）；移动端连 VPN 服务进程一起收掉。
  static Future<bool> stopCore() async {
    if (Platform.isAndroid) {
      final stopped = await android.AndroidVpnService.close();
      if (!stopped) return false;
      return _waitForVpnState(false);
    }
    if (Platform.isIOS) {
      return IOSVpnService.close();
    }

    if (!_isDesktop) return false;

    try {
      return (await ClashServiceApi.stopClashCore()).success;
    } catch (e) {
      Log.e('stopping the desktop Clash core failed: $e');
      return false;
    }
  }

  /// 卸载桌面端的服务本体。移动端没有「卸载服务」这回事：它们只有
  /// [stop]（停内核）与 [stopService]（无操作），这里恒返回 false。
  ///
  /// Linux 删除 systemd unit；Windows 卸载 SCM 服务（未提权时弹 UAC）。
  static Future<bool> uninstall() async {
    if (!_isDesktop) return false;

    if (Platform.isMacOS) {
      await MacOSServiceProcess.uninstall();
      return !await MacOSServiceProcess.isRunning();
    }

    if (Platform.isLinux) {
      if (!await File(systemdUnitPath).exists()) return true;
      await uninstallSystemdService();
      return !await File(systemdUnitPath).exists();
    }

    if (Platform.isWindows) {
      return win.uninstallService();
    }

    return false;
  }
}
