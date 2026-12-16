import 'package:clashy/pages/clash_settings/controller/script_edit_controller.dart';
import 'package:common/common.dart';
import 'package:flutter_nop/flutter_nop.dart';
import 'package:material_ui/material_ui.dart';
import 'package:re_editor/re_editor.dart';
import 'package:re_highlight/languages/javascript.dart';
import 'package:re_highlight/styles/atom-one-dark.dart';
import 'package:uuid/uuid.dart';

class ScriptEdit extends StatelessWidget {
  const new({super.key, required this.item, required this.id});
  final ProfileScriptModel? item;
  final String? id;

  @override
  Widget build(BuildContext context) {
    return PageScopeHost(
      debugLabel: 'ScriptEdit',
      builder: (context, scope) => _ScriptEditView(item: item, id: id),
    );
  }
}

class _ScriptEditView extends StatefulWidget {
  const new({required this.item, required this.id});
  final ProfileScriptModel? item;
  final String? id;
  @override
  State<_ScriptEditView> createState() => _ScriptEditState();
}

class _ScriptEditState extends State<_ScriptEditView> {
  ScriptEditController get controller =>
      ScriptEditController.provider.watch(context, (widget.item, widget.id));

  void _save() async {
    if (controller.canPop.value) {
      Nav.back();
      return;
    }
    final res = await _saveDialog(controller.name.value);
    if (res == null) return;
    if (res == true) {
      save();
    }
    Nav.back();
  }

  void save() {
    final id = controller.id ?? Uuid().v4();
    SettingsHive.scripts.val.aMap[id] = .new(
      id: id,
      script: controller.controller.text,
      name: controller.scriptName,
    );
  }

  @override
  Widget build(BuildContext context) {
    return BaseScaffold(
      backgroundColor: atomOneDarkTheme['root']?.backgroundColor,
      appbar: Container(
        color: colors.backgroundColor,
        child: SafeArea(
          bottom: false,
          child: TextField(
              controller: controller.titleController,
              style: .new(
                color: Colors.black,
                fontWeight: .w500,
                fontSize: 18.sp,
              ),
              textAlignVertical: .center,
              decoration: .new(
                isCollapsed: true,
                border: .none,
                contentPadding: .symmetric(vertical: 12),
                prefixIconConstraints: .new(minHeight: 50.h),
                constraints: .new(minHeight: 50.h),
                isDense: true,
                prefixIcon: Padding(
                  padding: .only(right: 10),
                  child: ((BuildContext context) {
                    return PopScope(
                      canPop: controller.canPop.watch(context),
                      onPopInvokedWithResult: (didPop, result) {
                        if (didPop) return;
                        _save();
                      },
                      child: BaseBackClosedButton.black(onBack: _save),
                    );
                  }).ns,
                ),
                suffixIcon: TextClearSufWidget(
                  controller: controller.titleController,
                ),
              ),
            ),
        ),
      ),
      // body: Container(color: const Color(0xFF15191D), child: _build.cs),
      body: _build(context),
    );
  }

  Widget _build(BuildContext context) {
    const theme = atomOneDarkTheme;
    return CodeEditor(
      controller: controller.controller,
      padding: .only(right: 12.w),
      wordWrap: false,
      indicatorBuilder:
          (context, editingController, chunkController, notifier) {
            return Row(
              children: [
                12.horizontalSpace,
                DefaultCodeLineNumber(
                  controller: editingController,
                  notifier: notifier,
                ),
                DefaultCodeChunkIndicator(
                  width: 20,
                  controller: chunkController,
                  notifier: notifier,
                ),
              ],
            );
          },
      style: CodeEditorStyle(
        textColor: theme['root']?.color,
        backgroundColor: theme['root']?.backgroundColor,
        codeTheme: CodeHighlightTheme(
          languages: {
            'javascript': CodeHighlightThemeMode(mode: langJavascript),
          },
          theme: theme,
        ),
      ),
    );
  }
}

Future<bool?> _saveDialog(String name) async {
  final res = await showCenterDialog(currentContext, _SaveDialog(name: name));
  if (res is bool) return res;
  return null;
}

class _SaveDialog extends StatefulWidget {
  const new({required this.name});
  final String name;

  @override
  State<_SaveDialog> createState() => _SaveDialogState();
}

class _SaveDialogState extends State<_SaveDialog> {
  @override
  Widget build(BuildContext context) {
    final name = widget.name.isEmpty ? 'New Script' : widget.name;
    final titleW = BaseAppBar(
      removeTop: false,
      center: Text(
        'Save [$name]?',
        style: .new(color: Colors.black, fontSize: 15.sp, fontWeight: .w500),
      ),
    );

    final content = Text(
      'You have unsaved changes. If you exit now, your changes will be lost. Are you sure you want to exit?',
      textAlign: .center,
      style: .new(
        color: Color.fromARGB(255, 118, 116, 116),
        fontSize: 13.sp,
        fontWeight: .w400,
      ),
    );

    final cancelW = InkButton(
      backgroundColor: Colors.transparent,
      padding: .symmetric(vertical: 14),
      overlayColor: const Color.fromARGB(41, 166, 166, 166),
      borderRadius: .zero,
      onPressed: () {
        Nav.back(false);
      },
      child: Center(
        child: Text(
          'Cancel',
          style: .new(
            color: const Color.fromARGB(255, 139, 139, 139),
            fontSize: 14.sp,
            fontWeight: .w400,
          ),
        ),
      ),
    );

    final saveW = InkButton(
      backgroundColor: Colors.transparent,
      padding: .symmetric(vertical: 14),
      overlayColor: const Color.fromARGB(52, 96, 147, 248),
      borderRadius: .zero,
      onPressed: () {
        Nav.back(true);
      },
      child: Center(
        child: Text(
          'Save',
          style: .new(
            color: const Color.fromARGB(255, 43, 126, 244),
            fontSize: 14.sp,
            fontWeight: .w400,
          ),
        ),
      ),
    );

    Widget body = Column(
      mainAxisSize: .min,
      children: [titleW, 12.verticalSpace, content, 32.verticalSpace],
    );

    body = Container(
      padding: .symmetric(horizontal: 20.w, vertical: 20.h),
      child: body,
    );

    body = Column(
      mainAxisSize: .min,
      children: [
        body,

        Container(
          color: const Color.fromARGB(108, 213, 213, 213),
          height: 0.5.r,
          width: double.infinity,
        ),

        IntrinsicHeight(
          child: Row(
            children: [
              Expanded(child: cancelW),
              Container(
                color: const Color.fromARGB(108, 213, 213, 213),
                width: 0.5.r,
              ),
              Expanded(child: saveW),
            ],
          ),
        ),
      ],
    );

    body = Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: .circular(20),
      ),
      clipBehavior: .hardEdge,
      margin: .symmetric(horizontal: 24.w),
      child: body,
    );
    body = Material(color: Colors.transparent, child: body);

    return body;
  }
}
