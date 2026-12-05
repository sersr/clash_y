import 'dart:async';
import 'dart:io' show Platform;
import 'dart:isolate';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart' show PlatformException;

import 'vpn_api.g.dart';

/// Drives `io.aote.vpnService.ClashVpnService` from Dart.
///
/// Dart only bridges: every command is one call into the Kotlin
/// `io.aote.vpnService.ClashServiceAndroidPlugin`, which owns the Android side
/// of the flow — consent dialog, intent assembly, and waiting for the service's
/// verdict. The bindings are pigeon native interop, so the call goes straight
/// through JNI: no `MethodChannel`, no message loop, and a failure arrives as a
/// `PlatformException` carrying the reason. Nothing on this side keeps state,
/// parses results or polls.
///
/// Those calls block for as long as the command takes (a cold TUN start, or the
/// consent dialog), so they run on a dedicated background isolate. The UI
/// isolate only ever sees one `Future` per command.
abstract final class AndroidVpnService {
  /// Whether the plugin can run on the current platform.
  static bool get isSupported => Platform.isAndroid;

  /// Starts the VPN service for [configDir].
  ///
  /// Returns `false` when the platform is not Android, when [configDir] is
  /// empty, when the user rejects (or never answers) the VPN consent dialog, or
  /// when the service refused to bring the TUN and the core up.
  ///
  /// A `true` result means `ClashVpnService` confirmed the start, which is
  /// later than "the intent was accepted": callers that need mihomo itself
  /// still wait for its control socket.
  static Future<bool> start(
    String configDir, {
    String? profileName,
    String? controllerSocketPath,
    bool allowList = false,
    List<String> allowedApplications = const <String>[],
    List<String> disallowedApplications = const <String>[],
  }) {
    if (!isSupported) {
      _log('Not running on Android');
      return Future<bool>.value(false);
    }

    final directory = configDir.trim();
    if (directory.isEmpty) {
      _log('Refusing to start: the configuration directory is empty');
      return Future<bool>.value(false);
    }

    return _command(
      'start',
      <Object?>[
        directory,
        profileName ?? '',
        controllerSocketPath ?? '',
        allowList,
        allowedApplications,
        disallowedApplications,
      ],
      description: 'start',
    );
  }

  /// Starts mihomo without establishing an Android VPN interface.
  ///
  /// This keeps the controller API available while the VPN switch is off.
  static Future<bool> startCore(
    String configDir, {
    String? profileName,
    String? controllerSocketPath,
  }) {
    if (!isSupported) return Future<bool>.value(false);

    final directory = configDir.trim();
    if (directory.isEmpty) {
      _log('Refusing to start the core: the configuration directory is empty');
      return Future<bool>.value(false);
    }

    return _command('startCore', <Object?>[
      directory,
      profileName ?? '',
      controllerSocketPath ?? '',
    ], description: 'start the core');
  }

  /// Starts mihomo as a plain proxy: inbound ports listen, no VPN interface.
  ///
  /// This is 「只开代理」: the core applies `config.yaml` so `mixed-port` (and the
  /// other inbound listeners) come up, while no TUN is established. Callers have
  /// to point their client at that port themselves. No VPN consent is involved.
  static Future<bool> startProxy(
    String configDir, {
    String? profileName,
    String? controllerSocketPath,
  }) {
    if (!isSupported) return Future<bool>.value(false);

    final directory = configDir.trim();
    if (directory.isEmpty) {
      _log('Refusing to start the proxy: the configuration directory is empty');
      return Future<bool>.value(false);
    }

    return _command('startProxy', <Object?>[
      directory,
      profileName ?? '',
      controllerSocketPath ?? '',
    ], description: 'start the proxy');
  }

  /// Restarts mihomo with the current configuration while preserving whether
  /// the VPN interface is active.
  static Future<bool> reloadConfig(
    String configDir, {
    String? profileName,
    String? controllerSocketPath,
  }) {
    if (!isSupported) return Future<bool>.value(false);

    final directory = configDir.trim();
    if (directory.isEmpty) {
      _log('Refusing to reload: the configuration directory is empty');
      return Future<bool>.value(false);
    }

    return _command('reloadConfig', <Object?>[
      directory,
      profileName ?? '',
      controllerSocketPath ?? '',
    ], description: 'reload the current configuration');
  }

