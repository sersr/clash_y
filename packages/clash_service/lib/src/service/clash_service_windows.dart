import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import 'config.dart';

const windowService = 'clashy_service';

const _description = 'Clash VPN';

/// Installs the service (prompts for UAC elevation when not elevated, matching Linux pkexec).
///
/// Writes service config via `sc create/config`, matching install on other platforms:
/// - Runs as LocalSystem: it configures the Wintun adapter, routes, and DNS itself, with no
///   extra privileged helper
/// - Starts at boot (start= demand + DelayedAutostart, matching the original implementation)
/// - Restarts on failure 5 times, 5s apart, counted within 60s (matching systemd's
///   `Restart=on-failure` / `RestartSec=5` / `StartLimitBurst=5`)
///
/// Idempotent: returns whether the service currently exists; returns false if the user cancels UAC.
Future<bool> installService() async {
  final code = await _runElevated(_installScript());
  if (code == errorCancelled) return false;
  return _serviceExists();
}

/// Starts the service (installs it first if not installed).
///
/// When installed, take the fast path: no config rewrite, no elevation, just `sc start`. Installation already put the
/// current user's SID into the service DACL with start/stop permission (see [_serviceSddl]), so
/// reopening the app after a manual stop does not prompt for UAC and does not wait for the config script to rerun.
/// Only when the service does not exist (or an old install did not write permissions and `sc start` is denied) does it
/// elevate and run the full install script.
Future<bool> startService() async {
  if (_serviceExists()) {
    final state = _serviceState();
    final started = Process.runSync('sc', ['start', windowService]);
    // 0 = start issued; 1061 = in a state like STOP_PENDING that cannot accept control,
    // in both cases just wait for the service to reach RUNNING without re-running the config script elevated.
    if (started.exitCode == 0 ||
        started.exitCode == 1061 ||
        state == 2 ||
        state == 3 ||
        state == 4) {
      if (await _waitUntilRunning()) return true;
    }
  }

  final code = await _runElevated(
    '${_installScript()}sc start $windowService\n',
  );
  if (code == errorCancelled) return false;
  if (await _waitUntilRunning()) return true;

  final query = Process.runSync('sc', ['query', windowService]);
  final config = Process.runSync('sc', ['qc', windowService]);
  throw StateError(
    'Failed to start Windows clashyService: elevated script exit code '
    '$code; sc query exit code ${query.exitCode}; '
    '${query.stdout} ${query.stderr}; '
    'sc qc exit code ${config.exitCode}; ${config.stdout} ${config.stderr}',
  );
}

