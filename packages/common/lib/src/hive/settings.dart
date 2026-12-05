part of '../hive.dart';

enum SettingsHive<T> with StorageEnum<T> {
  allowApplications<List<String>>(),
  disAllowApplications<List<String>>(),

  mixedPort<int>(),
  allowLan<bool>(),
  mode<SettingMode>(),
  ipv6<bool>(),
  logLevel<ClashLogLevel>(),

  /// tun
  tunEnabled<bool>(),
  tunStack<ClashTunStack>(),

  /// scripts
  scripts<Map<String, ProfileScriptModel>>(),

  ///

  applicationListMode<ApplicationListMode>();

  @override
  StorageTransform get transform {
    switch (this) {
      case .allowApplications:
      case .disAllowApplications:
        return .list(<String>[]);
      case .applicationListMode:
        return .new(ApplicationListMode.fromJson, ApplicationListMode.none);
      case .mixedPort:
        return .base(7890);
      case .allowLan:
        return .base(false);
      case .mode:
        return .new(SettingMode.fromJson, SettingMode.rule);
      case .ipv6:
        return .base(true);
      case .logLevel:
        // 默认 error：debug/info 级别下单次启动能刷上万条 logcat，写入是同步
        // IPC，会把「打开代理」拖慢好几秒。
        return .new(ClashLogLevel.fromJson, ClashLogLevel.error);
      case .tunEnabled:
        return .base(true);
      case .tunStack:
        return .new(ClashTunStack.fromJson, ClashTunStack.mixed);
      case .scripts:
        return .map<String, ProfileScriptModel>(
          ProfileScriptModel.fromJson,
          {},
        );
    }
  }

  static ProfileScriptModel? getScript(String? id) {
    if (id == null) return null;
    return scripts.value[id];
  }

  @override
  StorageMixin get target => Hives.settings;
}
