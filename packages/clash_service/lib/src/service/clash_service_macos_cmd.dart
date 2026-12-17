import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'config.dart';

/// macOS service installation/control.
///
/// The daemon runs in the system domain (`/Library/LaunchDaemons`, root) and creates and configures
/// utun itself with no separate TUN helper; the menu bar tray is a
/// `/Library/LaunchAgents` agent in the user GUI session, launched by launchd for each logged-in user — a system-domain
/// daemon has no WindowServer connection and cannot draw the menu bar.
abstract final class MacOSServiceProcess {
  static const _serviceLabel = 'com.aote.clashy.service';
  static const _trayLabel = 'com.aote.clashy.tray';

  static const _daemonPlistPath =
      '/Library/LaunchDaemons/com.aote.clashy.service.plist';

  /// The tray agent lives in the current user's `~/Library/LaunchAgents`: it only runs in the login session,
  /// and moving the app should not require administrator authorization.
  static String get _trayPlistPath => p.join(
    Platform.environment['HOME'] ?? '',
    'Library/LaunchAgents',
    '$_trayLabel.plist',
  );

  /// Early versions installed the tray agent in root-owned `/Library/LaunchAgents`; the same label
  /// in both places would be loaded twice, so it is removed on upgrade.
  static const _legacyTrayPlistPath =
      '/Library/LaunchAgents/com.aote.clashy.tray.plist';

  /// The service binary is a root-owned copy; do not execute files inside the app bundle directly, lest a user
  /// replacing bundle contents gain root privileges.
  ///
  /// Do not place it in `/Library/PrivilegedHelperTools`: executables there are evaluated by
  /// AppleSystemPolicy, and ad-hoc-signed development builds are rejected outright
  /// (`ASP: Security policy would not allow process`), causing launchd to relaunch every 10 seconds
  /// only to fail immediately; the app always sees 'not running' and reinstalls with elevation on every launch,
  /// prompting for a password every time. Clashy's own root-owned directory is likewise writable only by root.
  static const _installedServicePath =
      '/Library/Application Support/Clashy/bin/clashyService';

  /// Early versions installed the service copy here; clean it up during installation, otherwise launchd would keep
  /// launching it as a separate executable after upgrading.
  static const _legacyInstalledServicePath =
      '/Library/PrivilegedHelperTools/com.aote.clashy.service';

  static const _serviceRelativePath =
      'Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/'
      'packages/clash_service/bin/clashyService';

  static String get _bundlePath {
    final executable = Platform.resolvedExecutable;
    final marker = executable.indexOf('/Contents/MacOS/');
    if (marker < 0) {
      throw StateError('Unable to resolve App bundle path: $executable');
    }
    return executable.substring(0, marker);
  }

  static String get _servicePath => p.join(_bundlePath, _serviceRelativePath);

  static String get _trayPath =>
      p.join(p.dirname(_servicePath), clashTrayExecutableName);

  static Future<bool> isInstalled() async {
    try {
      await _validateBundleAssets();
    } on FileSystemException {
      return false;
    } on StateError {
      return false;
    }
    return File(_daemonPlistPath).existsSync() &&
        File(_installedServicePath).existsSync();
  }

  /// Whether the tray process is running (judged by launchd job state).
  static Future<bool> _isTrayRunning(int uid) async {
    final status = await _launchctlPrint('gui/$uid/$_trayLabel');
    return status != null && RegExp(r'\bstate = running\b').hasMatch(status);
  }

  /// Ensures the tray is running: bootstrap if the job is not loaded, kickstart if loaded but not running.
  ///
  /// Every time the app opens the tray must be running — even if the user quit it manually last time.
  static Future<void> _ensureTrayRunning(int uid, String plist) async {
    final domainPath = 'gui/$uid/$_trayLabel';
    if (await _launchctlPrint(domainPath) == null) {
      await _installTrayAgent(uid: uid, plist: plist);
      return;
    }
    if (await _isTrayRunning(uid)) return;
    await Process.run('/bin/launchctl', ['kickstart', domainPath]);
  }

  static Future<bool> isRunning() async {
    final status = await _launchctlPrint('system/$_serviceLabel');
    return status != null && RegExp(r'\bstate = running\b').hasMatch(status);
  }

