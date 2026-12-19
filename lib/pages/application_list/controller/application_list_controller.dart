import 'dart:async';
import 'dart:io' show Platform;

import 'package:clashy/pages/home/controller/clash_controller.dart';
import 'package:common/common.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_nop/flutter_nop.dart';
import 'package:install_apps/install_apps.dart';
import 'package:nop/nop.dart';

class ApplicationListController extends ProviderBase {
  new();
  static final provider = PageInstanceCreator<ApplicationListController>(
    () => ApplicationListController(),
  );

  final _applications = <InstalledApplication>[].val;
  List<InstalledApplication> get applications => _applications.value;

  // Cached once: reading `SettingsHive.x.value` builds a fresh weak ref on the
  // shared storage notifier on every call, and [hasChanged] recomputes on each
  // list mutation.
  final _storedWhiteList = SettingsHive.allowApplications.val;
  final _storedBlackList = SettingsHive.disAllowApplications.val;
  final _storedMode = SettingsHive.applicationListMode.val;

  late final AList<String> whiteList = _storedWhiteList.value
      .toList()
      .val
      .aList;
  late final AList<String> blackList = _storedBlackList.value
      .toList()
      .val
      .aList;
  late final mode = _storedMode.value.val;

  final showSystemApps = false.val;
  final showNoInternetApps = false.val;

  late final _isSelectedAll = ((Ref ref) {
    final selected = _selectedPackages.watchRef(ref);
    if (selected.isEmpty) {
      return false;
    }
    final visible = _filteredApplications.watchRef(ref);
    if (visible.isEmpty) {
      return false;
    }
    return visible.every((e) => selected.contains(e.packageName));
  }).val;

  bool get isSelectedAll => _isSelectedAll.value;
  NotifierRef<bool> get isSelectedAllRaw => _isSelectedAll;

  late final _selectedPackages = ((Ref ref) {
    final v = mode.watchRef(ref);
    return switch (v) {
      .none => const <String>{},
      .blackList => Set<String>.unmodifiable(blackList.watchRef(ref)),
      .whiteList => Set<String>.unmodifiable(whiteList.watchRef(ref)),
    };
  }).val;

  Set<String> get selectedPackages => _selectedPackages.value;

  /// Node for the selected set, read by widgets that `watch(context)`.
  NotifierRef<Set<String>> get selectedPackagesRaw => _selectedPackages;

  late final _filteredApplications = ((Ref ref) {
    final query = _searchText.watchRef(ref).trim().toLowerCase();
    final showSys = showSystemApps.watchRef(ref);
    final showNo = showNoInternetApps.watchRef(ref);
    final apps = _applications.watchRef(ref);
    final isEmpty = query.isEmpty;

    return apps.where((application) {
      if (!showSys && application.systemApp) return false;
      if (!showNo && !application.hasInternetPermission) {
        return false;
      }
      return isEmpty ||
          application.appNameLow.contains(query) ||
          application.packageNameLow.contains(query);
    }).toList();
  }).val;

  List<InstalledApplication> get visibleApplications =>
      _filteredApplications.value;

  /// Node for the filtered result, read by widgets that `watch(context)`.
  NotifierRef<List<InstalledApplication>> get visibleApplicationsRaw =>
      _filteredApplications;

  final _loading = true.val;
  bool get loading => _loading.value;
  AV<bool> get loadingRaw => _loading;

  final _searchText = ''.val;
  String get searchText => _searchText.value;

  final AV<String?> _loadError = .new(null);
  String? get loadError => _loadError.value;
  AV<String?> get loadErrorRaw => _loadError;

  late final hasChanged = ((Ref ref) {
    if (!equal.equals(
      _storedBlackList.watchRef(ref),
      blackList.watchRef(ref),
    )) {
      return true;
    }
    if (!equal.equals(
      _storedWhiteList.watchRef(ref),
      whiteList.watchRef(ref),
    )) {
      return true;
    }
    return mode.watchRef(ref) != _storedMode.watchRef(ref);
  }).val;

  int _loadGeneration = 0;

  late final AppLifecycleListener listener;

  @override
  void onInit() {
    super.onInit();
    listener = .new(
      onResume: () {
        if (_loadError.value != null || applications.length < 2) {
          loadApplications();
        }
      },
    );
    loadApplications();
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

    final controller = ClashController.provider.watchProvider(this);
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
