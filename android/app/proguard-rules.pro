# The Dart side creates this class by name through JNI:
#   JClass.forName('io/aote/vpnService/StartResultReceiver')
# R8 would rename it and the lookup would fail, silently degrading every start
# request to fire-and-forget.
-keep class io.aote.vpnService.StartResultReceiver { *; }
