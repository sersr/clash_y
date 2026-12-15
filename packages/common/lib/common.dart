import 'package:material_ui/material_ui.dart';
import 'package:ui_widgets/ui_widgets.dart';

export 'package:clash_service/api.dart';
export 'package:clash_service/clash_service.dart' show fs;
export 'package:overlays/overlays.dart'
    show Overlays, PopMenuButtonState, PopMenuButton;
export 'package:ui_widgets/ui_widgets.dart';

/// src
export 'src/base_config_yaml.dart';
export 'src/constants.dart';

/// core
export 'src/core/data_status.dart';
export 'src/core/storage.dart';
export 'src/core/compute.dart';

///
export 'src/data/_g.dart';
export 'src/ext/color_ext.dart';
export 'src/ext/duration_ext.dart';
export 'src/ext/widget_ext.dart';

/// src
export 'src/global.dart';
export 'src/hive.dart';

/// utils
export 'src/utils/copy.dart';
export 'src/utils/date_format.dart';
export 'src/utils/equal.dart';
export 'src/utils/input_filter.dart';
export 'src/utils/local_notication.dart';
export 'src/utils/number_format.dart';
export 'src/utils/platform.dart';
export 'src/utils/yaml.dart';
export 'src/webdav.dart';

/// widget
export 'src/widget/base_dialog.dart';
export 'src/widget/base_scaffold.dart';
export 'src/widget/screen_adapter.dart';

BuildContext get currentContext => GlobalContext.context;
