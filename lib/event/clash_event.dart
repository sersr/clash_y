import 'dart:async';
import 'dart:io' as io;

import 'package:clash_service/clash_service.dart';
import 'package:common/common.dart';
import 'package:dio/dio.dart';
import 'package:file/file.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_nop/flutter_nop.dart';
import 'package:nop/nop.dart';

import '../pages/home/widget/dashboard/ip_addr.dart';

final class ClashEvent extends ProviderBase {
  new();
  static final provider = PageInstanceCreator<ClashEvent>.shared(
    () => ClashEvent(),
  );

  String get appConfigPath => G.appConfigPath;
  String get unixSocketPath => G.unixSocketPath;

  final ClashApi clashApi = .new(
    appConfigPath: G.appConfigPath,
    unixSocketPath: G.unixSocketPath,
  );

  final _mixedPort = SettingsHive.mixedPort.val;
  final _allowLan = SettingsHive.allowLan.val;
  final _ipv6 = SettingsHive.ipv6.val;
  final _logLevel = SettingsHive.logLevel.val;
  final _tunStack = SettingsHive.tunStack.val;
  final _mode = SettingsHive.mode.val;

  /// 自持的监听 ref：任一设置变化都合并成一次 [scheduleApply]。
  late final _settingsRef = Ref(onChanged: scheduleApply);

  /// 5 个设置项都 [Ref] 到同一个 ref 上，写法和顺序与旧版合并监听一致。
  void _holdSettings(Ref ref) {
    _mixedPort.watchRef(ref);
    _allowLan.watchRef(ref);
    _ipv6.watchRef(ref);
    _logLevel.watchRef(ref);
    _tunStack.watchRef(ref);
    _mode.watchRef(ref);
  }

  void updateMode(SettingMode mode) {
    if (SettingsHive.mode.value == mode) return;
    SettingsHive.mode.value = mode;
    // 模式是点一下就期待生效的，不放进合并窗口。
    unawaited(applyConfig(immediate: true));
  }

  Timer? _refreshIp;

  AppLifecycleListener? _applifecle;

  @override
  void onInit() {
    _holdSettings(_settingsRef);
    _createTimer();
    _applifecle = .new(
      onHide: () {
        _refreshIp?.cancel();
        _refreshIp = null;
      },
      onResume: () {
        _createTimer();
      },
    );
    super.onInit();
  }

  void _createTimer() {
    _refreshIp?.cancel();
    _refreshIp = Timer.periodic(
      const Duration(minutes: 5),
      (t) => ipInfo.refresh(),
    );
  }

  @override
  void onDispose() {
    _settingsRef.dispose();
    _applyTimer?.cancel();
    _applyTimer = null;
    _applifecle?.dispose();
    _applifecle = null;
    _refreshIp?.cancel();
    _refreshIp = null;
    super.onDispose();
  }

  Future<void> closeConnection(String id) => clashApi.closeConnection(id);

  Future<void> updateConfig(Profile profile) async {
    try {
      await syncConfigDotYaml(profile);
      await applyConfig(immediate: true);
    } catch (e) {
      Log.i(e);
    }
  }

  late final ipInfo = NotifierRefAsync<IPInfo>(((Ref ref) async {
    _holdSettings(ref);
    final running = await wrap(ClashService.isProxyActive) ?? false;
    return await IpAddr.getIpInfo(viaProxy: running);
  }), retryDuration: const Duration(seconds: 10));

  Future<ClashProfile> currentClashProfile() => _currentProfile.valueAsync;

  Future<String> _initConfig() =>
      initConfigPath((profile) => reloadConfigs(profile));

  late final _currentProfile = ((Ref ref) async {
    final path = await _initConfig();
    return BaseConfig.currentProfileData.watchRef(ref).toClashProfile(path);
  }).val;

  /// 设置变了：先合并 [applyDelay] 内的连续改动，再跑一次 [applyConfig]。
  ///
  /// 每次调用都会重置计时，所以最后那一下改动一定落到内核上（旧版用
  /// `if (timer.isActive) return` 丢掉过后续改动）。
  void scheduleApply() {
    _applyTimer?.cancel();
    _applyTimer = Timer(
      applyDelay,
      () => unawaited(applyConfig(immediate: true)),
    );
  }

  static const applyDelay = Duration(milliseconds: 400);

  Timer? _applyTimer;
  Future<void>? _applying;
  bool _applyAgain = false;

