# The Dart side resolves these classes and members by name through JNI (pigeon
# native interop + jnigen bindings). R8 would rename them and every command
# would fail to reach the service.
-keep class io.aote.vpnService.ClashServiceAndroidPlugin { *; }
-keep class io.aote.vpnService.VpnApiRegistrar { *; }
-keep class io.aote.vpnService.VpnApiRegistrar$Companion { *; }
-keep class io.aote.vpnService.FlutterError { *; }
