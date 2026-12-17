import 'package:clashy/pages/home/controller/clash_controller.dart';
import 'package:clashy/pages/home/widget/dashboard/actions.dart';
import 'package:common/common.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nested_scroll_view_plus/nested_scroll_view_plus.dart';

import 'clash_list_item.dart';

class DashboardBody extends StatefulWidget {
  const new({super.key});

  @override
  State<DashboardBody> createState() => _DashboardBodyState();
}

class _DashboardBodyState extends State<DashboardBody> {
  ClashController get clashMainNotifier =>
      ClashController.provider.watch(context);

  @override
  Widget build(BuildContext context) {
    final data = clashMainNotifier.dataRaw.watch(context);
    final proxies = data.data?.proxies ?? [];
    final hasData =
        proxies.any((element) => element.proxyHasData()) && proxies.isNotEmpty;

    final tabbar = Container(
      color: Colors.white,
      child: ScrollConfiguration(
        behavior: ScrollConfiguration.of(context)
            .copyWith(scrollbars: false), // Disable automatic Scrollbar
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
                  .copyWith(scrollbars: false), // Disable automatic Scrollbar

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
    //         // NestedScrollView gives every inner Scrollable in the body the same
    //         // inner ScrollController; when swiping TabBarView horizontally both pages exist at once,
    //         // so two ScrollPositions attach to the same controller.
    //         // On desktop, MaterialScrollBehavior automatically wraps vertical Scrollables in a
    //         // Scrollbar, which allows only one position, so
    //         // fast tab switches throw "attached to more than one ScrollPosition".
    //         // Disable the inner automatic scrollbars here; nested scrolling behavior is unaffected.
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
        clashMainNotifier.clashEvent.ipInfo.refresh();
        await [
          clashMainNotifier.clashEvent.ipInfo.valueAsync,
          clashMainNotifier.getData(),
        ].wait;
      },
      child: body,
    );

    body = ScrollConfiguration(
      behavior: ScrollConfiguration.of(context)
          .copyWith(scrollbars: false), // Disable automatic Scrollbar
      child: body,
    );

    body = DefaultTabController(
      length: proxies.isEmpty ? 1 : proxies.length,
      child: body,
    );

    return body;
  }
}
