import 'package:common/common.dart';
import 'package:flutter_nop/flutter_nop.dart';

class ProfileScriptController extends ProviderBase {
  new _();
  static final provider = PageInstanceCreator<ProfileScriptController>(
    () => ProfileScriptController._(),
  );

  late final scripts = ((Ref ref) {
    return SettingsHive.scripts.val
        .watchRef(ref)
        .map((k, v) => .new(k, (id: k, data: v)))
        .values
        .toList();
  }).val;
}
