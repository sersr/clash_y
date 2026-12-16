import 'package:flutter_nop/flutter_nop.dart';

final class SettingController extends ProviderBase {
  new();
  static final provider = PageInstanceCreator<SettingController>.shared(
    () => SettingController(),
  );
}
