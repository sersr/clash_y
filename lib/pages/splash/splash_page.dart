import 'dart:io';

import 'package:clash_service/clash_service.dart';
import 'package:clashy/_route/routes.dart';
import 'package:clashy/pages/home/controller/clash_controller.dart';
import 'package:common/common.dart';
import 'package:flutter_nop/flutter_nop.dart';
import 'package:material_ui/material_ui.dart';

class SplashPage extends StatefulWidget {
  const new({super.key});

  @override
  State<SplashPage> createState() => _SplashPageState();
}

final class _Controller {
  void init() async {
    try {
      await ClashService.initTunnelSocket(
        configDir: Platform.isAndroid ? G.appConfigPath : null,
      );
    } catch (_) {}

    NavRoutes.home().goReplacement(animated: false);
  }
}

class _SplashPageState extends State<SplashPage> with ProviderStateMixin {
  final controller = _Controller();

  @override
  void initState() {
    controller.init();
    super.initState();
  }

  @override
  void didChangeDependencies() {
    ClashController.provider.get(owner);
    super.didChangeDependencies();
  }

  @override
  Widget build(BuildContext context) {
    return ColoredBox(color: Colors.white);
  }
}
