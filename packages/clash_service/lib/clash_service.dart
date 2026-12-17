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

  /// Whether the desktop background service is installed.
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
      // The version cannot be read before the socket is ready (the daemon was just launched by launchd, or is being
      // reinstalled). Reinstalling now would cut off a running proxy once, so wait for it to hand over the socket first
      // and ask again.
      if (await waitForService(timeout: const Duration(seconds: 3))) {
        serviceVersion = await ClashServiceApi.getServiceVersion();
      }
      if (serviceVersion != null && !_isVersionOlder(serviceVersion, version)) {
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
  /// When [allowList] is `true`, only [allowedApplications] (plus the Android VPN
  /// package name itself) are included in the VPN; when `false`, global routing and
  /// the [disallowedApplications] exclusion list are used.
  ///
  /// Returns `false` if the platform has no VPN backend or startup fails.
  /// One-tap proxy start: [startCore] starts the core, then [startVpn] immediately.
  ///
  /// Call the two methods separately for independent control; [stopVpn] only stops the proxy, [stop] stops the core.
  static Future<bool> start(
    ClashProfile profile, {
    bool allowList = false,
    bool tun = true,
    List<String> allowedApplications = const [],
    List<String> disallowedApplications = const [],
    required String controllerSocketPath,
  }) async {
    if (Platform.isIOS) {
      // On iOS the core only lives with the tunnel; there is no core-only phase.
      return IOSVpnService.start(profile);
    }

    if (Platform.isAndroid) {
      // Android's start-proxy command starts the core and the proxy (or TUN) at once in the `:vpn` process.
      // Calling startCore first would start the core twice and close the inbound ports in between.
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

  /// Starts the proxy: opens inbound ports (mixed, etc.) and, when [tun] is `true`, also installs TUN to take over system
  /// traffic. Starts the core first if it is not running.
  ///
  /// `tun: false` is a ports-only proxy: the app points its traffic at mixed-port itself and
  /// system routes are unchanged. Mobile has no such path right now (Android's start always establishes
  /// TUN; the iOS core only lives with the tunnel), so [tun] is ignored.
  ///
  /// To only have the core and API available without starting the proxy, use [startCore].
  static Future<bool> startVpn(
    ClashProfile profile, {
    bool allowList = false,
    bool tun = true,
    List<String> allowedApplications = const [],
    List<String> disallowedApplications = const [],
    required String controllerSocketPath,
  }) async {
    // On iOS the core only lives with the tunnel; there is no ports-only form.
    if (Platform.isIOS && !tun) {
      Log.w('proxy-only start is not supported on iOS; TUN stays on');
    }

    if (Platform.isAndroid) {
      // tun=false: ports only. The core opens mixed-port and other inbound ports from config.yaml,
      // without TUN or VPN authorization; clients point their proxy at the port themselves.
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
      // When TUN is off, success is judged by the proxy alone: the proxy is up once inbound ports are listening.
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
      // The service is already RUNNING, but the named pipe may not be listening yet; poll briefly until the pipe is ready
      // so the immediately following status request does not hit the 2-second retry backoff.
      await _waitUntilWindowsServiceReady();
      return true;
    }
    return false;
  }

  /// Waits for the Windows service control pipe, up to 2 seconds. If the pipe is still not ready,
  /// `_RetryInterceptor`'s retry backoff handles it, so this only waits without reporting failure.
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
  /// With ports-only proxy, the core hands over the socket first and then calls ApplyConfig to open ports; reading too early returns
  /// 'not started yet' and the toggle bounces back by itself.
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

  /// Real-time state pushed by the core: one frame on connection, on TUN open/close, and every 30 seconds as a heartbeat.
  ///
  /// Both mobile and desktop cores serve this stream on `cs.sock`; the iOS tunnel follows the system
  /// and has no control socket, so return an empty stream and let callers fall back to polling.
  static Stream<ClashStatus> watchStatus() {
    if (Platform.isIOS) return Stream<ClashStatus>.empty();
    return ClashServiceApi.watchStatus();
  }

  /// Hands the routing mode to the service. The desktop service applies it in place and records it in the state file — the mode
  /// changed by the tray while the app is closed is stored this way; on the next core start the app aligns to it via the status stream.
  ///
  /// The Android core is also behind cs.sock and uses the same endpoint: switch in place without restarting the core;
  /// after a reload (including subscription refresh) the service replays this choice so the old value in config.yaml does not override it.
  /// The iOS tunnel has no control socket and returns `false`; mode only takes effect on config reload.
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

  /// Whether the proxy is running: true when inbound ports are listening, independent of TUN. The home running
  /// state uses this; use [isVpnActive] for whether TUN is installed.
  static Future<bool> isProxyActive() async {
    // iOS has no control socket; the core only lives with the tunnel, so tunnel state is proxy state.
    if (Platform.isIOS) return IOSVpnService.isActive();
    if (Platform.isAndroid || _isDesktop) {
      return ClashServiceApi.isClashRunning();
    }
    return false;
  }

  /// Whether TUN is installed (independent of whether the proxy is running).
  static Future<bool> isVpnActive() async {
    // Android also asks cs.sock: the core answers from the real TUN state. Previously it read a flag written to disk
    // by the service process, which still said '1' after the process was killed or the phone rebooted, leaving the home page spinning forever.
    if (Platform.isAndroid) return ClashServiceApi.isVpnActive();
    if (Platform.isIOS) return IOSVpnService.isActive();
    if (_isDesktop) return ClashServiceApi.isVpnActive();
    return false;
  }

  /// Starts the core without starting the proxy: controller API is ready (/proxies works), inbound ports are not listening,
  /// and TUN is not installed. Use [startVpn] to start the proxy.
  ///
  /// The iOS core only lives with the tunnel; always returns false here.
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

  /// Stops the desktop service (launchd / systemd / SCM); mobile has no concept of a service,
  /// so this always returns `true` — use [stop] to stop the mobile core.
  ///
  /// On Linux this only stops the systemd service and keeps it installed; on Windows it stops the SCM service (prompts UAC
  /// when not elevated). Returns `true` directly if already stopped, without triggering elevation.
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

  /// Stops the proxy: removes TUN and closes all inbound ports (mixed, etc.); the core and controller keep running,
  /// so /proxies remains available afterwards. Use [stop] to stop the core too.
  ///
  /// iOS has no 'proxy only' form: its core runs in the tunnel process, so stopping the proxy means
  /// [stop].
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

  /// Stops the proxy: removes TUN and closes all inbound ports, while the core and controller keep running, so
  /// APIs such as /proxies remain available (the tray and UI can still switch nodes). Use [stopCore] to stop the core.
  ///
  /// Mobile: Android uses the VPN service's 'proxy only' path and keeps the core in the process;
  /// the iOS core runs in the tunnel process, where stopping the proxy can only stop the tunnel.
  static Future<bool> stop() async {
    if (Platform.isAndroid) {
      final stopped = await android.AndroidVpnService.stopVpn();
      if (!stopped) return false;
      return _waitForVpnState(false);
    }
    // The iOS core runs in the tunnel process; there is no 'core alive, proxy off' form:
    // stopping the proxy can only stop the tunnel (ending the core), so this is equivalent to [stopCore].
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

  /// Stops the core: proxy and core end together. On desktop this only stops the core; the service process stays (use
  /// [stopService] to stop the service); on mobile the VPN service process is torn down too.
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

  /// Uninstalls the desktop service itself. Mobile has no 'uninstall service': it only has
  /// [stop] (stops the core) and [stopService] (no-op), so this always returns false.
  ///
  /// On Linux this removes the systemd unit; on Windows it uninstalls the SCM service (prompts UAC when not elevated).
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
