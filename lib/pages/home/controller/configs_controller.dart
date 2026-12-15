import 'dart:async';

import 'package:clashy/event/clash_event.dart';
import 'package:common/common.dart';
import 'package:flutter_nop/flutter_nop.dart';
import 'package:nop/nop.dart';
import 'package:uuid/uuid.dart';

import '../../../event/update_profile.dart';
import 'clash_controller.dart';

class ConfigsController extends ProviderBase {
  new();
  static final provider = InstanceCreator((ref) => ConfigsController());
  ClashEvent get clashEvent => ClashEvent.provider.watch(selfRef);
  ClashController get clash => ClashController.provider.watch(selfRef);

  /// Periodic profile refreshes, keyed by profile id.
  final _autoUpdates = <String, AutoUpdateProfile>{};

  final AMap<String, Profile> profiles = BaseConfig.profiles.val.aMap;

  /// 自持的监听 ref：资料表或运行状态变化时重排定时器，不重建 controller。
  late final _profilesRef = Ref.providerRef(owner: this, onChanged: _syncAutoUpdates);
  late final _runningRef = Ref.providerRef(owner: this, onChanged: _syncAutoUpdates);

  bool isCurrent(Profile profile) {
    return (profile.id ?? '') == BaseConfig.currentProfile.value;
  }

  /// 每个 profile id 一个 bool 槽位。
  ///
  /// key 用 id 而不是 [Profile]：`Profile` 的 `==` 包含 `updateTime`/`download`
  /// 这些会变的字段，profiles 一刷新同一个 id 就成了新 key，旧槽位还会留着
  /// 读取者的 ref，监听者会随刷新次数累积。
  late final isCurrentHandle = InstanceCreatorParams<bool, String>((ref) {
    return ref.params == BaseConfig.currentProfile.val.watch(ref);
  });

  @override
  void onInit() {
    super.onInit();
    profiles.watch(_profilesRef);
    _syncAutoUpdates();

    clash.isRunningRaw.watch(_runningRef);
  }

  @override
  void onDispose() {
    _profilesRef.dispose();
    _runningRef.dispose();
    _closeTimer();
    super.onDispose();
  }

  void _closeTimer() {
    for (final entry in _autoUpdates.values) {
      entry.close();
    }
    _autoUpdates.clear();
  }

  /// Keeps one timer per profile that has an `updateInterval`.
  void _syncAutoUpdates() {
    if (!clash.isRunning) {
      _closeTimer();
      return;
    }

    final data = profiles.value;
    final scheduled = <String>{};

    for (final entry in data.entries) {
      final minutes = entry.value.updateInterval;
      if (minutes == null || minutes <= 0) continue;

      final id = entry.key;
      scheduled.add(id);
      _autoUpdates.remove(id)?.close();

      _autoUpdates[id] = .new(entry.value, () => _autoUpdate(id));
    }

    _autoUpdates.removeWhere((id, value) {
      if (scheduled.contains(id)) return false;
      value.close();
      return true;
    });
  }

  /// Downloads the profile into its cached file so it is ready the next time
  /// the user switches to it.
  ///
  /// While the VPN is off the current profile's cache is also written to
  /// `config.yaml`, so starting it later does not go back to an older
  /// subscription. When the VPN is on the service owns that file.
  Future<bool> _autoUpdate(String id) async {
    final profile = profiles.value[id];
    if (profile == null) return false;

    final res = await clashEvent.reloadConfigs(profile);
    return res;
  }

  Future<void> addNewConfigUrl(
    String url,
    String name,
    int? updateIntervalM,
    String? scriptId,
  ) async {
    final data = BaseConfig.profiles.value;
    final id = Uuid().v4();

    final profile = Profile(
      id: id,
      url: url,
      name: name,
      updateInterval: updateIntervalM,
      scriptId: scriptId,
    );
    final isEmpty = data.isEmpty;
    data[id] = profile;
    if (isEmpty) {
      reloadConfig(profile);
    } else {
      updateConfigData(profile);
    }
  }

  void updateProfile(Profile profile) async {
    final newProfile = profiles.update(profile.id!, (v) {
      return v.copyWith(
        url: profile.url,
        name: profile.name,
        updateInterval: profile.updateInterval,
        scriptId: profile.scriptId,
      );
    });

    if (isCurrent(newProfile)) {
      reloadConfig(newProfile);
    } else {
      updateConfigData(newProfile, refresh: false);
    }
  }

  void sync(Profile newProfile) async {
    if (isCurrent(newProfile)) {
      await [
        clashEvent.updateConfig(newProfile),
        clash.syncProfileWithService(),
      ].wait;

      clash.getData();
    }
  }

  Future<void> reloadConfig(Profile profile) async {
    BaseConfig.currentProfile.value = profile.id ?? '';

    await clashEvent.reloadConfigs(profile);
    await release(const Duration(milliseconds: 300));
    sync(profile);
  }

  Future<void> updateConfigData(Profile profile, {bool refresh = true}) async {
    await clashEvent.reloadConfigs(profile, refresh: refresh);
    await release(const Duration(milliseconds: 300));
    sync(profile);
  }
}