  /// Updates the notification title and traffic socket of the running
  /// service.
  ///
  /// The core reads config.yaml from disk and owns the refresh schedule in Go,
  /// so neither the config nor the subscription is pushed here: the service
  /// only keeps what the foreground notification and the traffic monitor need.
  /// When it is not running the call is a no-op and the next [start] carries
  /// the profile instead.
  static Future<bool> updateProfile({
    required String profileName,
    String? controllerSocketPath,
  }) {
    if (!isSupported) return Future<bool>.value(false);

    return _command('updateProfile', <Object?>[
      profileName,
      controllerSocketPath ?? '',
    ], description: 'update the notification for $profileName');
  }

  /// Asks the VPN service to stop and release the TUN device it owns.
  ///
  /// The service performs cleanup asynchronously and stops itself when done.
  static Future<bool> close() {
    if (!isSupported) {
      _log('Not running on Android');
      return Future<bool>.value(false);
    }
    return _command('stop', const <Object?>[], description: 'stop');
  }

  /// Disables the VPN interface but leaves the mihomo core and its API running.
  static Future<bool> stopVpn() {
    if (!isSupported) return Future<bool>.value(false);
    return _command(
      'stopVpn',
      const <Object?>[],
      description: 'disable VPN and keep mihomo running',
    );
  }

  /// Runs one bridge command and turns its verdict into a `bool`.
  static Future<bool> _command(
    String command,
    List<Object?> arguments, {
    required String description,
  }) async {
    try {
      await _Bridge.call(command, arguments);
      _log('ClashVpnService accepted the "$description" request');
      return true;
    } on PlatformException catch (error, stackTrace) {
      _log(
        'ClashVpnService did not complete the "$description" request: '
        '${error.code}: ${error.message}',
        null,
        stackTrace,
      );
      return false;
    } catch (error, stackTrace) {
      _log('Failed to $description', error, stackTrace);
      return false;
    }
  }

  static void _log(String message, [Object? error, StackTrace? stackTrace]) {
    debugPrint('[clash_service_android] $message');
    if (error != null) {
      debugPrint('[clash_service_android]   cause: $error');
    }
    if (stackTrace != null) {
      debugPrint('[clash_service_android] $stackTrace');
    }
  }
}

// ---------------------------------------------------------------------------
// The background isolate that owns the JNI calls.
// ---------------------------------------------------------------------------

/// Serialises bridge commands onto one background isolate.
///
/// A blocking JNI call would stall the caller's event loop, and these calls
/// wait for the consent dialog and for the TUN to come up, so they run on an
/// isolate of their own. Commands are queued: two starts never overlap.
abstract final class _Bridge {
  static ReceivePort? _replies;
  static Future<SendPort>? _worker;
  static final Map<int, Completer<void>> _pending = <int, Completer<void>>{};
  static int _nextRequestId = 0;

  /// Sends one command and completes when the platform side is done with it.
  static Future<void> call(String command, List<Object?> arguments) {
    final completer = Completer<void>();
    final id = _nextRequestId++;
    _pending[id] = completer;

    _ensureWorker().then(
      (requests) {
        requests.send(<Object?>[id, command, arguments]);
      },
      onError: (Object error, StackTrace stackTrace) {
        _pending.remove(id);
        completer.completeError(error, stackTrace);
      },
    );
    return completer.future;
  }

  static Future<SendPort> _ensureWorker() {
    final existing = _worker;
    if (existing != null) return existing;
    return _worker = _spawnWorker();
  }