/// Stops the service (keeps it installed).
///
/// First runs `sc stop` unelevated (installation granted the current user stop permission), elevating only if denied.
/// Returns whether the service is stopped.
Future<bool> stopService() async {
  final state = _serviceState();
  if (state == null || state == 1) return true; // not installed / stopped

  final stop = Process.runSync('sc', ['stop', windowService]);
  final needsElevation =
      stop.exitCode != 0 && stop.exitCode != 1062; // 1062 = service not started
  if (needsElevation) {
    final code = await _runElevated('sc stop $windowService\n');
    if (code == errorCancelled) return false;
  }

  for (var i = 0; i < 50; i++) {
    final s = _serviceState();
    if (s == null || s == 1) return true; // service missing or stopped
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
  return _serviceState() == 1;
}

/// Uninstalls the service: stop + `sc delete`, one UAC prompt.
///
/// Returns whether the service no longer exists; returns false if the user cancels UAC.
Future<bool> uninstallService() async {
  if (!_serviceExists()) return true;
  const script =
      '''
sc stop $windowService >nul 2>&1
for /l %%i in (1,1,30) do (
  sc query $windowService >nul 2>&1 || goto :del
  sc query $windowService | findstr /c:"STOPPED" >nul && goto :del
  timeout /t 1 /nobreak >nul
)
:del
sc delete $windowService >nul 2>&1
reg delete "HKLM\\SYSTEM\\CurrentControlSet\\Services\\EventLog\\Application\\$windowService" /f >nul 2>&1
''';
  final code = await _runElevated(script);
  if (code == errorCancelled) return false;
  for (var i = 0; i < 10; i++) {
    // After sc delete the service may briefly be marked-for-deletion
    if (!_serviceExists()) return true;
    await Future<void>.delayed(const Duration(milliseconds: 500));
  }
  return !_serviceExists();
}

/// Whether the service is running (4=RUNNING, 2=START_PENDING). Querying needs no elevation.
bool isServiceRunning() {
  final s = _serviceState();
  return s == 4 || s == 2;
}

/// Whether the service is installed. Querying needs no elevation.
bool isServiceInstalled() => _serviceExists();

/// Install script (without start); see [installService] for behavior.
String _installScript() {
  final raw = p.join(
    p.dirname(Platform.resolvedExecutable),
    'data',
    'flutter_assets',
    clashServiceAssetPackagePath,
    'bin',
    clashWindowsServiceExecutableName,
  );
  if (!File(raw).existsSync()) {
    throw StateError('Bundled Windows clashyService is missing: $raw');
  }
  // When it contains spaces, binPath itself must be quoted, otherwise SCM splits it and startup fails.
  // `--allowed-sid` narrows the control pipe DACL to the user who installed the service: the service runs as
  // LocalSystem and must not let any local user drive it by default.
  final sid = _currentUserSid();
  final binPath = '"\\"$raw\\" --allowed-sid $sid"';

  // The service runs as LocalSystem and creates the Wintun adapter itself.
  // `sc sdset` adds the current user to the service DACL with start/stop/query permission only, no config-change
  // or delete permission, so later `sc start` from the app needs no elevation and shows no UAC.
  return 'sc ${_serviceExists() ? 'config' : 'create'} $windowService '
      'binPath= $binPath start= demand obj= "LocalSystem"\n'
      'sc description $windowService "$_description"\n'
      'sc failure $windowService reset= 60 '
      'actions= restart/5000/restart/5000/restart/5000/restart/5000/restart/5000\n'
      'reg add "HKLM\\SYSTEM\\CurrentControlSet\\Services\\$windowService" '
      '/v DelayedAutostart /t REG_DWORD /d 1 /f\n'
      'sc sdset $windowService "${_serviceSddl(sid)}"\n';
}

/// Security descriptor for the service object: keep default permissions and additionally grant [sid] start, stop,
/// status query, and read control (RP/WP/LC/RC).
///
/// Only these four permissions are added; config changes, deletion, and DACL writes remain restricted to SYSTEM/Administrators.
String _serviceSddl(String sid) =>
    'D:(A;;CCLCSWRPWPDTLOCRRC;;;SY)'
    '(A;;CCDCLCSWRPWPDTLOCRSDRCWDWO;;;BA)'
    '(A;;RPWPLCRC;;;$sid)'
    '(A;;CCLCSWLOCRRC;;;IU)'
    '(A;;CCLCSWLOCRRC;;;SU)';

/// Waits for SCM to switch the service to RUNNING. After `sc start` returns the service is usually still START_PENDING;
/// poll every 100ms and return on hit instead of always waiting a full 10 seconds.
Future<bool> _waitUntilRunning() async {
  for (var i = 0; i < 100; i++) {
    if (_serviceState() == 4) return true;
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  return isServiceRunning();
}

bool _serviceExists() {
  final r = Process.runSync('sc', ['query', windowService]);
  return r.exitCode == 0;
}

/// SID of the current logged-in user, used as the sole authorized principal for the service pipe.
///
/// Read the SID literal directly from `whoami /user` output: SIDs are locale-independent, more reliable than parsing
/// usernames/domains.
String _currentUserSid() {
  final r = Process.runSync('whoami', ['/user']);
  if (r.exitCode != 0) {
    throw StateError('Failed to read the current user SID: ${r.stderr}');
  }
  final match = RegExp(r'S-1-5-\d+(-\d+)+').firstMatch(r.stdout as String);
  if (match == null) {
    throw StateError('Failed to parse the current user SID: ${r.stdout}');
  }
  return match.group(0)!;
}

/// Reads the STATE number from `sc query` (numbers are locale-independent).
///
/// 1=STOPPED 2=START_PENDING 3=STOP_PENDING 4=RUNNING; returns null if the service does not exist.
int? _serviceState() {
  final r = Process.runSync('sc', ['query', windowService]);
  if (r.exitCode != 0) return null;
  final m = RegExp(r'STATE\s*:\s*(\d+)').firstMatch(r.stdout as String);
  return m == null ? null : int.parse(m.group(1)!);
}

// ==================== UAC elevation (ShellExecuteEx runas) ====================
//
// Matches Linux (pkexec) / macOS (osascript administrator): when not elevated,
// show the system UAC prompt and run the management script as administrator; user cancel returns
// [errorCancelled] (ERROR_CANCELLED).

/// ERROR_CANCELLED: the user cancelled the UAC prompt.
const errorCancelled = 1223;

final _kernel32 = DynamicLibrary.open('kernel32.dll');
final _shell32 = DynamicLibrary.open('shell32.dll');
final _advapi = DynamicLibrary.open('advapi32.dll');

bool? _elevatedCache;
bool _isElevated() => _elevatedCache ??= _queryElevated();

bool _queryElevated() {
  final getCurrentProcess = _kernel32
      .lookup<NativeFunction<Pointer<Void> Function()>>('GetCurrentProcess')
      .asFunction<Pointer<Void> Function()>();
  final openProcessToken = _advapi
      .lookup<
        NativeFunction<
          Int32 Function(Pointer<Void>, Uint32, Pointer<Pointer<Void>>)
        >
      >('OpenProcessToken')
      .asFunction<int Function(Pointer<Void>, int, Pointer<Pointer<Void>>)>();
  final getTokenInformation = _advapi
      .lookup<
        NativeFunction<
          Int32 Function(
            Pointer<Void>,
            Int32,
            Pointer<Void>,
            Uint32,
            Pointer<Uint32>,
          )
        >
      >('GetTokenInformation')
      .asFunction<
        int Function(Pointer<Void>, int, Pointer<Void>, int, Pointer<Uint32>)
      >();
  final closeHandle = _kernel32
      .lookup<NativeFunction<Int32 Function(Pointer<Void>)>>('CloseHandle')
      .asFunction<int Function(Pointer<Void>)>();

  final token = calloc<Pointer<Void>>();
  try {
    // TOKEN_QUERY
    if (openProcessToken(getCurrentProcess(), 0x0008, token) == 0) {
      return false;
    }
    try {
      final elevation = calloc<Uint32>();
      try {
        // TokenElevation
        final ok = getTokenInformation(
          token.value,
          20,
          elevation.cast(),
          4,
          nullptr,
        );
        return ok != 0 && elevation.value != 0;
      } finally {
        calloc.free(elevation);
      }
    } finally {
      closeHandle(token.value);
    }
  } finally {
    calloc.free(token);
  }
}

/// Runs a bat script as administrator: `cmd /c` directly when elevated, otherwise UAC (runas).
///
/// Returns the exit code; returns [errorCancelled] if the user cancels UAC.
Future<int> _runElevated(String script) async {
  final bat = File(
    '${Directory.systemTemp.path}${Platform.pathSeparator}'
    'clashy_svc_${pid}_${DateTime.now().millisecondsSinceEpoch}.bat',
  );
  await bat.writeAsString(script);
  try {
    if (_isElevated()) {
      return await Isolate.run(
        () => _shellExecuteRunas(bat.path, elevated: true),
      );
    }
    return await Isolate.run(() => _shellExecuteRunas(bat.path));
  } finally {
    try {
      await bat.delete();
    } catch (_) {}
  }
}

/// Starts `cmd /c <bat>` via ShellExecuteExW(runas) and waits for the exit code.
///
/// Blocking call; run it in a worker isolate so UAC interaction does not block the UI isolate.
int _shellExecuteRunas(String batPath, {bool elevated = false}) {
  final shellExecuteEx = _shell32
      .lookup<NativeFunction<Int32 Function(Pointer<_ShellExecuteInfo>)>>(
        'ShellExecuteExW',
      )
      .asFunction<int Function(Pointer<_ShellExecuteInfo>)>();
  final getLastError = _kernel32
      .lookup<NativeFunction<Uint32 Function()>>('GetLastError')
      .asFunction<int Function()>();
  final waitForSingleObject = _kernel32
      .lookup<NativeFunction<Uint32 Function(Pointer<Void>, Uint32)>>(
        'WaitForSingleObject',
      )
      .asFunction<int Function(Pointer<Void>, int)>();
  final getExitCodeProcess = _kernel32
      .lookup<NativeFunction<Int32 Function(Pointer<Void>, Pointer<Uint32>)>>(
        'GetExitCodeProcess',
      )
      .asFunction<int Function(Pointer<Void>, Pointer<Uint32>)>();
  final closeHandle = _kernel32
      .lookup<NativeFunction<Int32 Function(Pointer<Void>)>>('CloseHandle')
      .asFunction<int Function(Pointer<Void>)>();

  final info = calloc<_ShellExecuteInfo>();
  final verb = elevated ? nullptr : 'runas'.toNativeUtf16();
  final file = 'cmd.exe'.toNativeUtf16();
  final params = '/c "${batPath.replaceAll('/', '\\')}"'.toNativeUtf16();
  try {
    info.ref.cbSize = sizeOf<_ShellExecuteInfo>();
    // SEE_MASK_NOCLOSEPROCESS: get the child process handle to wait for the exit code
    info.ref.fMask = 0x00000040;
    info.ref.lpVerb = verb;
    info.ref.lpFile = file;
    info.ref.lpParameters = params;
    // SW_HIDE: run the service management script silently without a cmd window.
    info.ref.nShow = 0;

    if (shellExecuteEx(info) == 0) {
      final err = getLastError();
      // ERROR_CANCELLED: the user clicked No in the UAC prompt
      return err == errorCancelled ? errorCancelled : (err == 0 ? 1 : err);
    }

    final hProcess = info.ref.hProcess;
    if (hProcess.address == 0) return 0;
    try {
      // INFINITE
      waitForSingleObject(hProcess, 0xFFFFFFFF);
      final code = calloc<Uint32>();
      try {
        if (getExitCodeProcess(hProcess, code) != 0) return code.value;
        return 1;
      } finally {
        calloc.free(code);
      }
    } finally {
      closeHandle(hProcess);
    }
  } finally {
    if (verb != nullptr) calloc.free(verb);
    calloc.free(file);
    calloc.free(params);
    calloc.free(info);
  }
}

final class _ShellExecuteInfo extends Struct {
  @Uint32()
  external int cbSize;
  @Uint32()
  external int fMask;
  external Pointer<Void> hwnd;
  external Pointer<Utf16> lpVerb;
  external Pointer<Utf16> lpFile;
  external Pointer<Utf16> lpParameters;
  external Pointer<Utf16> lpDirectory;
  @Int32()
  external int nShow;
  external Pointer<Void> hInstApp;
  external Pointer<Void> lpIDList;
  external Pointer<Utf16> lpClass;
  external Pointer<Void> hkeyClass;
  @Uint32()
  external int dwHotKey;
  external Pointer<Void> hIcon;
  external Pointer<Void> hProcess;
}
