import 'package:clashy/pages/home/settings.dart';
import 'package:common/common.dart';
import 'package:flutter_nop/flutter_nop.dart';
import 'package:material_ui/material_ui.dart';

import 'clash_config_url.dart';
import 'clash_connections.dart';
import 'widget/dashboard/clash_home.dart';
import 'controller/clash_connection_controller.dart';
import 'controller/clash_controller.dart';

class Home extends StatefulWidget {
  const Home({super.key});

  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> with ProviderStateMixin {
  late ClashController clashMainNotifier = ClashController.provider.get(owner);
  late ClashConnectionController clashConnectionsNotifier =
      ClashConnectionController.provider.get(owner);

  final index = 0.val;

  @override
  Widget build(BuildContext context) {
    final children = [
      const ClashHome(),
      const ClashProfiles(),
      const ClashConnections(),
      const Settings(),
    ];

    var items = const [
      BottomNavigationBarItem(
        icon: Icon(Icons.home_outlined),
        activeIcon: Icon(Icons.home),
        label: 'Proxies',
      ),
      BottomNavigationBarItem(
        icon: Icon(Icons.menu_book_outlined),
        activeIcon: Icon(Icons.menu_book),
        label: 'Profiles',
      ),
      BottomNavigationBarItem(
        icon: Icon(Icons.device_hub_outlined),
        activeIcon: Icon(Icons.device_hub),
        label: 'connections',
      ),
      BottomNavigationBarItem(
        icon: Icon(Icons.settings_outlined),
        activeIcon: Icon(Icons.settings),
        label: 'settings',
      ),
    ];

    final tabbar = Cs(() {
      return DefaultTabController(
        initialIndex: index.value,
        length: items.length,
        child: TabBar(
          dividerHeight: 0,
          tabs: items.map((e) => e.icon).toList(),
          labelPadding: .all(8),
          splashBorderRadius: .circular(1000),
          overlayColor: WidgetStatePropertyAll(
            const Color.fromARGB(73, 216, 216, 216),
          ),
          indicator: ShapeDecoration(
            color: const Color.fromARGB(255, 229, 229, 229),
            shape: StadiumBorder(),
          ),
          indicatorSize: .tab,
          labelStyle: .new(color: const Color.fromARGB(255, 30, 110, 223)),
          unselectedLabelStyle: .new(
            color: const Color.fromARGB(255, 88, 88, 88),
          ),
          onTap: (index) {
            this.index.value = index;
          },
        ),
      );
    });

    var bottomNav = Container(
      alignment: .center,
      child: Container(
        decoration: ShapeDecoration(
          shape: StadiumBorder(
            side: .new(color: Colors.white, width: 2.r),
          ),
          shadows: [
            .new(color: const Color.fromARGB(45, 98, 98, 98), blurRadius: 20.r),
          ],
        ),
        child: Container(
          constraints: .new(maxWidth: 600.w),
          decoration: ShapeDecoration(
            color: const Color.fromARGB(255, 249, 248, 248),
            shape: StadiumBorder(),
          ),
          clipBehavior: .hardEdge,
          child: tabbar,
        ),
      ),
    );

    final homePadding = 20.h + Nav.bottomHeight;
    final data = MediaQuery.of(context);
    return Scaffold(
      backgroundColor: const Color(0xFFF0F0F0),
      resizeToAvoidBottomInset: false,
      body: Stack(
        children: [
          MediaQuery(
            data: data.copyWith(
              padding: data.padding.copyWith(bottom: homePadding + 55.h),
            ),
            child: Cs(() {
              return IndexedStack(index: index.value, children: children);
            }),
          ),
          Positioned(
            left: 20.w,
            right: 20.w,
            bottom: homePadding,
            child: bottomNav,
          ),
        ],
      ),
    );
  }
}
