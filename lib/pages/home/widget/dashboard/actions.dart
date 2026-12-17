import 'package:clashy/pages/home/controller/clash_controller.dart';
import 'package:common/common.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_nop/flutter_nop.dart';
import 'package:material_ui/material_ui.dart';

import 'vertical_tabbar.dart';

class DashboardAction extends StatefulWidget {
  const new({super.key});

  @override
  State<DashboardAction> createState() => _DashboardActionState();
}

class _DashboardActionState extends State<DashboardAction>
    with SingleTickerProviderStateMixin {
  ClashController get controller => ClashController.provider.watch(context);
  late TabController tabController;

  // Hold a reference: val itself is a weak reference; with only SettingsHive.mode.val.watch(...) the listener
  // would hang on an object that can no longer be reached after collection (see StorageEnum's comment).
  late final mode = SettingsHive.mode.val;
  late final _modeRef = Ref(onChanged: updateTabController);

  @override
  void initState() {
    tabController = .new(
      length: SettingMode.values.length,
      initialIndex: mode.value.index,
      vsync: this,
    );
    mode.watchRef(_modeRef);
    super.initState();
  }

  void updateTabController() {
    tabController.animateTo(mode.value.index);
  }

  @override
  void dispose() {
    tabController.dispose();
    _modeRef.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final clashTunEnabled = buildAction(
      'TUN',
      (context) => SettingsHive.tunEnabled.watch(context),
      (v) => SettingsHive.tunEnabled.value = v,
    );
    final vpnStatusW = buildStatus(
      (context) => controller.isRunningRaw.watch(context),
    );

    final mode = SizedBox(
      width: double.infinity,
      child: AxisTabBar(
        controller: tabController,
        isScrollable: true,
        indicatorWeight: 2,
        dividerHeight: 0,
        axis: .vertical,
        tabAlignment: .center,
        labelPadding: .symmetric(vertical: 2),
        indicator: ShapeDecoration(
          shape: RoundedSuperellipseBorder(borderRadius: .circular(20)),
          color: Colors.blue,
        ),
        labelStyle: .new(
          color: Colors.white,
          fontSize: 14.sp,
          fontWeight: .w500,
        ),
        unselectedLabelStyle: .new(
          color: Color(0xFF333333),
          fontSize: 14,
          fontWeight: .w500,
        ),
        overlayColor: WidgetStatePropertyAll(Colors.transparent),
        indicatorSize: .tab,
        tabs: [
          for (var item in SettingMode.values)
            SizedBox(
              width: double.infinity,
              child: Text(item.showName, textAlign: .center),
            ),
        ],
        onTap: (index) {
          controller.clashEvent.updateMode(
            SettingMode.values[index % SettingMode.values.length],
          );
        },
      ),
    );

    final vpnBtn = ListenableBuilder(
      listenable: controller.loading,
      builder: (context, _) => ((BuildContext context) {
        final isLoading = controller.isLoading;
        final isRunning = controller.isRunningRaw.watch(context);

        Widget child = Icon(Icons.pause_sharp, size: 20, color: Colors.white);
        if (isLoading) {
          child = SizedBox(
            width: 20,
            height: 20,
            child: FittedBox(
              fit: .scaleDown,
              child: CircularProgressIndicator(color: Colors.white),
            ),
          );
        } else if (!isRunning) {
          child = Icon(Icons.play_arrow_sharp, size: 20, color: Colors.white);
        }

        return GestureDetector(
          onTap: () {
            if (isLoading) return;
            if (isRunning) {
              controller.stop();
            } else {
              controller.start();
            }
          },
          child: Container(
            height: 40,
            width: 40,
            decoration: ShapeDecoration(
              shape: CircleBorder(),
              color: Colors.blue,
              shadows: [
                .new(
                  color: const Color.fromARGB(85, 193, 193, 193),
                  blurRadius: 6,
                  spreadRadius: 4,
                ),
              ],
            ),
            alignment: .center,
            child: child,
          ),
        );
      }).ns,
    );

    Widget body = ((BuildContext context) {
      final ipInfo = controller.ipInfo;
      final country = Text(
        ipInfo?.countryName ?? '---',
        style: .new(color: Color(0xFF333333), fontSize: 13, fontWeight: .w700),
      );

      final content = Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: .start,
              children: [
                Text(
                  ipInfo?.ip ?? '---',
                  style: .new(
                    color: Color(0xFF333333),
                    fontSize: 13,
                    fontWeight: .w700,
                  ),
                ),
                Text(
                  ipInfo?.isp ?? '---',
                  style: .new(
                    color: Color(0xFF333333),
                    fontSize: 11,
                    fontWeight: .w400,
                  ),
                  overflow: .ellipsis,
                  maxLines: 2,
                ),
              ],
            ),
          ),
          Container(alignment: .bottomRight, child: vpnBtn),
        ],
      );
      return Column(
        crossAxisAlignment: .start,
        children: [
          Row(
            children: [
              Expanded(child: country),
              vpnStatusW,
            ],
          ),
          12.verticalSpace,
          Expanded(child: content),
        ],
      );
    }).ns;

    body = Container(
      decoration: BoxDecoration(
        borderRadius: .circular(12),
        border: .all(color: const Color.fromARGB(94, 158, 158, 158), width: 1),
        boxShadow: [
          .new(
            color: const Color.fromARGB(80, 207, 207, 207),
            blurRadius: 6,
            spreadRadius: 4,
          ),
        ],
      ),
      height: 120,
      padding: .symmetric(horizontal: 6, vertical: 6),
      child: body,
    );

    // body = Stack(
    //   children: [
    //     body,
    //     Positioned(top: 10, right: 10, child: vpnStatusW),
    //   ],
    // );

    body = IntrinsicHeight(
      child: Row(
        crossAxisAlignment: .start,
        spacing: 20,
        children: [
          Expanded(flex: 2, child: body),
          Expanded(
            child: Column(
              children: [
                clashTunEnabled,
                5.verticalSpace,
                Expanded(child: mode),
              ],
            ),
          ),
        ],
      ),
    );

    body = Column(
      mainAxisSize: .min,
      spacing: 12,
      children: [
        body,
        // Row(
        //   children: [
        //     Expanded(child: vpnStatusW),
        //     vpnBtn,
        //   ],
        // ),
      ],
    );
    body = Container(
      padding: .symmetric(horizontal: 14, vertical: 10),
      constraints: .new(maxWidth: 600),
      child: body,
    );

    body = Center(child: body);

    return body;
  }

  Widget buildAction(
    String label,
    bool Function(BuildContext) value,
    void Function(bool v) onChanged,
  ) {
    Widget action = ((BuildContext context) {
      return SizedBox(
        height: 32,
        child: FittedBox(
          fit: .scaleDown,
          child: CupertinoSwitch(
            value: value(context),
            activeTrackColor: Colors.blue,
            inactiveTrackColor: const Color.fromARGB(255, 232, 232, 232),
            inactiveThumbColor: const Color.fromARGB(255, 115, 115, 115),
            applyTheme: false,
            onChanged: onChanged,
          ),
        ),
      );
    }).ns;

    action = Container(
      decoration: ShapeDecoration(
        color: Colors.white,
        shape: RoundedSuperellipseBorder(
          borderRadius: .circular(30),
          side: .new(
            color: const Color.fromARGB(68, 124, 124, 124),
            width: 1.r,
          ),
        ),
      ),
      padding: .only(left: 14, top: 2, bottom: 2, right: 2),
      child: Row(
        mainAxisSize: .min,
        spacing: 12,
        children: [
          Text(
            label,
            style: .new(
              color: Color(0xFF333333),
              fontSize: 13,
              fontWeight: .w500,
            ),
          ),
          action,
        ],
      ),
    );

    return action;
  }

  Widget buildStatus(bool Function(BuildContext) value) {
    return ((BuildContext context) {
      final v = value(context);
      return Row(
        mainAxisSize: .min,
        spacing: 10,
        children: [
          Text(
            v ? 'Running' : 'Stop',
            style: .new(
              color: Color(0xFF333333),
              fontSize: 13,
              fontWeight: .w700,
            ),
          ),
          Container(
            alignment: .center,
            child: Container(
              height: 12,
              width: 12,
              decoration: ShapeDecoration(
                shape: CircleBorder(),
                color: v ? Colors.green : Colors.grey,
              ),
            ),
          ),
        ],
      );
    }).ns;
  }
}
