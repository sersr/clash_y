import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:common/common.dart';
import 'package:common/multi_window.dart' as mw;
import 'package:flutter/widgets.dart';
import 'package:nop/nop.dart';

import '_route/routes.dart';

Future<bool> initMain() async {
  try {
    initLog();
    _registerExitHandler();
    Routes.init(observers: [GlobalContext.globalObserver, Overlays]);

    await G.init();

    return true;
  } catch (e) {
    Log.e("init error: $e");
    return false;
  }
}

void initLog() {
  Log.defaultLogger
    ..lines = 20
    ..logPathFn = (path) => path;
}

AppLifecycleListener? appExitListener;

/// Detach window event listeners before exiting, so engine teardown does not call back into an invalidated isolate.
void _registerExitHandler() {
  appExitListener = .new(
    onExitRequested: () async {
      AppWindow.detachListeners();
      return AppExitResponse.exit;
    },
  );
}

/// Runtime state of the main window, written by main.dart when creating the window.
abstract final class AppWindow {
  /// nativeapi window event listener id.
  static mw.ListenerId? listenerId;

  /// Removes the native window event listener.
  static void detachListeners() {
    final id = listenerId;
    listenerId = null;
    if (id != null) mw.WindowManager.instance.removeListener(id);
  }
}
