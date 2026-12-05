import 'package:material_ui/material_ui.dart';

abstract final class HomeBottomPadding {
  static double homePadding(BuildContext context) {
    return MediaQuery.paddingOf(context).bottom;
  }
}
