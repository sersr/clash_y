import 'dart:ui';

import 'package:clashy/_route/routes.dart';
import 'package:common/common.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_nop/flutter_nop.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

class ClashApp extends StatefulWidget {
  const ClashApp({super.key});

  @override
  State<ClashApp> createState() => _ClashAppState();
}

class _ClashAppState extends State<ClashApp> {
  @override
  Widget build(BuildContext context) {
    return ProviderContainer(
      child: MaterialApp.router(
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
        themeMode: AppSettings.themeMode.watch(context),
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
              WidgetsBinding.instance.exitApplication(AppExitType.cancelable);
              return null;
            },
          ),
        },
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        builder: (context, child) {
          return UnFocus(child: child);
        },
      ),
    );
  }
}

class QuitIntent extends Intent {
  const QuitIntent();
}
