// ignore_for_file: implementation_imports, invalid_use_of_internal_member

import 'dart:ui';

import 'package:common/common.dart';
import 'package:common/multi_window.dart' as mw;
import 'package:flutter/foundation.dart';
import 'package:flutter/src/widgets/_window.dart';
import 'package:material_ui/material_ui.dart';

import 'init.dart';
import 'pages/app.dart';

void main() async {
  final binding = MyFlutterBinding.ensureInitialized();
  binding.screenPixelRatio = ScreenPixelRatioSize();
  binding.resamplingEnabled = true;

  requestNotification();

  if (!await initMain()) {
    binding.exitApplication(.required);
    return;
  }

  if (defaultTargetPlatform.isDesktop) {
    runDesktop();
  } else {
    runApp(const ClashApp());
  }
}

void runDesktop() {
  final BoxConstraints constraints = .new(minWidth: 385, minHeight: 520);
  final rect = WindowHive.windowRect.value;

  final WindowController controller = .new(
    size: rect.getConstraintSize(constraints),
    constraints: constraints,
    delegate: AppControllerDelegate(),
  )..setConstraints(constraints);
  final window = controller.nativeWindow;
  if (window != null) {
    window.position = .new(x: rect.dx, y: rect.dy);
  }

  late int id;
  void onEvent(mw.WindowEvent event) {
    final w = window;
    if (w == null) return;
    if (event.windowId == w.id) {
      switch (event) {
        case mw.WindowClosedEvent():
          mw.WindowManager.instance.removeListener(id);
          AppWindow.listenerId = null;
          break;
        case mw.WindowMovedEvent():
        case mw.WindowResizedEvent():
          final size = w.contentSize;
          final position = w.position;
          WindowHive.windowRect.value = .new(
            dx: position.x,
            dy: position.y,
            width: size.width,
            height: size.height,
          );
        case _:
      }
    }
  }

  id = mw.WindowManager.instance.addListener(onEvent);

  AppWindow.listenerId = id;

  return runWidget(
    WindowManager(
      initialWindows: [
        .new(
          controller: controller,
          builder: (context) {
            return const ClashApp();
          },
        ),
      ],
    ),
  );
}

class AppControllerDelegate extends WindowControllerDelegate {
  @override
  void onWindowDestroyed() {
    super.onWindowDestroyed();
    WidgetsBinding.instance.exitApplication(AppExitType.cancelable);
  }
}
