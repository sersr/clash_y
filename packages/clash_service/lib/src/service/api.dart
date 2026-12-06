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

  /// 开代理。`tun` 为 false 时只监听入站端口（mixed 等），不装 TUN，适合
  /// 让 App 自己指向 mixed-port 的场景。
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

  /// 就地切换路由模式（global/rule/direct）：服务端不重启内核，只改路由策略，
  /// 并把值记进状态文件，App 关闭期间托盘改的模式靠它留下来。
  static Future<ApiResp> setMode(String mode) async {
    final res = await _dio.post(_Apis.clashMode, data: {'mode': mode});

    return .transform(res.data);
  }

  static Future<ApiResp> stopVpn() async {
    final res = await _dio.post(_Apis.clashVpnStop);

    return .transform(res.data);
  }

  /// 关代理：撤 TUN、关掉入站端口，内核与控制器继续存活（/proxies 可用）。
  static Future<ApiResp> stopClash() async {
    final res = await _dio.post(_Apis.clashStop);

    return .transform(res.data);
  }

  /// 停内核：撤代理后把内核整个结束，服务进程本身还在。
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

  /// 内核是否在跑（start/stop 的状态）：与代理是否开着无关。
  static Future<bool> isCoreRunning() async {
    try {
      final res = await _dio.get(_Apis.clashCoreStatus);
      final response = ApiResp.transform(res.data);
      return response.success && response.data == true;
    } catch (_) {
      return false;
    }
  }

  /// 代理是否在跑（入站端口是否在监听）：一次 HTTP 查询，走
  /// `GET /clash/status`，与 TUN 开不开无关。
  ///
  /// 这是 [watchStatus] 不可用时的一次性兜底；实时跟随用状态流。
  static Future<bool> isClashRunning() async {
    try {
      final res = await _RetryInterceptor._implDio.get(_Apis.clashStatus);
      final response = ApiResp.transform(res.data);
      return response.success && response.data == true;
    } catch (_) {
      return false;
    }
  }

  /// 订阅 core 的状态流：`GET /clash/events`，每行一个 JSON 快照。
  ///
  /// core 在连接建立时推一次、TUN 开合时立刻推一次、之后每 30 秒心跳一次。
  /// 断线后按 1/2/4/8 秒退避重连，调用方只需消费事件。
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
        // core 没起、被重启或连接被断开：退避后重连，状态由下一次快照补齐。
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
        // 旧版服务没有 `proxy` 这一帧字段，那边的 `vpn` 就是代理状态。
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
      // 心跳或分片边界上的残行忽略即可。
    }
    return null;
  }

  /// 代理是否在跑。core 依据真实 TUN 回答，进程被杀或手机重启后自然是
  /// false；探测用不带重试的 client，core 没起时不能卡 3 × 2 秒。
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

  /// 服务刚启动时连接会被拒绝，或 Windows 命名管道尚未创建/繁忙。
  ///
  /// 此时短暂等待后重试；其他错误立即失败。
  static bool _isServiceStartingError(Object error) {
    final cause = error is DioException ? error.error : error;
    if (cause is SocketException) {
      final code = cause.osError?.errorCode;
      return code == 2 || // ENOENT
          code == 61 || // ECONNREFUSED (macOS/BSD)
          code == 111 || // ECONNREFUSED (Linux)
          code == 10061; // WSAECONNREFUSED (Windows)
    }
    // dart_ipc 的 Windows 命名管道错误实现 IOException（例如管道尚未创建）。
    return cause is IOException;
  }
}

/// core 推送的一帧状态。
///
/// [core] 内核是否在应答；[proxy] 入站端口是否在监听，与 `/clash/status`
/// 同源，这是「代理开着」的判据；[vpn] TUN 是否装着，与 `/clash/vpn/status`
/// 同源。关掉 TUN 后 [proxy] 仍为 true。
///
/// [mode] 是内核当前的路由模式（global/rule/direct），代理没开时为 null。
/// 托盘改了模式会从这一列推过来，App 据此同步自己的设置。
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