  static Future<SendPort> _spawnWorker() async {
    final ready = ReceivePort();
    final replies = ReceivePort();
    _replies = replies;
    replies.listen(_receive);

    try {
      await Isolate.spawn(
        _bridgeIsolate,
        <SendPort>[ready.sendPort, replies.sendPort],
        debugName: 'clash_service_android.bridge',
        onExit: replies.sendPort,
        onError: replies.sendPort,
      );
      final handshake = await ready.first;
      if (handshake is! SendPort) {
        throw StateError('the bridge isolate answered with $handshake');
      }
      return handshake;
    } catch (error, stackTrace) {
      _reset();
      _log('Could not start the Android bridge isolate', error, stackTrace);
      rethrow;
    } finally {
      ready.close();
    }
  }

  /// Answers one command, or notices that the isolate died.
  static void _receive(Object? message) {
    if (message is List && message.length == 3 && message[0] is int) {
      final completer = _pending.remove(message[0] as int);
      if (completer == null) return;
      final code = message[1] as String?;
      if (code == null) {
        completer.complete();
        return;
      }
      completer.completeError(
        PlatformException(code: code, message: message[2] as String?),
      );
      return;
    }

    // `onError` sends `[error, stackTrace]`, `onExit` sends nothing: either way
    // there is no worker left, so every command in flight fails here instead
    // of hanging, and the next call spawns a fresh isolate.
    _reset();
    final reason =
        'the Android bridge isolate stopped: ${message ?? 'no reason'}';
    _log(reason);
    final stuck = List<Completer<void>>.of(_pending.values);
    _pending.clear();
    for (final completer in stuck) {
      completer.completeError(StateError(reason));
    }
  }

  static void _reset() {
    _worker = null;
    _replies?.close();
    _replies = null;
  }

  static void _log(String message, [Object? error, StackTrace? stackTrace]) {
    debugPrint('[clash_service_android] $message');
    if (error != null) {
      debugPrint('[clash_service_android]   cause: $error');
    }
    if (stackTrace != null) {
      debugPrint('[clash_service_android] $stackTrace');
    }
  }
}

/// The bridge isolate: one inbox, one reply channel, no Flutter state.
void _bridgeIsolate(List<SendPort> ports) {
  final ready = ports[0];
  final replies = ports[1];
  final inbox = ReceivePort();
  ready.send(inbox.sendPort);

  // Resolved on the first command, on this isolate: the JNI link belongs to
  // the isolate that uses it.
  VpnApi? client;
  VpnApi platform() => client ??= VpnApi.createWithNativeInteropApi();

  inbox.listen((Object? message) async {
    final request = message as List<Object?>;
    final id = request[0] as int;
    final command = request[1] as String;
    final arguments = request[2] as List<Object?>;

    try {
      final api = platform();
      switch (command) {
        case 'start':
          await api.start(
            arguments[0] as String,
            arguments[1] as String,
            arguments[2] as String,
            arguments[3] as bool,
            arguments[4] as List<String>,
            arguments[5] as List<String>,
          );
        case 'startCore':
          await api.startCore(
            arguments[0] as String,
            arguments[1] as String,
            arguments[2] as String,
          );
        case 'startProxy':
          await api.startProxy(
            arguments[0] as String,
            arguments[1] as String,
            arguments[2] as String,
          );
        case 'reloadConfig':
          await api.reloadConfig(
            arguments[0] as String,
            arguments[1] as String,
            arguments[2] as String,
          );
        case 'updateProfile':
          await api.updateProfile(
            arguments[0] as String,
            arguments[1] as String,
          );
        case 'stop':
          await api.stop();
        case 'stopVpn':
          await api.stopVpn();
        default:
          throw ArgumentError.value(
            command,
            'command',
            'unknown bridge command',
          );
      }
      replies.send(<Object?>[id, null, null]);
    } on PlatformException catch (error) {
      replies.send(<Object?>[
        id,
        error.code,
        error.message ?? '${error.details}',
      ]);
    } catch (error, stackTrace) {
      _Bridge._log(
        'The Android bridge call "$command" failed',
        error,
        stackTrace,
      );
      replies.send(<Object?>[id, 'bridgeFailure', '$error']);
    }
  });
}
