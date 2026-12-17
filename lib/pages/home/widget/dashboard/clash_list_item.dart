import 'package:clashy/pages/home/widget/home_bottom_padding.dart';
import 'package:common/common.dart';
import 'package:flutter_nop/flutter_nop.dart';
import 'package:material_ui/material_ui.dart';

import '../../controller/clash_controller.dart';

class ProxiesGroup extends StatefulWidget {
  const ProxiesGroup({super.key, required this.proxyItem});
  final ProxyItem proxyItem;
  @override
  State<ProxiesGroup> createState() => _ProxiesGroupState();
}

class _ProxiesGroupState extends State<ProxiesGroup> {
  @override
  Widget build(BuildContext context) {
    final proxyItem = widget.proxyItem;
    final items = proxyItem.all ?? [];

    final columns = switch (Nav.screenWidth) {
      <= 500 => 1,
      <= 600 => 2,
      var v => v ~/ 300,
    };

    final sliver = SliverGrid.builder(
      itemBuilder: (context, index) {
        final item = items[index];
        return ProxyCard(
          itemName: '$item',
          proxyGroupName: '${proxyItem.name}',
          type: '${proxyItem.type}',
          selected: proxyItem.now != null && proxyItem.now == item,
        );
      },
      itemCount: items.length,
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        mainAxisExtent: 50,
        crossAxisCount: columns,
        mainAxisSpacing: 8,
        crossAxisSpacing: 8,
      ),
    );

    return CustomScrollView(
      scrollCacheExtent: .viewport(0.2),
      physics: AlwaysScrollableScrollPhysics(parent: BouncingScrollPhysics()),
      slivers: [
        // SliverOverlapInjector(handle: clashMainNotifier.handle1),
        SliverPadding(
          padding: .only(
            left: 10,
            right: 10,
            top: 10,
            bottom: HomeBottomPadding.homePadding(context),
          ),
          sliver: sliver,
        ),
      ],
    );

    // return ElvaScrollViewBuilder(
    //   builder: (context, controller) {
    //     return Scrollbar(
    //       controller: controller,
    //       notificationPredicate: (notification) {
    //         if (notification.metrics.axis == .horizontal) return false;
    //         return notification.depth == 0;
    //       },
    //       child: CustomScrollView(
    //         controller: controller,
    //         scrollCacheExtent: .viewport(1.2),
    //         physics: AlwaysScrollableScrollPhysics(),
    //         slivers: [
    //           // SliverOverlapInjector(handle: clashMainNotifier.handle1),
    //           SliverPadding(
    //             padding: .only(
    //               left: 10,
    //               right: 10,
    //               top: 10,
    //               bottom: HomeBottomPadding.homePadding(context),
    //             ),
    //             sliver: sliver,
    //           ),
    //         ],
    //       ),
    //     );
    //   },
    // );
  }
}

class ProxyCard extends StatefulWidget {
  const ProxyCard({
    super.key,
    required this.itemName,
    required this.selected,
    required this.type,
    required this.proxyGroupName,
    this.left,
  });
  final String type;
  final String proxyGroupName;
  final String itemName;
  final bool selected;
  final bool? left;

  @override
  State<ProxyCard> createState() => _ProxyCardState();
}

class _ProxyCardState extends State<ProxyCard> {
  @override
  Widget build(BuildContext context) {
    final clashMainNotifier = ClashController.provider.watch(context);

    return InkButton(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      onPressed: () {
        clashMainNotifier.selectProxy(widget.proxyGroupName, widget.itemName);
      },
      backgroundColor: widget.selected
          ? const Color.fromARGB(64, 117, 193, 241)
          : Colors.white,
      overlayColor: const Color.from(
        alpha: 0.31,
        red: 0.467,
        green: 0.467,
        blue: 0.467,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Expanded(
            child: ((BuildContext context) {
              clashMainNotifier.dataRaw.watch(context);
              return Text(
                clashMainNotifier.getName(widget.itemName),
                maxLines: 2,
                style: const TextStyle(
                  overflow: TextOverflow.ellipsis,
                  fontSize: 15,
                  fontWeight: FontWeight.w500,
                ),
              );
            }).ns,
          ),
          RepaintBoundary(
            child: Padding(
              padding: const EdgeInsets.only(left: 5),
              child: InkButton.text(
                onPressed: () {
                  clashMainNotifier.getDelay(widget.itemName);
                },
                overlayColor: const Color.fromARGB(86, 239, 239, 239),
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                borderRadius: BorderRadius.circular(5),
                child: ((BuildContext context) {
                  final value = clashMainNotifier.getSelector(
                    context,
                    widget.itemName,
                  );
                  final timeout = value == 0;
                  final test = value == -1;
                  var delayStr = timeout
                      ? 'timeout'
                      : test
                      ? 'testing'
                      : '$value ms';

                  return Text(
                    delayStr,
                    style: TextStyle(
                      color: timeout
                          ? const Color.fromARGB(255, 247, 88, 76)
                          : Colors.green.shade600,
                    ),
                    maxLines: 2,
                    overflow: .ellipsis,
                  );
                }).ns,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class ProxyListItem extends StatefulWidget {
  const ProxyListItem({super.key});

  @override
  State<ProxyListItem> createState() => _ProxyListItemState();
}

class _ProxyListItemState extends State<ProxyListItem> {
  @override
  Widget build(BuildContext context) {
    return Container();
  }
}