  /// 把 App 的设置落到 config.yaml，并让运行中的内核按它重建。
  ///
  /// 平台差异全部收在这里，调用方只说「配置变了」：
  /// - 桌面：把模式交给服务端后就地重载；
  /// - Android：先写 config.yaml（它是移动端重启后的唯一依据），TUN 在跑时只能
  ///   热重载（重建会连带撤掉 TUN），否则走 VPN 服务重建；
  /// - iOS：让内核直接读 config.yaml。
  ///
  /// 同一时刻只跑一轮：执行期间再来的请求会在本轮结束后按最新设置补跑，不会并发
  /// 写文件，也不会丢改动。
  Future<void> applyConfig({bool immediate = false}) {
    if (!immediate) {
      scheduleApply();
      return _applying ?? Future<void>.value();
    }

    _applyTimer?.cancel();
    if (_applying case var running?) {
      // 这一轮用的还是旧设置，等它结束再按最新值跑一次。
      _applyAgain = true;
      return running;
    }

    final future = _applying = _applyOnce();
    return future.whenComplete(() {
      _applying = null;
      if (_applyAgain) {
        _applyAgain = false;
        unawaited(applyConfig(immediate: true));
      }
    });
  }

  Future<void> _applyOnce() async {
    try {
      final profile = await currentClashProfile();
      await _writeSettings();
      await _reloadEngine(profile);
      proxyData.refresh();
    } catch (e) {
      Log.e('apply Clash config failed: $e');
    }
  }

  late final proxyData = NotifierRefAsyncScope(
    (Ref ref) => clashApi.getProxies(),
  );

  /// 把设置写进 config.yaml。移动端的服务端只认这个文件：重启内核、冷启动都
  /// 按它来，不写的话改了设置也只在这一轮内存里生效。
  Future<void> _writeSettings() async {
    if (!io.Platform.isAndroid && !io.Platform.isIOS) return;
    await syncConfigDotYaml(BaseConfig.currentProfileData.value);
  }

  Future<void> _reloadEngine(ClashProfile profile) async {
    if (io.Platform.isMacOS || io.Platform.isLinux || io.Platform.isWindows) {
      // 先把 App 当前的模式交给服务端：它记着这份值，重载完会按它纠正
      // config.yaml 里的旧 mode，否则 App 里改的模式会被服务端的旧值盖回去。
      await ClashService.setMode(SettingsHive.mode.value.name);
      final response = await ClashService.reloadClashConfig();
      if (!response.success) {
        Log.e('reload Clash config failed: ${response.data}');
        return;
      }
      Log.i(response.data);
      return;
    }

    // 移动端的内核也在 cs.sock 后面，模式先就地切过去，用户不必等重载完成。
    await ClashService.setMode(SettingsHive.mode.value.name);

    if (io.Platform.isAndroid) {
      // TUN 在跑时只能热重载：重走一遍 VpnService 会撤掉 TUN，用户会看到 VPN
      // 断开。端口或规则的变化照样由 mihomo 自己加载。
      if (await ClashService.isVpnActive()) {
        await clashApi.updateConfigPath(configYaml.path);
        return;
      }
      final accepted = await ClashService.reloadCoreConfig(
        profile,
        controllerSocketPath: unixSocketPath,
      );
      if (!accepted) {
        Log.e('failed to request Android core configuration reload');
      }
      return;
    }

    await clashApi.updateConfigPath(configYaml.path);
  }

  File getFile(String url) {
    return G.getCacheFile(url);
  }

  final dlConfigDio = Dio();

  /// The freshest copy of [profile] known to the store.
  ///
  /// Queued refreshes may have been started with a profile that has since been
  /// updated (or just downloaded by another tick), so the queued task re-reads
  /// it instead of trusting the captured snapshot.
  Profile _latestProfile(Profile profile) {
    final id = profile.id;
    if (id == null) return profile;
    return BaseConfig.profiles.value[id] ?? profile;
  }

