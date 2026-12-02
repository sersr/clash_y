import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:clashy/pages/application_list/controller/application_list_controller.dart';
import 'package:clashy/pages/clash_settings/controller/profile_script_controller.dart';
import 'package:clashy/pages/home/controller/clash_controller.dart';
import 'package:common/common.dart';
import 'package:common/multi_window.dart' as mw;
import 'package:flutter/widgets.dart';
import 'package:nop/nop.dart';

import '_route/routes.dart';
import 'event/clash_event.dart';
import 'pages/clash_settings/controller/clash_settings_controller.dart';
import 'pages/home/controller/clash_connection_controller.dart';
import 'pages/home/controller/configs_controller.dart';
import 'pages/webdav_backup/controller/webdav_backup_controller.dart';

Future<bool> initMain() async {
  try {
    initLog();
    _registerExitHandler();

    await G.init();
    initController();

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

void initController() {
  Routes.init(observers: [GlobalContext.globalObserver, Overlays]);
  router.put(() => ClashController());
  router.put(() => ClashConnectionController());
  router.put(() => ConfigsController());
  router.put(() => ApplicationListController());
  router.put(() => ClashSettingsController());
  router.put(() => ProfileScriptController());
  router.put(() => WebDavBackupController());
  router.put(() => ClashEvent());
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
