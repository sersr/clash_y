import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:nop/nop.dart';

import '../api/dio/unix_socket_dio.dart';
import 'clash_profile.dart';
import 'config.dart';
import 'response.dart';

abstract final class _Apis {
  static const serviceVersion = 'version';
  static const clashStartCore = 'clash/core';
  static const clashCoreStatus = 'clash/core/status';
  static const clashStop = 'clash/stop';
  static const clashCoreStop = 'clash/core/stop';
  static const clashStatus = 'clash/status';
  static const clashVpnStart = 'clash/vpn/start';
  static const clashVpnStop = 'clash/vpn/stop';
  static const clashVpnStatus = 'clash/vpn/status';
  static const clashEvents = 'clash/events';
  static const clashMode = 'clash/mode';
  static const clashReload = 'clash/reload';
  static const clashProfile = 'clash/profile';
}

abstract final class ClashServiceApi {
  /// Socket the client talks to. The desktop daemon by default; the mobile
  /// tunnel sets it once during app start, before the first request.
  static String socketPath = clashSocket;

  static final _dio = Dio(
    .new(baseUrl: 'http://localhost/', contentType: Headers.jsonContentType),
  )..interceptors.add(_RetryInterceptor());
  static Future<String?> getServiceVersion() async {
    try {
      final res = await _dio.get(_Apis.serviceVersion);
      if (res.data case Map<String, dynamic> body) {
        final response = ApiResp<String>.transform(body);
        final serviceVersion = response.autoData();
        if (response.success && serviceVersion != null) {
          return serviceVersion;
        }
      }
      Log.e('Invalid clashyService version response: ${res.data}');
    } on DioException catch (error) {
      Log.e('Failed to read clashyService version: $error');
    }
    return null;
  }

  /// One non-retrying probe of the control API: Android starts its service
  /// asynchronously, so callers poll this instead of waiting on retries.
  static Future<bool> isReady() async {
    try {
      final res = await _RetryInterceptor._implDio.get<Object?>(
        _Apis.serviceVersion,
      );
      return res.data is Map;
    } catch (_) {
      return false;
    }
  }

  static Future<ApiResp> startClashCore(ClashProfile profile) async {
    final res = await _dio.post(_Apis.clashStartCore, data: profile.toJson());

    return .transform(res.data);
  }

  /// Starts the proxy. When `tun` is false, only inbound ports (mixed, etc.) listen and no TUN is installed, suitable for
  /// letting the app point at mixed-port itself.
  static Future<ApiResp> startVpn(
    ClashProfile profile, {
    bool tun = true,
  }) async {
    final res = await _dio.post(
      _Apis.clashVpnStart,
      data: {...profile.toJson(), 'tun': tun},
    );

    return .transform(res.data);
  }

  /// Switches the routing mode in place (global/rule/direct): the service does not restart the core, only changes the routing policy,
  /// and records the value in the state file so a mode changed by the tray while the app is closed survives.
  static Future<ApiResp> setMode(String mode) async {
    final res = await _dio.post(_Apis.clashMode, data: {'mode': mode});

    return .transform(res.data);
  }

  static Future<ApiResp> stopVpn() async {
    final res = await _dio.post(_Apis.clashVpnStop);

    return .transform(res.data);
  }

  /// Stops the proxy: removes TUN, closes inbound ports, and keeps the core and controller alive (/proxies works).
  static Future<ApiResp> stopClash() async {
    final res = await _dio.post(_Apis.clashStop);

    return .transform(res.data);
  }

  /// Stops the core: stops the proxy, then shuts down the core entirely; the service process itself stays.
  static Future<ApiResp> stopClashCore() async {
    final res = await _dio.post(_Apis.clashCoreStop);

    return .transform(res.data);
  }

  static Future<ApiResp> reloadClashConfig() async {
    final res = await _dio.post(_Apis.clashReload);

    return .transform(res.data);
  }

  /// Hands [profile] to the running service. Unless [refresh] is false it
  /// also refreshes the subscription; with `refresh: false` only the schedule
  /// is stored, which is what the app wants right after writing config.yaml.
  static Future<ApiResp?> updateProfile(
    ClashProfile profile, {
    bool refresh = true,
  }) async {
    try {
      final res = await _dio.post(
        _Apis.clashProfile,
        data: profile.toJson(),
        queryParameters: refresh ? null : {'refresh': 'false'},
      );
      return ApiResp.transform(res.data);
    } catch (e) {
      Log.d('profile API unavailable: $e');
      return null;
    }
  }

  /// Whether the core is running (start/stop state): independent of whether the proxy is on.
  static Future<bool> isCoreRunning() async {
    try {
      final res = await _dio.get(_Apis.clashCoreStatus);
      final response = ApiResp.transform(res.data);
      return response.success && response.data == true;
    } catch (_) {
      return false;
    }
  }

  /// Whether the proxy is running (inbound ports listening): a single HTTP query to
  /// `GET /clash/status`, independent of TUN.
  ///
  /// One-shot fallback when [watchStatus] is unavailable; use the status stream for live updates.
  static Future<bool> isClashRunning() async {
    try {
      final res = await _RetryInterceptor._implDio.get(_Apis.clashStatus);
      final response = ApiResp.transform(res.data);
      return response.success && response.data == true;
    } catch (_) {
      return false;
    }
  }

