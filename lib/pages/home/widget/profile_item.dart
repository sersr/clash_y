import 'dart:async';

import 'package:clashy/pages/home/clash_config_url.dart';
import 'package:clashy/pages/home/controller/configs_controller.dart';
import 'package:common/common.dart';
import 'package:flutter_nop/flutter_nop.dart';
import 'package:material_ui/material_ui.dart';

class ProfileItem extends StatefulWidget {
  const new({super.key, required this.item});
  final Profile item;

  @override
  State<ProfileItem> createState() => _ProfileItemState();
}

class _ProfileItemState extends State<ProfileItem> {
  ConfigsController get clashConfigNotifier =>
      ConfigsController.provider.watch(context);
  String get label => 'item';

  @override
  Widget build(BuildContext context) {
    final name = widget.item.showName;
    final updateTime = widget.item.updateTime ?? DateTime.now();
    // Log.w('....$name');

    final popMenuButton = PopMenuButton(
      buildMenu: (context, state) {
        return _Menu(state: state, item: widget.item);
      },
      builder: (context, state) {
        return InkButton(
          padding: .symmetric(horizontal: 10.w, vertical: 6.h),
          backgroundColor: Colors.transparent,
          overlayColor: const Color(0x449E9E9E),
          onPressed: () {
            state.show();
          },
          child: Icon(Icons.more_vert_rounded, size: 18),
        );
      },
    );

    return Padding(
      padding: .symmetric(horizontal: 12.w, vertical: 5.h),
      child: ((BuildContext context) {
        final isCurrent = clashConfigNotifier.isCurrentHandle.watch(
          context,
          widget.item.id ?? '',
        );

        Widget body = Column(
          crossAxisAlignment: .start,
          children: [
            Text(
              widget.item.used,
              style: .new(
                color: Color(0xFF333333),
                fontSize: 14.sp,
                fontWeight: .w500,
              ),
            ),
            6.verticalSpace,
            _RefreshTime(
              start: updateTime,
              builder: (context) {
                return Text(
                  updateTime.difference(DateTime.now()).ago,
                  style: .new(
                    color: Color(0xFF666666),
                    fontSize: 13.sp,
                    fontWeight: .w400,
                  ),
                );
              },
            ),
          ],
        );

        final title = Row(
          children: [
            Expanded(
              child: Text(
                name,
                maxLines: 1,
                overflow: .ellipsis,
                style: .new(
                  color: Color(0xFF333333),
                  fontSize: 16.sp,
                  fontWeight: .w500,
                ),
              ),
            ),
            if (widget.item.expire case var e?)
              Text(
                'expired: ${formatDate(DateTime.fromMillisecondsSinceEpoch(e * 1000))}',
                style: .new(
                  color: Color.fromARGB(255, 80, 80, 80),
                  fontSize: 14.sp,
                  fontWeight: .w500,
                ),
              ),
            12.horizontalSpace,
          ],
        );

        return InkButton(
          backgroundColor: const Color.fromARGB(255, 255, 255, 255),
          overlayColor: const Color(0x2EA1A0A0),
          onPressed: () {
            clashConfigNotifier.reloadConfig(widget.item);
            // ConfigsController.provider.get().refresh();
          },
          elevation: 0.9,
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
          side: isCurrent ? .new(width: 1.5.r, color: Colors.blue) : null,
          child: Column(
            children: [
              title,
              5.verticalSpace,
              Row(
                children: [
                  Expanded(child: body),
                  12.horizontalSpace,
                  popMenuButton,
                ],
              ),
            ],
          ),
        );
      }).ns,
    );
  }
}

class _Menu extends StatefulWidget {
  const new({required this.state, required this.item});
  final PopMenuButtonState state;
  final Profile item;
  @override
  State<_Menu> createState() => _MenuState();
}

class _MenuState extends State<_Menu> {
  ConfigsController get configs => ConfigsController.provider.watch(context);

