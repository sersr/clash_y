import 'package:common/common.dart';
import 'package:flutter_nop/flutter_nop.dart';

class ProfileScriptController extends ProviderInstanceMixin with AlScopeManager {
 new(super.owner);
static final provider = NopProvider(ProfileScriptController.new);
  

  late final scripts = () {
    return SettingsHive.scripts.val.value
        .map((k, v) => .new(k, (id: k, data: v)))
        .values
        .toList();
  }.mount(this);
}
