import 'package:clashy/pages/home/controller/clash_controller.dart';
import 'package:clashy/pages/home/widget/dashboard/actions.dart';
import 'package:common/common.dart';
import 'package:flutter_nop/flutter_nop.dart';
import 'package:flutter_nop/router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nested_scroll_view_plus/nested_scroll_view_plus.dart';

import 'clash_list_item.dart';

class DashboardBody extends AlStatefulWidget {
  const new({super.key});

  @override
  State<DashboardBody> createState() => _DashboardBodyState();
}

class _DashboardBodyState extends State<DashboardBody> {
  late ClashController clashMainNotifier = get(ClashController.provider);

  @override
  Widget build(BuildContext context) {
    final data = clashMainNotifier.data;
    final proxies = data?.proxies ?? [];
    final hasData =
        proxies.any((element) => element.proxyHasData()) && proxies.isNotEmpty;

    final tabbar = Container(
      color: Colors.white,
      child: ScrollConfiguration(
        behavior: ScrollConfiguration.of(context)
            .copyWith(scrollbars: false), // 禁止自动 Scrollbar
        child: TabBar(
          isScrollable: true,
          tabAlignment: .start,
          padding: .zero,
          overlayColor: WidgetStatePropertyAll(Colors.transparent),
          labelPadding: .symmetric(vertical: 10, horizontal: 14),
          tabs: [for (var item in proxies) Text(item.name ?? '')],
        ),
      ),
    );

    Widget body = Container(
      color: Color(0xFFf0f0f0),
      child: !hasData
          ? const SizedBox()
          : ScrollConfiguration(
              behavior: ScrollConfiguration.of(context)
                  .copyWith(scrollbars: false), // 禁止自动 Scrollbar

              child: TabBarView(
                // physics: const NeverScrollableScrollPhysics(),
                children: [
                  for (var item in proxies) ProxiesGroup(proxyItem: item),
                ],
              ),
            ),
    );

    // final child = body;
    // body = ColoredBox(
    //   color: const Color.fromARGB(255, 253, 253, 253),
    //   child: SafeArea(
    //     bottom: false,
    //     child: ElvaScrollViewBuilder(
    //       builder: (context, controller) {
    //         return CustomScrollView(
    //           controller: controller,
    //           slivers: [
    //             SliverToBoxAdapter(child: DashboardAction()),
    //             PinnedHeaderSliver(child: hasData ? tabbar : null),
    //             SliverFillRemaining(child: child),
    //           ],
    //         );
    //       },
    //     ),
    //   ),
    // );

    // body = ColoredBox(
    //   color: const Color.fromARGB(255, 253, 253, 253),
    //   child: SafeArea(
    //     bottom: false,
    //     child: NestedScrollView(
    //       headerSliverBuilder: (context, innerBoxIsScrolled) {
    //         return [
    //           SliverToBoxAdapter(child: DashboardAction()),
    //           SliverOverlapAbsorber(
    //             handle: clashMainNotifier.handle1,
    //             sliver: PinnedHeaderSliver(child: hasData ? tabbar : null),
    //           ),
    //         ];
    //       },
    //       body: ScrollConfiguration(
    //         // NestedScrollView 会给 body 内所有内层 Scrollable 提供同一个
    //         // inner ScrollController，横向滑动 TabBarView 时前后两页会同时存在，
    //         // 于是同一个 controller 上同时挂着两个 ScrollPosition。
    //         // 桌面端 MaterialScrollBehavior 会自动给垂直 Scrollable 包一层
    //         // Scrollbar，而这个 Scrollbar 只允许一个 position，
    //         // 快速切换 tab 时就会抛 "attached to more than one ScrollPosition"。
    //         // 这里关闭内层自动滚动条，嵌套滚动的行为不受影响。
    //         behavior: ScrollConfiguration.of(context)
    //             .copyWith(scrollbars: false),
    //         child: body,
    //       ),
    //     ),
    //   ),
    // );

    body = ColoredBox(
      color: const Color.fromARGB(255, 253, 253, 253),
      child: SafeArea(
        bottom: false,
        child: NestedScrollViewPlus(
          headerSliverBuilder: (context, innerBoxIsScrolled) {
            return [
              SliverToBoxAdapter(child: DashboardAction()),
              PinnedHeaderSliver(child: hasData ? tabbar : null),
            ];
          },
          body: body,
        ),
      ),
    );

    final top = Nav.statusBarHeight;
    body = RefreshIndicator(
      notificationPredicate: (notification) {
        return notification.depth == 0;
      },
      displacement: top + 40,
      onRefresh: () async {
        clashMainNotifier.clashEvent.ipInfo.markDirty();
        await [
          clashMainNotifier.clashEvent.ipInfo.valueAsync,
          clashMainNotifier.getData(),
        ].wait;
      },
      child: body,
    );

    body = ScrollConfiguration(
      behavior: ScrollConfiguration.of(context)
          .copyWith(scrollbars: false), // 禁止自动 Scrollbar
      child: body,
    );

    body = DefaultTabController(
      length: proxies.isEmpty ? 1 : proxies.length,
      child: body,
    );

    return body;
  }
}
