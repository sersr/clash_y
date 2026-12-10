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

/// 退出前先摘掉窗口事件监听，避免引擎销毁时回调进已失效的 isolate。
void _registerExitHandler() {
  appExitListener = .new(
    onExitRequested: () async {
      AppWindow.detachListeners();
      return AppExitResponse.exit;
    },
  );
}

/// 主窗口的运行时状态，由 main.dart 在创建窗口时写入。
abstract final class AppWindow {
  /// nativeapi 窗口事件监听 id。
  static mw.ListenerId? listenerId;

  /// 移除原生窗口事件监听。
  static void detachListeners() {
    final id = listenerId;
    listenerId = null;
    if (id != null) mw.WindowManager.instance.removeListener(id);
  }
}
