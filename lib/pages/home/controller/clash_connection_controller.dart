import 'dart:async';

import 'package:clashy/event/clash_event.dart';
import 'package:clashy/pages/home/home.dart';
import 'package:common/common.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_nop/flutter_nop.dart';
import 'package:nop/nop.dart';

class ClashConnectionController extends ProviderBase {
  new();
  static final provider = PageInstanceCreator<ClashConnectionController>.shared(
    () => ClashConnectionController(),
  );

  ClashEvent get clashEvent => ClashEvent.provider.watchProvider(this);

  ValueNotifierRef<int> get homeIndex => homeTabIndex;

  final AV<Connections?> _connections = .new(null);
  Connections? get connections => _connections.value;

  /// Node for connection data; widgets that `watch(context)` rebuild on every push.
  AV<Connections?> get connectionsRaw => _connections;

  StreamSubscription<Connections>? _sub;

  bool get listening => _sub != null;
  final interval = Duration(seconds: 1).val;

  late final Ref _indexRef = .new(
    onChanged: () {
      toggle(homeIndex.value == 2);
    },
  );

  late AppLifecycleListener _listener;

  @override
  void onInit() {
    homeIndex.watchRef(_indexRef);
    _listener = AppLifecycleListener(
      onHide: () {
        toggle(false);
      },
      onResume: () {
        toggle(homeIndex.value == 2);
      },
    );
    super.onInit();
  }

  void watchConnections() {
    _sub?.cancel();
    _sub = clashEvent.clashApi
        .watchConnections(interval.value)
        .listen(
          (event) {
            _connections.value = event;
          },
          onDone: () {
            _sub = null;
            Log.e('done');
          },
        );
  }

  void toggle(bool active) {
    if (active) {
      if (_sub != null) return;
      watchConnections();
    } else {
      _sub?.cancel();
      _sub = null;
    }
  }

  Future<void> closeConnection(String id) async {
    await clashEvent.closeConnection(id);
  }

  @override
  void onDispose() {
    _sub?.cancel();
    _sub = null;
    _indexRef.dispose();
    _listener.dispose();
    super.onDispose();
  }
}
