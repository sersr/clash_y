import 'package:common/common.dart';
import 'package:flutter_nop/flutter_nop.dart';
import 'package:material_ui/material_ui.dart';
import 'package:re_editor/re_editor.dart';

class ScriptEditController
    extends ProviderParamsBase<(ProfileScriptModel? data, String? id)> {
  new(super.params) {
    init(params.$1, params.$2);
  }

  static final provider =
      PageInstanceCreatorParams<
        ScriptEditController,
        (ProfileScriptModel? data, String? id)
      >((params) => ScriptEditController(params));

  String initText = '';
  late final name = ((Ref ref) {
    return titleController.al.watchRef(ref).text;
  }).val;

  late final CodeLineEditingController controller;
  String get scriptName => name.value.isEmpty ? 'New Script' : name.value;

  late final canPop = ((Ref ref) {
    final current = name.watchRef(ref);
    // The editor's undo stack is a plain field on the controller; hold the
    // node only to rebuild when the document changes.
    controller.al.watchRef(ref);
    return current == _initName && !controller.canUndo;
  }).val;

  String? id;
  String? _initName;

  late TextEditingController titleController;
  void init(ProfileScriptModel? data, String? id) {
    this.id = id;
    initText = data?.script ?? '';
    controller = .fromText(initText);
    titleController = .new(text: _initName = data?.name ?? 'New Script');
  }
}
