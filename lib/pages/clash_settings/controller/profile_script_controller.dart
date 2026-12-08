import 'package:common/common.dart';
import 'package:flutter_nop/flutter_nop.dart';

class ProfileScriptController extends ProviderBase {
  new _(super.owner);
  static final provider = InstanceCreator(ProfileScriptController._);

  late final scripts = () {
    return SettingsHive.scripts.val.value
        .map((k, v) => .new(k, (id: k, data: v)))
        .values
        .toList();
  }.mount(this);
}
