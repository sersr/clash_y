import 'package:clashy/pages/home/controller/clash_controller.dart';
import 'package:clashy/pages/home/widget/dashboard/actions.dart';
import 'package:common/common.dart';
import 'package:flutter_nop/flutter_nop.dart';
import 'package:material_ui/material_ui.dart';

import 'clash_list_item.dart';

class DashboardBody extends AlStatefulWidget {
  const new({super.key});

  @override
  State<DashboardBody> createState() => _DashboardBodyState();
}

class _DashboardBodyState extends State<DashboardBody> {
  late ClashController clashMainNotifier = ClashController.provider.get();
  final scrollController = ScrollController();
  final tabScorllController = TabBarScrollController();

  @override
  void dispose() {
    scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final data = clashMainNotifier.data;
    final proxies = data?.proxies ?? [];
    final hasData =
        proxies.any((element) => element.proxyHasData()) && proxies.isNotEmpty;

    final tabbar = Container(
      color: Colors.white,
      child: TabBar(
        isScrollable: true,
        tabAlignment: .start,
        padding: .zero,
        scrollController: tabScorllController,
        overlayColor: WidgetStatePropertyAll(Colors.transparent),
        labelPadding: .symmetric(vertical: 10, horizontal: 14),
        tabs: [for (var item in proxies) Text(item.name ?? '')],
      ),
    );

    Widget body = Container(
      color: Color(0xFFf0f0f0),
      child: !hasData
          ? const SizedBox()
          : TabBarView(
              children: [
                for (var item in proxies) ProxiesGroup(proxyItem: item),
              ],
            ),
    );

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

    body = ColoredBox(
      color: const Color.fromARGB(255, 253, 253, 253),
      child: SafeArea(
        bottom: false,
        child: NestedScrollView(
          controller: scrollController,
          headerSliverBuilder: (context, innerBoxIsScrolled) {
            return [
              SliverToBoxAdapter(child: DashboardAction()),
              SliverOverlapAbsorber(
                handle: clashMainNotifier.handle1,
                sliver: PinnedHeaderSliver(child: hasData ? tabbar : null),
              ),
            ];
          },
          body: body,
        ),
      ),
    );

    // Widget body = ColoredBox(
    //   color: const Color.fromARGB(255, 253, 253, 253),
    //   child: NestedScrollViewPlus(
    //     pushPinnedHeaderSlivers: true,
    //     headerSliverBuilder: (context, innerBoxIsScrolled) {
    //       return [
    //         PinnedHeaderSliver(
    //           child: ColoredBox(
    //             color: Colors.white,
    //             child: SafeArea(bottom: false, child: const SizedBox()),
    //           ),
    //         ),
    //         SliverToBoxAdapter(child: DashboardAction()),
    //         if (hasData) PinnedHeaderSliver(child: tabbar),
    //       ];
    //     },
    //     body: Container(
    //       color: Color(0xFFf0f0f0),
    //       child: !hasData
    //           ? const SizedBox()
    //           : TabBarView(
    //               children: [
    //                 for (var item in proxies) ProxiesGroup(proxyItem: item),
    //               ],
    //             ),
    //     ),
    //   ),
    // );

    final top = Nav.statusBarHeight;
    body = RefreshIndicator(
      notificationPredicate: (notification) {
        return notification.depth == 2;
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

    body = DefaultTabController(
      length: proxies.isEmpty ? 1 : proxies.length,
      child: body,
    );

    return body;
  }
}