  static Future<bool> hasOtherVpnConnection({
    bool checkTunnelRoutes = true,
  }) async {
    final connections = await Process.run('/usr/sbin/scutil', ['--nc', 'list']);
    if (connections.exitCode != 0) {
      throw ProcessException(
        '/usr/sbin/scutil',
        const ['--nc', 'list'],
        '${connections.stderr}',
        connections.exitCode,
      );
    }
    if (RegExp(
      r'\(\s*Connected\s*\)',
      caseSensitive: false,
    ).hasMatch(connections.stdout as String)) {
      return true;
    }
    if (!checkTunnelRoutes) return false;

    final routes = await Process.run('/usr/sbin/netstat', [
      '-rn',
      '-f',
      'inet',
    ]);
    if (routes.exitCode != 0) {
      throw ProcessException(
        '/usr/sbin/netstat',
        const ['-rn', '-f', 'inet'],
        '${routes.stderr}',
        routes.exitCode,
      );
    }

    return (routes.stdout as String).split('\n').any((line) {
      final fields = line.trim().split(RegExp(r'\s+'));
      return fields.length >= 4 &&
          fields.any((field) => RegExp(r'^utun\d+$').hasMatch(field));
    });
  }

  static Future<void> install({
    required String clashSocketPath,
    bool forceRestart = false,
  }) async {
    await _validateBundleAssets();
    final uid = await _currentUid();
    final expectedDaemon = _daemonPlist(clashSocketPath, uid);
    final expectedTray = _trayPlist(clashSocketPath);
    final bundledHash = await _sha256(_servicePath);
    final legacyTrayPresent = File(_legacyTrayPlistPath).existsSync();
    final plistChanged =
        await _readFileIfExists(_daemonPlistPath) != expectedDaemon;
    final daemonLoaded = await _launchctlPrint('system/$_serviceLabel') != null;

    // Binary content no longer affects the decision: reinstalling requires bootout + bootstrap, which cuts off a running
    // proxy (the daemon's proxy state is not persisted). During development, changing the service without bumping its version
    // would restart the daemon and drop the proxy on every app launch. Upgrades rely on the version number:
    // updateDesktopServiceIfOutdated reinstalls with forceRestart when it finds an older service version.
    final reinstallDaemon =
        forceRestart || plistChanged || bundledHash == null || !daemonLoaded;
    final reinstallTray =
        forceRestart ||
        legacyTrayPresent ||
        await _readFileIfExists(_trayPlistPath) != expectedTray;

    // The tray belongs to the current user, so writing its own agent needs no root; the daemon copy and
    // `/Library/LaunchDaemons` do. So moving the app (Debug / Release /
    // a relocated .app) only rewrites the user plist and should not prompt for an admin password.
    if (reinstallDaemon) {
      try {
        await _runElevated(
          _daemonInstallScript(
            uid: uid,
            daemonPlist: expectedDaemon,
            reloadJob: plistChanged || !daemonLoaded,
          ),
        );
      } on ProcessException {
        // Another instance may have registered it already: as long as the job exists, installation did not fail.
        if (await _launchctlPrint('system/$_serviceLabel') == null) rethrow;
      }
    } else {
      // At boot launchd may still be starting the service; give it a short grace period before judging.
      await _waitForServiceSocket(const Duration(seconds: 3));
      if (!await isRunning() && !await _isServiceSocketReady()) {
        // The job is loaded but the process is not running (crashed / stopped manually). Without KeepAlive
        // launchd will not restart it, so do a kickstart here; the system domain needs root.
        await _runElevated('''
set -eu
/bin/launchctl kickstart -k system/$_serviceLabel
''');
        await _waitUntilRunning();
      } else if (legacyTrayPresent) {
        // Only remove the legacy tray agent left in the root directory; do not restart the running daemon.
        await _runElevated(_legacyTrayCleanupScript(uid));
      }
    }
    if (reinstallDaemon || reinstallTray) {
      await _installTrayAgent(uid: uid, plist: expectedTray);
    } else {
      // Opening the app requires the tray: even if the user quit it manually last time, start it again here.
      await _ensureTrayRunning(uid, expectedTray);
    }

    if (reinstallDaemon) {
      await _waitUntilRunning();
    } else {
      await _waitForServiceSocket(const Duration(seconds: 5));
    }
  }

  /// Old versions installed the tray agent here; the same label in both places would be loaded twice.
  static String _legacyTrayCleanupScript(int uid) =>
      '''
set -eu
/bin/launchctl bootout gui/$uid/$_trayLabel >/dev/null 2>&1 || true
/bin/rm -f ${_shellQuote(_legacyTrayPlistPath)}
''';