  Future<bool> reloadConfigs(Profile profile, {bool refresh = false}) async {
    if (profile.url == null) return false;

    final res = await EventQueue.run(profile.id, () async {
      profile = _latestProfile(profile);
      final url = profile.url;
      if (url == null) return false;

      var file = getFile(url);

      final fileExists = await file.exists();
      if (!fileExists || profile.shouldUpdate() || refresh) {
        try {
          Log.w('update: $url');

          final responseFile = await dlConfigDio.get<String>(
            url,
            options: .new(
              responseType: ResponseType.plain,
              headers: {'User-Agent': 'clash/mihomo'},
            ),
          );
          final fileData = responseFile.data;
          final info =
              responseFile.headers['subscription-userinfo']?.firstOrNull ?? '';

          final disposition = responseFile.headers['content-disposition'];

          final fileName = _getFilenameFromContentDisposition(
            disposition?.join(''),
          );
          final userInfo = _parseSubscriptionUserInfo(info);

          final baseName = file.path;

          if (fileData != null && fileData.isNotEmpty) {
            final fileTemp = file.parent.childFile('$baseName.temp');
            if (!await fileTemp.exists()) {
              await fileTemp.create(recursive: true);
            }

            await fileTemp.writeAsString(fileData, flush: true);
            if (!await file.exists()) {
              await file.create(recursive: true);
            }
            await fileTemp.rename(file.path);
          }

          profile = profile.copyWith(
            rawName: fileName,
            upload: userInfo['upload'],
            download: userInfo['download'],
            total: userInfo['total'],
            expire: userInfo['expire'],
            updateTime: DateTime.now(),
            name: profile.name,
            updateInterval: profile.updateInterval,
            url: profile.url,
            scriptId: profile.scriptId,
          );
        } catch (e, s) {
          Log.e('$e,$s');
          profile = profile.copyWith(
            isError: true,
            updateTime: DateTime.now(),
            name: profile.name,
            updateInterval: profile.updateInterval,
            url: profile.url,
            scriptId: profile.scriptId,
          );
        }
      }

      if (profile.id case var id?
          when BaseConfig.profiles.val.aMap.containsKey(id)) {
        BaseConfig.profiles.val.aMap[id] = profile;
      }
      return true;
    });

    return res;
  }
}

String? _getFilenameFromContentDisposition(String? header) {
  if (header == null || header.isEmpty) return null;

  // 1) 优先解析 RFC 5987 的 filename*=charset'lang'encoded
  final starMatch = RegExp(
    r"filename\*\s*=\s*([^']*)'[^']*'([^;]+)",
    caseSensitive: false,
  ).firstMatch(header);

  if (starMatch != null) {
    final charset = (starMatch.group(1) ?? 'UTF-8').toUpperCase();
    final encoded = starMatch.group(2)!.trim();
    try {
      if (charset == 'ISO-8859-1') {
        // 逐字节 %XX 解码后按 latin1 还原
        final bytes = <int>[];
        for (var i = 0; i < encoded.length; i++) {
          if (encoded[i] == '%' && i + 2 < encoded.length) {
            bytes.add(int.parse(encoded.substring(i + 1, i + 3), radix: 16));
            i += 2;
          } else {
            bytes.add(encoded.codeUnitAt(i));
          }
        }
        return String.fromCharCodes(bytes);
      }
      return Uri.decodeComponent(encoded); // UTF-8
    } catch (_) {
      // 解码失败就继续尝试普通 filename
    }
  }

  // 2) 普通 filename=，支持带引号（含转义 \"）和不带引号
  final match = RegExp(
    r'''filename\s*=\s*(?:"((?:[^"\\]|\\.)*)"|([^;]+))''',
    caseSensitive: false,
  ).firstMatch(header);

  if (match != null) {
    final quoted = match.group(1);
    if (quoted != null) {
      // 还原 \" \\ 等转义
      return quoted.replaceAllMapped(RegExp(r'\\(.)'), (m) => m.group(1)!);
    }
    final unquoted = match.group(2)?.trim();
    if (unquoted != null && unquoted.isNotEmpty) return unquoted;
  }

  return null;
}

Map<String, int> _parseSubscriptionUserInfo(String info) {
  final values = <String, int>{};
  for (final part in info.split(';')) {
    final separator = part.indexOf('=');
    if (separator < 0) continue;

    final key = part.substring(0, separator).trim().toLowerCase();
    if (key != 'upload' &&
        key != 'download' &&
        key != 'total' &&
        key != 'expire') {
      continue;
    }

    final value = int.tryParse(part.substring(separator + 1).trim());
    if (value != null) values[key] = value;
  }
  return values;
}

extension ProfileServiceX on Profile {
  /// Builds the service payload for this profile.
  ClashProfile toClashProfile(String configDir) {
    return ClashProfile(
      configDir: configDir,
      id: id,
      name: showName,
      url: url,
      updateInterval: updateInterval,
      updateTime: updateTime,
      script: SettingsHive.getScript(scriptId)?.script,
    );
  }
}