  @override
  Widget build(BuildContext context) {
    Widget child = Column(
      crossAxisAlignment: .start,
      mainAxisSize: .min,
      children: [
        custom(Icons.sync, "Update", () {
          configs.updateConfigData(widget.item);
        }),
        custom(Icons.edit_note_outlined, "Edit", () async {
          final controller = context.readPage(ConfigsController.provider);
          await Future.delayed(.new(milliseconds: 300));
          final res = await updateOrCreateProfile(true, widget.item);
          if (res == null) return;
          controller.updateProfile(
            widget.item.copyWith(
              url: res.url,
              name: res.name,
              updateInterval: res.interval,
              scriptId: res.script.idOrNull,
            ),
          );
        }),
        custom(Icons.copy, "Copy Url", () {
          copy(widget.item.url ?? '');
        }),
        deleteItem(),
      ],
    );

    child = Container(
      decoration: BoxDecoration(
        color: const Color.fromARGB(255, 245, 245, 245),
        borderRadius: .circular(12),
        boxShadow: [
          .new(color: Color(0x30666666), spreadRadius: 2, blurRadius: 5),
        ],
      ),
      clipBehavior: .hardEdge,
      constraints: .new(minWidth: 140.w),
      child: child,
    );

    return IntrinsicWidth(child: child);
  }

  void hide() {
    widget.state.hide();
  }

  Widget deleteItem() {
    return InkButton(
      onPressed: () {
        configs.profiles.remove(widget.item.id);
        hide();
      },
      backgroundColor: const Color.fromARGB(255, 235, 152, 152),
      overlayColor: const Color.fromARGB(84, 255, 24, 24),
      borderRadius: .zero,
      padding: .symmetric(horizontal: 8.w, vertical: 10.h),
      child: Row(
        children: [
          Icon(Icons.delete_outline_outlined, color: Colors.white, size: 16),
          12.horizontalSpace,
          Text(
            "Delete",
            style: .new(
              color: Colors.white,
              fontSize: 14.sp,
              fontWeight: .w500,
            ),
          ),
        ],
      ),
    );
  }

  Widget custom(IconData icon, String label, VoidCallback onTap) {
    return InkButton(
      onPressed: () {
        onTap();
        hide();
      },
      backgroundColor: Colors.transparent,
      overlayColor: const Color.fromARGB(82, 189, 189, 189),
      borderRadius: .zero,
      padding: .symmetric(horizontal: 8.w, vertical: 10.h),
      child: Row(
        children: [
          Icon(icon, size: 16),
          12.horizontalSpace,
          Text(
            label,
            style: .new(
              color: .new(0xFF333333),
              fontSize: 14.sp,
              fontWeight: .w500,
            ),
          ),
        ],
      ),
    );
  }
}

class _RefreshTime extends StatefulWidget {
  // ignore: unused_element_parameter
  const new({required this.builder, required this.start, this.onRefrsh});
  final WidgetBuilder builder;
  final DateTime start;
  final VoidCallback? onRefrsh;
  @override
  State<_RefreshTime> createState() => __RefreshTimeState();
}

class __RefreshTimeState extends State<_RefreshTime> {
  Timer? _timer;

  @override
  void initState() {
    _setTimer();
    super.initState();
  }

  @override
  void didUpdateWidget(covariant _RefreshTime oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.start != oldWidget.start) {
      _setTimer();
    }
  }

  void _setTimer() {
    _timer?.cancel();
    final now = DateTime.now();
    final start = widget.start;
    final diff = now.difference(start);
    Duration delay;
    if (diff.inDays > 0) {
      delay = Duration(days: 1);
    } else if (diff.inHours > 0) {
      delay = Duration(hours: 1);
    } else {
      delay = Duration(minutes: 1);
    }

    _timer = Timer(delay, refresh);
  }

  void refresh() {
    if (!mounted) return;
    setState(() {});
    _setTimer();
    widget.onRefrsh?.call();
  }

  @override
  Widget build(BuildContext context) {
    return widget.builder(context);
  }
}