  /// Subscribes to the core status stream: `GET /clash/events`, one JSON snapshot per line.
  ///
  /// The core pushes once on connect, immediately when TUN opens or closes, then a heartbeat every 30 seconds.
  /// Reconnects with 1/2/4/8 second backoff after a disconnect; callers only consume events.
  static Stream<ClashStatus> watchStatus() async* {
    var backoff = const Duration(seconds: 1);
    while (true) {
      var buffer = '';
      try {
        final res = await _RetryInterceptor._implDio.get<ResponseBody>(
          _Apis.clashEvents,
          options: Options(responseType: ResponseType.stream),
        );
        final body = res.data;
        if (body == null) {
          throw StateError('the status stream returned no body');
        }
        backoff = const Duration(seconds: 1);
        await for (final chunk in body.stream) {
          buffer += utf8.decode(chunk, allowMalformed: true);
          var end = buffer.indexOf('\n');
          while (end >= 0) {
            final line = buffer.substring(0, end).trim();
            buffer = buffer.substring(end + 1);
            end = buffer.indexOf('\n');
            if (line.isEmpty) continue;
            final status = _parseStatus(line);
            if (status != null) yield status;
          }
        }
      } catch (_) {
        // Core not started, restarted, or connection dropped: reconnect after backoff; the next snapshot fills in the state.
      }
      await Future<void>.delayed(backoff);
      if (backoff < const Duration(seconds: 8)) {
        backoff *= 2;
      }
    }
  }

  static ClashStatus? _parseStatus(String line) {
    try {
      if (jsonDecode(line) case final Map<Object?, Object?> json) {
        // Old services lack the `proxy` field in the frame; there `vpn` is the proxy state.
        return ClashStatus(
          core: json['core'] == true,
          proxy: (json['proxy'] ?? json['vpn']) == true,
          vpn: json['vpn'] == true,
          mode: switch (json['mode']) {
            final String value when value.isNotEmpty => value,
            _ => null,
          },
        );
      }
    } catch (_) {
      // Ignore heartbeats or partial lines at chunk boundaries.
    }
    return null;
  }

  /// Whether the proxy is running. The core answers from the real state, so it is naturally
  /// false after the process is killed or the phone reboots; probe with a non-retrying client so a stopped core does not block for 3 x 2 seconds.
  static Future<bool> isVpnActive() async {
    try {
      final res = await _RetryInterceptor._implDio.get(_Apis.clashVpnStatus);
      final response = ApiResp.transform(res.data);
      return response.success && response.data == true;
    } catch (_) {
      return false;
    }
  }
}

class _RetryInterceptor extends Interceptor {
  /// Built on the first request, so it picks up the socket the app resolved
  /// during start-up.
  static Dio? _client;

  static Dio get _implDio => _client ??= Dio(
    .new(baseUrl: 'http://localhost/', contentType: Headers.jsonContentType),
  )..httpClientAdapter = UnixSocketAdapter(ClashServiceApi.socketPath);

  @override
  void onRequest(
    RequestOptions options,
    RequestInterceptorHandler handler,
  ) async {
    Object? error;
    var count = 3;

    while (count > 0) {
      count -= 1;
      try {
        final res = await _implDio.fetch(options);
        handler.resolve(res);
        return;
      } catch (e) {
        error = e;
        if (!_isServiceStartingError(e)) break;
        Log.w('clashyService is not ready yet: $e');
        if (count > 0) {
          await Future<void>.delayed(const Duration(seconds: 2));
        }
      }
    }

    if (error case DioException e) {
      handler.reject(e);
    } else {
      handler.reject(DioException(requestOptions: options, error: error));
    }
  }

  /// Right after service start connections may be refused, or the Windows named pipe is not yet created/busy.
  ///
  /// Wait briefly and retry in that case; fail immediately on other errors.
  static bool _isServiceStartingError(Object error) {
    final cause = error is DioException ? error.error : error;
    if (cause is SocketException) {
      final code = cause.osError?.errorCode;
      return code == 2 || // ENOENT
          code == 61 || // ECONNREFUSED (macOS/BSD)
          code == 111 || // ECONNREFUSED (Linux)
          code == 10061; // WSAECONNREFUSED (Windows)
    }
    // dart_ipc's Windows named pipe errors implement IOException (e.g. pipe not created yet).
    return cause is IOException;
  }
}

/// One status frame pushed by the core.
///
/// [core] whether the core is responding; [proxy] whether inbound ports are listening, from the same source as `/clash/status`
/// and the criterion for 'proxy on'; [vpn] whether TUN is installed, from the same source as `/clash/vpn/status`.
/// After turning TUN off [proxy] is still true.
///
/// [mode] is the core's current routing mode (global/rule/direct), null when the proxy is off.
/// Mode changes from the tray are pushed through this field, and the app syncs its own settings from it.
class ClashStatus {
  const ClashStatus({
    required this.core,
    required this.proxy,
    required this.vpn,
    this.mode,
  });

  final bool core;
  final bool proxy;
  final bool vpn;
  final String? mode;

  @override
  String toString() =>
      'ClashStatus(core: $core, proxy: $proxy, vpn: $vpn, mode: $mode)';
}
