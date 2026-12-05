import 'package:pigeon/pigeon.dart';

/// Commands the app sends to `ClashVpnService`.
///
/// Generated as native interop: Dart calls the Kotlin implementation straight
/// through JNI, so no `MethodChannel` is involved and the calls run on the
/// calling isolate's thread. Every method blocks until the command is done and
/// throws a `PlatformException` carrying the reason when it was refused.
@ConfigurePigeon(
  PigeonOptions(
    // The application that consumes this plugin: jnigen resolves the compiled
    // Kotlin classes it needs from that build.
    appDirectory: '../..',
    dartOut: 'lib/src/vpn_api.g.dart',
    dartOptions: DartOptions(),
    kotlinOut: 'android/src/main/kotlin/io/aote/vpnService/VpnApi.g.kt',
    kotlinOptions: KotlinOptions(
      package: 'io.aote.vpnService',
      useJni: true,
    ),
  ),
)
@HostApi()
abstract class VpnApi {
  /// Starts mihomo behind an Android VPN interface.
  ///
  /// Shows the system VPN consent dialog when the user has not granted it yet.
  void start(
    String configDir,
    String profileName,
    String controllerSocket,
    bool allowList,
    List<String> allowedApplications,
    List<String> disallowedApplications,
  );

  /// Starts mihomo without establishing an Android VPN interface.
  ///
  /// This keeps the controller API available while the VPN switch is off; no
  /// VPN consent is involved.
  void startCore(
    String configDir,
    String profileName,
    String controllerSocket,
  );

  /// Starts mihomo as a plain proxy: inbound ports listen, no VPN interface.
  ///
  /// This is the "proxy on, VPN off" switch for devices where the client can be
  /// pointed at mixed-port itself. No VPN consent is involved.
  void startProxy(
    String configDir,
    String profileName,
    String controllerSocket,
  );

  /// Restarts mihomo with the current configuration while preserving whether
  /// the VPN interface is active.
  void reloadConfig(
    String configDir,
    String profileName,
    String controllerSocket,
  );

  /// Updates the notification title and traffic socket of the running service.
  void updateProfile(
    String profileName,
    String controllerSocket,
  );

  /// Stops the service, the TUN device and mihomo.
  void stop();

  /// Disables the VPN interface but leaves the mihomo core and its API running.
  void stopVpn();
}