  /// The tray agent lives in the current user's `~/Library/LaunchAgents`: the menu bar process already runs in
  /// the user session, so there is no reason to occupy root-owned `/Library/LaunchAgents`.
  static Future<void> _installTrayAgent({
    required int uid,
    required String plist,
  }) async {
    final file = File(_trayPlistPath);
    if (!await file.parent.exists()) {
      await file.parent.create(recursive: true);
    }
    if (await _readFileIfExists(_trayPlistPath) != plist) {
      await file.writeAsString(plist);
    }
    final domainPath = 'gui/$uid/$_trayLabel';
    await Process.run('/bin/launchctl', ['bootout', domainPath]);
    await _waitUntilUnloaded(domainPath);
    await _bootstrap('gui/$uid', _trayPlistPath);
    // bootstrap only loads the job; kickstart once more here so the tray appears right after installation.
    await Process.run('/bin/launchctl', ['kickstart', 'gui/$uid/$_trayLabel']);
  }

  /// Daemon install script: install the root-owned service copy and write the daemon plist.
  ///
  /// Only when the plist content changed (or the job is not loaded at all) do we run `bootout` + `bootstrap`:
  /// `bootout` is asynchronous; bootstrapping the same label before the job disappears from the `system` domain
  /// makes launchd return `Bootstrap failed: 5: Input/output error`. So either wait until it is really gone,
  /// or just replace the binary and restart with `kickstart -k` to avoid the race.
  static String _daemonInstallScript({
    required int uid,
    required String daemonPlist,
    required bool reloadJob,
  }) {
    const daemonPlistTemp = '/tmp/clashy-service.plist';
    final binDir = p.dirname(_installedServicePath);
    final applyJob = reloadJob
        ? '''
/bin/launchctl bootout system/$_serviceLabel >/dev/null 2>&1 || true
i=0
while /bin/launchctl print system/$_serviceLabel >/dev/null 2>&1; do
  i=\$((i + 1))
  [ "\$i" -lt 300 ] || break
  /bin/sleep 0.1
done
/bin/launchctl enable system/$_serviceLabel
n=0
until /bin/launchctl bootstrap system ${_shellQuote(_daemonPlistPath)}; do
  n=\$((n + 1))
  if [ "\$n" -ge 6 ]; then
    # Another app instance may have just registered it; already loaded counts as success.
    /bin/launchctl print system/$_serviceLabel >/dev/null 2>&1 && exit 0
    exit 1
  fi
  /bin/sleep 0.5
done
/bin/launchctl kickstart -k system/$_serviceLabel
'''
        : '''
/bin/launchctl kickstart -k system/$_serviceLabel
''';
    return '''
set -eu
/bin/mkdir -p ${_shellQuote(binDir)}
/usr/sbin/chown root:wheel ${_shellQuote(binDir)}
/bin/chmod 755 ${_shellQuote(binDir)}
/usr/bin/install -o root -g wheel -m 755 ${_shellQuote(_servicePath)} ${_shellQuote(_installedServicePath)}
/bin/mkdir -p /Library/LaunchDaemons
printf '%s' ${_shellQuote(daemonPlist)} > ${_shellQuote(daemonPlistTemp)}
/usr/sbin/chown root:wheel ${_shellQuote(daemonPlistTemp)}
/bin/chmod 644 ${_shellQuote(daemonPlistTemp)}
/bin/mv -f ${_shellQuote(daemonPlistTemp)} ${_shellQuote(_daemonPlistPath)}
/bin/rm -f ${_shellQuote(_legacyInstalledServicePath)}
/bin/launchctl bootout gui/$uid/$_trayLabel >/dev/null 2>&1 || true
/bin/rm -f ${_shellQuote(_legacyTrayPlistPath)}
$applyJob''';
  }

  /// The daemon runs as root and only admits the desktop user who installed it (plus root) to its control surface:
  /// `--allowed-uid` makes the service verify the client uid via peer credentials on accept.
  static String _daemonPlist(String clashSocketPath, int uid) =>
      '''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <!-- The daemon starts once at boot via launchd (RunAtLoad).
       No KeepAlive: after a manual stop launchd will not restart it.
       Kickstarting a system-domain job needs root, so the app cannot rely on starting the service
       after boot without a password. -->
  <key>Label</key>
  <string>$_serviceLabel</string>
  <key>ProgramArguments</key>
  <array>
    <string>${_xmlEscape(_installedServicePath)}</string>
    <string>--service-socket</string>
    <string>${_xmlEscape(clashSocket)}</string>
    <string>--clash-socket</string>
    <string>${_xmlEscape(clashSocketPath)}</string>
    <string>--allowed-uid</string>
    <string>$uid</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
</dict>
</plist>
''';

