import 'dart:ui';

import 'package:clashy/_route/routes.dart';
import 'package:common/common.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_nop/flutter_nop.dart';
import 'package:material_ui/material_ui.dart';

class ClashApp extends StatefulWidget {
  const ClashApp({super.key});

  @override
  State<ClashApp> createState() => _ClashAppState();
}

class _ClashAppState extends State<ClashApp> {
  Widget _build(BuildContext context) {
    return MaterialApp.router(
      routerConfig: router,
      restorationScopeId: 'clashy',
      debugShowCheckedModeBanner: false,
      onNavigationNotification: (notification) {
        SystemNavigator.setFrameworkHandlesBack(true);
        return true;
      },
      theme: ThemeData.light().copyWith(
        extensions: [AppColorsType.light.colors],
      ),
      darkTheme: ThemeData.dark().copyWith(
        extensions: [AppColorsType.dark.colors],
      ),
      themeMode: AppSettings.themeMode.value,
      shortcuts: {
        SingleActivator(
          LogicalKeyboardKey.keyW,
          control: defaultTargetPlatform != .macOS,
          meta: defaultTargetPlatform == .macOS,
        ): const QuitIntent(),
      },
      actions: {
        QuitIntent: CallbackAction<QuitIntent>(
          onInvoke: (intent) {
            if (defaultTargetPlatform == .macOS) {
              // macOS 交给原生侧退出，先播关闭动画再终止。
              const MethodChannel('clashy/app').invokeMethod('quit');
            } else {
              WidgetsBinding.instance.exitApplication(AppExitType.required);
            }
            return null;
          },
        ),
      },
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      builder: (context, child) {
        return UnFocus(child: child);
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return _build.cs;
  }
}

class QuitIntent extends Intent {
  const QuitIntent();
}
