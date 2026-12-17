import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'config.dart';

/// Path to the systemd unit file.
const systemdUnitPath = '/etc/systemd/system/clashy-service.service';

/// Path to the clashyService executable.
///
/// The app process starts the background service from the Flutter data asset directory; when running clashyService directly
/// (e.g. during development/debugging), reuse the current executable.
String get clashServiceExecutablePath {
  final executable = Platform.resolvedExecutable;
  if (p.basename(executable) == clashServiceExecutableName) {
    return executable;
  }
  return p.join(
    p.dirname(executable),
    'data',
    'flutter_assets',
    clashServiceAssetPackagePath,
    'bin',
    clashServiceExecutableName,
  );
}

/// Whether the systemd unit is installed. Querying needs no root.
Future<bool> isSystemdServiceInstalled() => File(systemdUnitPath).exists();

/// Installs or restarts the systemd service (write unit + enable + start/restart).
///
/// Enable at boot: Linux has no tray process, and without enable the app would need a
/// polkit password to start the service on every launch; the unit also has no `Restart=always`, so after a manual stop
/// it is not started again.
///
/// When the current process is not root, elevate via pkexec's polkit password prompt:
/// write unit file -> daemon-reload -> enable -> start, all in one authorization.
///
/// Returns the exit code; 0 means success.
Future<int> installSystemdService({bool forceRestart = false}) async {
  final exePath = clashServiceExecutablePath;
  if (!File(exePath).existsSync()) {
    throw StateError('Bundled Linux clashyService is missing: $exePath');
  }
  // systemd ExecStart paths containing spaces need quotes
  final exec = exePath.contains(' ') ? '"$exePath"' : exePath;
  // The service runs as root; its control surface only admits the desktop user who installed it (see --allowed-uid).
  final uid = await _currentUid();

  final script =
      '''
set -e
mkdir -p /etc/systemd/system
cat > $systemdUnitPath <<'EOF'
[Unit]
Description=Clash VPN
After=network-online.target nftables.service iptables.service
StartLimitIntervalSec=60
StartLimitBurst=5

[Service]
Type=simple
ExecStart=$exec --allowed-uid $uid
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable clashy-service.service
systemctl ${forceRestart ? 'restart' : 'start'} clashy-service.service
''';

  return _runAsRoot(script);
}

/// uid of the desktop user running the installer, passed to `--allowed-uid`.
///
/// If the app itself was started via `sudo`/`pkexec` (uid 0), fall back to the original user recorded in the session,
/// otherwise the device's only desktop user would be unable to connect to the service.
Future<int> _currentUid() async {
  final result = await Process.run('id', ['-u']);
  if (result.exitCode != 0) {
    throw StateError('Unable to get current user uid: ${result.stderr}');
  }
  final uid = (result.stdout as String).trim();
  if (!RegExp(r'^\d+$').hasMatch(uid)) {
    throw FormatException('Unexpected user ID: $uid');
  }
  var value = int.parse(uid);
  if (value == 0) {
    for (final name in const ['SUDO_UID', 'PKEXEC_UID', 'DOAS_UID']) {
      final candidate = int.tryParse(Platform.environment[name] ?? '');
      if (candidate != null && candidate > 0) {
        value = candidate;
        break;
      }
    }
  }
  return value;
}

/// Stops the systemd service (keeps the unit file, so it still starts at next boot).
///
/// Returns directly without a password prompt when the service is not running.
Future<int> stopSystemdService() async {
  if (!await isSystemdServiceRunning()) return 0;
  return _runAsRoot('systemctl stop clashy-service.service');
}

/// Uninstalls the systemd service (disable + remove unit file).
///
/// Returns directly without a password prompt when the unit file does not exist.
Future<int> uninstallSystemdService() async {
  if (!await File(systemdUnitPath).exists()) {
    return 0;
  }

  final script =
      '''
set -eu
systemctl disable --now clashy-service.service 2>/dev/null || true
rm -f $systemdUnitPath
systemctl daemon-reload
''';

  return _runAsRoot(script);
}

/// Whether the service is active (querying needs no root).
Future<bool> isSystemdServiceRunning() async {
  final r = await Process.run('systemctl', [
    'is-active',
    '--quiet',
    'clashy-service.service',
  ]);
  return r.exitCode == 0;
}

/// Runs a script as root.
///
/// Base64-encodes it and runs via pkexec to avoid quoting/newline escaping issues.
/// pkexec exits with code 126 when the user cancels authorization.
Future<int> _runAsRoot(String script) async {
  final b64 = base64.encode(utf8.encode(script));
  final result = await Process.run('pkexec', [
    'sh',
    '-c',
    "echo '$b64' | base64 -d | sh",
  ]);
  final err = (result.stderr as String).trim();
  if (result.exitCode != 0 && err.isNotEmpty) {
    print(err);
  }
  return result.exitCode;
}