  static String _trayPlist(String clashSocketPath) =>
      '''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$_trayLabel</string>
  <key>ProgramArguments</key>
  <array>
    <string>${_xmlEscape(_trayPath)}</string>
    <string>--app</string>
    <string>${_xmlEscape(_bundlePath)}</string>
    <string>--service-socket</string>
    <string>${_xmlEscape(clashSocket)}</string>
    <string>--clash-socket</string>
    <string>${_xmlEscape(clashSocketPath)}</string>
  </array>
  <key>WorkingDirectory</key>
  <string>${_xmlEscape(_bundlePath)}</string>
  <key>LimitLoadToSessionType</key>
  <string>Aqua</string>
  <!-- Starts the tray on login/reboot; no KeepAlive, so after the user quits manually
       launchd will not restart it (stays exited for the rest of the session). -->
  <key>RunAtLoad</key>
  <true/>
</dict>
</plist>
''';

  static Future<void> stop() async {
    if (!await isRunning()) return;
    await _runElevated('''
set -eu
/bin/launchctl bootout system/$_serviceLabel >/dev/null 2>&1 || true
''');
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (DateTime.now().isBefore(deadline)) {
      if (!await isRunning() && !await _isServiceSocketReady()) return;
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    throw StateError('macOS clashyService did not stop after launchd bootout.');
  }

  static Future<void> uninstall() async {
    await _removeTrayAgent();
    final uid = await _currentUid();
    await _runElevated('''
set -eu
/bin/launchctl bootout system/$_serviceLabel >/dev/null 2>&1 || true
/bin/launchctl disable system/$_serviceLabel >/dev/null 2>&1 || true
/bin/launchctl bootout gui/$uid/$_trayLabel >/dev/null 2>&1 || true
/bin/launchctl disable gui/$uid/$_trayLabel >/dev/null 2>&1 || true
/bin/rm -f ${_shellQuote(_daemonPlistPath)} ${_shellQuote(_installedServicePath)} ${_shellQuote(_legacyInstalledServicePath)} ${_shellQuote(_legacyTrayPlistPath)}
''');
  }

  /// On uninstall, remove the user's own tray agent first: this needs no root, and the root script cannot delete
  /// files in the user's home, avoiding a half-uninstalled state.
  static Future<void> _removeTrayAgent() async {
    final uid = await _currentUid();
    await Process.run('/bin/launchctl', ['bootout', 'gui/$uid/$_trayLabel']);
    await _waitUntilUnloaded('gui/$uid/$_trayLabel');
    final file = File(_trayPlistPath);
    if (await file.exists()) await file.delete();
  }

  static Future<int> _currentUid() async {
    final result = await Process.run('/usr/bin/id', ['-u']);
    if (result.exitCode != 0) {
      throw ProcessException(
        '/usr/bin/id',
        const ['-u'],
        '${result.stderr}',
        result.exitCode,
      );
    }
    final uid = (result.stdout as String).trim();
    if (!RegExp(r'^[1-9]\d*$').hasMatch(uid)) {
      throw FormatException('Unexpected user ID for LaunchAgent: $uid');
    }
    return int.parse(uid);
  }

  static Future<String?> _launchctlPrint(String domain) async {
    final result = await Process.run('/bin/launchctl', ['print', domain]);
    if (result.exitCode != 0) return null;
    return result.stdout as String;
  }

  /// `bootout` is asynchronous: bootstrapping the same label before the job disappears from the target domain
  /// makes launchd return `Bootstrap failed: 5: Input/output error`. So first wait until it is really
  /// unloaded, and keep a few retries for registration itself.
  static Future<void> _bootstrap(String domain, String plistPath) async {
    const attempts = 6;
    for (var attempt = 1; attempt <= attempts; attempt++) {
      final result = await Process.run('/bin/launchctl', [
        'bootstrap',
        domain,
        plistPath,
      ]);
      if (result.exitCode == 0) return;
      if (attempt == attempts) {
        throw ProcessException(
          '/bin/launchctl',
          ['bootstrap', domain, plistPath],
          '${result.stderr}',
          result.exitCode,
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
  }

  static Future<void> _waitUntilUnloaded(String domainPath) async {
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while (DateTime.now().isBefore(deadline)) {
      if (await _launchctlPrint(domainPath) == null) return;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  /// Runs the script with osascript administrator authorization, matching elevation entry points on other platforms.
  static Future<void> _runElevated(String script) async {
    final encoded = base64Encode(utf8.encode(script));
    final command = "printf '%s' '$encoded' | /usr/bin/base64 -D | /bin/sh";
    final appleScript =
        'do shell script "${command.replaceAll(r'\', r'\\').replaceAll('"', r'\"')}" '
        'with administrator privileges';
    final result = await Process.run('/usr/bin/osascript', ['-e', appleScript]);
    if (result.exitCode != 0) {
      throw ProcessException(
        '/usr/bin/osascript',
        const ['-e', '<installer script>'],
        '${result.stderr}',
        result.exitCode,
      );
    }
  }

  static String _shellQuote(String value) =>
      "'${value.replaceAll("'", "'\"'\"'")}'";

  static Future<String?> _readFileIfExists(String path) async {
    final file = File(path);
    if (!await file.exists()) return null;
    return file.readAsString();
  }

  static Future<String?> _sha256(String path) async {
    if (!File(path).existsSync()) return null;
    final result = await Process.run('/usr/bin/shasum', ['-a', '256', path]);
    if (result.exitCode != 0) {
      throw ProcessException(
        '/usr/bin/shasum',
        ['-a', '256', path],
        '${result.stderr}',
        result.exitCode,
      );
    }
    return (result.stdout as String).split(' ').first;
  }

  static String _xmlEscape(String value) => value
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&apos;');

  static Future<void> _waitUntilRunning() async {
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    while (DateTime.now().isBefore(deadline)) {
      if (await isRunning() && await _isServiceSocketReady()) return;
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    throw StateError('macOS clashyService did not become ready.');
  }

  /// When installed, wait quietly for a while: give launchd time to start the process; if not,
  /// let subsequent connection errors report failure instead of turning 'service not up' into an elevation prompt.
  static Future<void> _waitForServiceSocket(Duration timeout) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      if (await _isServiceSocketReady()) return;
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
  }

  static Future<bool> _isServiceSocketReady() async {
    Socket? socket;
    try {
      socket = await Socket.connect(
        InternetAddress(clashSocket, type: InternetAddressType.unix),
        0,
        timeout: const Duration(milliseconds: 500),
      );
      return true;
    } on SocketException {
      return false;
    } on TimeoutException {
      return false;
    } finally {
      socket?.destroy();
    }
  }

  static Future<void> _validateBundleAssets() async {
    final bundlePath = p.normalize(p.absolute(_bundlePath));
    if (!p.basename(bundlePath).endsWith('.app')) {
      throw StateError('macOS service requires an app bundle');
    }

    final assets = [_servicePath, _trayPath];
    final checkedPaths = <String>{};
    for (final assetPath in assets) {
      final path = p.normalize(p.absolute(assetPath));
      if (!p.isWithin(bundlePath, path)) {
        throw StateError(
          'macOS service asset is outside the app bundle: $path',
        );
      }

      for (final current in _pathComponents(path)) {
        final type = await FileSystemEntity.type(current, followLinks: false);
        if (type == FileSystemEntityType.link ||
            type == FileSystemEntityType.notFound) {
          throw StateError(
            'macOS service path is missing or contains a symlink: $current',
          );
        }
        checkedPaths.add(current);
      }

      if (await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.file) {
        throw StateError('macOS service asset is missing: $path');
      }
    }

    final modes = await _readModes(checkedPaths.toList());
    for (final assetPath in assets) {
      final path = p.normalize(p.absolute(assetPath));
      for (final current in _pathComponents(path)) {
        final mode = modes[current];
        if (mode == null) {
          throw StateError('Missing permissions for service path: $current');
        }
        final insideBundle =
            current == bundlePath || p.isWithin(bundlePath, current);
        if (insideBundle && (mode & 0x12) != 0) {
          throw StateError(
            'macOS service path must not be writable by other users: $current',
          );
        }
        if (current == path && (mode & 0x40) == 0) {
          throw StateError('macOS service executable is not executable: $path');
        }
      }
    }
  }

  static List<String> _pathComponents(String path) {
    var current = '/';
    return p.relative(path, from: '/').split('/').map((component) {
      current = p.join(current, component);
      return current;
    }).toList();
  }

  static Future<Map<String, int>> _readModes(List<String> paths) async {
    final arguments = ['-f', '%Lp', ...paths];
    final result = await Process.run('/usr/bin/stat', arguments);
    if (result.exitCode != 0) {
      throw ProcessException(
        '/usr/bin/stat',
        arguments,
        '${result.stderr}',
        result.exitCode,
      );
    }
    final permissions = (result.stdout as String).trim().split('\n');
    if (permissions.length != paths.length) {
      throw FormatException(
        'Unexpected stat output for ${paths.length} paths: ${result.stdout}',
      );
    }
    return {
      for (var index = 0; index < paths.length; index++)
        paths[index]: _parseMode(paths[index], permissions[index]),
    };
  }

  static int _parseMode(String path, String permissions) {
    if (!RegExp(r'^[0-7]{3,4}$').hasMatch(permissions)) {
      throw FormatException('Unexpected stat output for $path: $permissions');
    }
    return int.parse(permissions, radix: 8);
  }
}
