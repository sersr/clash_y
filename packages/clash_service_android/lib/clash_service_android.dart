/// Android VPN backend for `package:clash_service`.
///
/// Dart only bridges: each command is a single call into the Kotlin
/// `io.aote.vpnService.ClashServiceAndroidPlugin`, which owns the VPN consent
/// flow, the service intents and the wait for the service's verdict. The calls
/// go through pigeon native interop (JNI, no `MethodChannel`) and block, so
/// they run on a dedicated background isolate.
library;

export 'src/android_vpn_service.dart' show AndroidVpnService;
