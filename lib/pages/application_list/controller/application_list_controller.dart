import 'dart:async';
import 'dart:io' show Platform;

import 'package:clashy/pages/home/controller/clash_controller.dart';
import 'package:common/common.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_nop/flutter_nop.dart';
import 'package:install_apps/install_apps.dart';
import 'package:nop/nop.dart';

class ApplicationListController extends ProviderBase {
  new(super.ref);
  static final provider = InstanceCreator(ApplicationListController.new);

  /// Recreating the controller would drop the unsaved whitelist/blacklist
  /// draft, so a refresh of a dependency keeps this instance and only reloads
  /// the installed applications.
  @override
  bool get singleInstance => true;

  final _applications = <InstalledApplication>[].val;
  List<InstalledApplication> get applications => _applications.value;

  // Cached once: reading `SettingsHive.x.value` builds a fresh weak ref on the
  // shared storage notifier on every call, and [hasChanged] recomputes on each
  // list mutation.
  final _storedWhiteList = SettingsHive.allowApplications.val;
  final _storedBlackList = SettingsHive.disAllowApplications.val;
  final _storedMode = SettingsHive.applicationListMode.val;

  late final AList<String> whiteList = _storedWhiteList.value.toList().val;
  late final AList<String> blackList = _storedBlackList.value.toList().val;
  late final mode = _storedMode.value.val;

  final showSystemApps = false.val;
  final showNoInternetApps = false.val;

  late final _isSelectedAll = () {
    final selected = selectedPackages;
    if (selected.isEmpty) {
      return false;
    }
    final visible = _filteredApplications.value;
    if (visible.isEmpty) {
      return false;
    }
    return visible.every((e) => selected.contains(e.packageName));
  }.mount(this);

  bool get isSelectedAll => _isSelectedAll.value;

  late final _selectedPackages = () {
    final v = mode.value;
    return switch (v) {
      .none => const <String>{},
      .blackList => Set<String>.unmodifiable(blackList.value),
      .whiteList => Set<String>.unmodifiable(whiteList.value),
    };
  }.mount(this);

  Set<String> get selectedPackages => _selectedPackages.value;

  late final _filteredApplications = () {
    final query = searchText.trim().toLowerCase();
    var showSys = showSystemApps.value;
    var showNo = showNoInternetApps.value;
    var isEmpty = query.isEmpty;

    return applications.where((application) {
      if (!showSys && application.systemApp) return false;
      if (!showNo && !application.hasInternetPermission) {
        return false;
      }
      return isEmpty ||
          application.appNameLow.contains(query) ||
          application.packageNameLow.contains(query);
    }).toList();
  }.mount(this);

  List<InstalledApplication> get visibleApplications =>
      _filteredApplications.value;

  final _loading = true.val;
  bool get loading => _loading.value;

  final _searchText = ''.val;
  String get searchText => _searchText.value;

  final AV<String?> _loadError = .val(null);
  String? get loadError => _loadError.value;

  late final hasChanged = () {
    if (!equal.equals(_storedBlackList.value, blackList.value)) {
      return true;
    }
    if (!equal.equals(_storedWhiteList.value, whiteList.value)) {
      return true;
    }
    return mode.value != _storedMode.value;
  }.mount(this);

  int _loadGeneration = 0;

  late final AppLifecycleListener listener;

  @override
  void onInit() {
    super.onInit();
    listener = .new(
      onResume: () {
        if (_loadError.value != null || applications.isEmpty) {
          loadApplications();
        }
      },
    );
    loadApplications();
  }

  @override
  void onReCreate() {
    // Runs inside whatever read triggered the recreate (usually a build), so
    // defer: loadApplications notifies `_loading` synchronously.
    scheduleMicrotask(loadApplications);
  }

  Future<void> loadApplications() async {
    final generation = ++_loadGeneration;
    _loading.value = true;
    _loadError.value = null;

    if (!Platform.isAndroid) {
      if (generation != _loadGeneration) return;
      _loading.value = false;
      _loadError.value = 'Application routing is available on Android only.';
      return;
    }

    try {
      final result = await InstallApps.getInstalledApps(
        includeSystemApps: true,
      );

      if (generation != _loadGeneration) return;
      _applications.value = result.toList();
    } catch (e, s) {
      Log.e('load installed applications failed: $e\n$s');
      if (generation != _loadGeneration) return;
      _loadError.value = 'Could not load installed applications.';
    }
    if (generation != _loadGeneration) return;
    _loading.value = false;
  }

  /// The list the current [mode] edits, `null` when no list is active.
  AList<String>? get _activeList {
    return switch (mode.value) {
      .none => null,
      .blackList => blackList,
      .whiteList => whiteList,
    };
  }

  void selectAll() {
    final list = _activeList;
    if (list == null) return;
    final newList = {
      ...list.value,
      ...visibleApplications.map((e) => e.packageName),
    }.toList()..sort();
    list.value = newList;
  }

  void saveAndReload() {
    if (!hasChanged.value) return;
    SettingsHive.allowApplications.value = whiteList.value.toList();
    SettingsHive.disAllowApplications.value = blackList.value.toList();
    SettingsHive.applicationListMode.value = mode.value;

    final controller = ClashController.provider.get(ref);
    controller.restart().catchError((Object e, StackTrace s) {
      Log.e('restart clash after application list change failed: $e\n$s');
    });
  }

  bool get _clearable {
    if (searchText.trim().isNotEmpty) return false;
    final all = applications;
    if (all.isEmpty) return false;
    return visibleApplications.length == all.length;
  }

  void removeSelectApps() {
    final list = _activeList;
    if (list == null) return;
    if (_clearable) {
      list.clear();
      return;
    }
    final removed = visibleApplications.map((e) => e.packageName).toSet();
    list.removeWhere(removed.contains);
    list.sort();
  }

  void setShowSystemApps(bool value) {
    if (showSystemApps.value == value) return;
    showSystemApps.value = value;
  }

  void setSearchText(String value) {
    _searchText.value = value;
  }

  void switchMode(ApplicationListMode mode) {
    this.mode.value = mode;
  }

  void toggleApplication(String packageName) {
    final list = _activeList;
    if (list == null) return;
    if (list.contains(packageName)) {
      list.remove(packageName);
    } else {
      list.add(packageName);
    }
  }

  @override
  void onDispose() {
    _loadGeneration++;
    listener.dispose();
    super.onDispose();
  }
}
