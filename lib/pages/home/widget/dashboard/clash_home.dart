import 'package:clashy/pages/home/widget/dashboard/body.dart';
import 'package:material_ui/material_ui.dart';

class ClashHome extends StatefulWidget {
  const new({super.key});

  @override
  State<ClashHome> createState() => _ClashHomeState();
}

class _ClashHomeState extends State<ClashHome> {
  @override
  Widget build(BuildContext context) {
    return DashboardBody();
  }
}
