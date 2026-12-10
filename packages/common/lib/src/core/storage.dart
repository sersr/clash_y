import 'dart:convert';

import 'package:flutter_nop/flutter_nop.dart';
import 'package:hive_ce/hive.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nop/utils.dart';

final class StorageTransform {
  final Function fn;
  final dynamic defaultValue;

  const new(this.fn, [this.defaultValue]);
  const new base([this.defaultValue]) : fn = _base;

  static StorageTransform list<E>([List<E>? defaultValue]) {
    return .new(_list<E>, defaultValue);
  }

  static List<E> Function(List list) listDy<E>(Function fn) =>
      (List list) => list.map((e) => fn(e) as E).toList();

  static StorageTransform map<K, E>(Function fn, [Map<K, E>? defaultValue]) {
    return .new(
      (Map map) => map.map<K, E>((k, v) => MapEntry(k, fn(v))),
      defaultValue,
    );
  }

  static dynamic _base(dynamic v) => v;
  static List<E> _list<E>(List v) => v.cast();
}

mixin StorageMixinEnumBox on Enum {
  Box get box => Hive.box(name);
}

mixin StorageMixinHive on StorageMixin {
  Box get box;
  @override
  Future<void> delete(Object key) {
    return box.delete(_keyStr(key));
  }

  @override
  dynamic get(Object key) {
    return box.get(_keyStr(key));
  }

  @override
  Future<void> put(Object key, dynamic data) {
    return box.put(_keyStr(key), data);
  }

  String _keyStr(Object key) {
    return switch (key) {
      String v => v,
      Enum v => v.name,
      var v => v.toString(),
    };
  }
}

mixin StorageEnum<D> on Enum {
  StorageMixin get target;
  D get value => val.value;
  set value(D v) => val.value = v;

  D get(Ref ref) => valOwner(ref).value;

  void setValue(Ref? ref, D value) {
    valOwner(ref).value = value;
  }

  void refresh() {
    final cache = _storage.value(key: this) as StrongValueNotifier<D>?;
    target.readLate<D>(key, _transform, notifier: cache)
        as AutoValueNotifier<D>;
  }

  static final _storage =
      InstanceCreatorParams<StrongValueNotifier, StorageEnum>(
        (ref) => ref.params._getVal(),
      );

  AutoValueNotifier<D> get val => valOwner();

  AutoValueNotifier<D> valOwner([Ref? ref]) {
    return .new(
      _storage.ref(this, ref: ref, key: this) as StrongValueNotifier<D>,
    );
  }

  StrongValueNotifier<D> _getVal() {
    return target.readLate<D>(key, _transform) as StrongValueNotifier<D>;
  }

  dynamic get key => this;

  StorageTransform _transform() => transform;

  StorageTransform get transform;
}

mixin StorageEnumV<D, T> on StorageEnum<D> {
  AutoValueNotifier<D> alArg(T arg) {
    return target.readLate<D>(keyArg(arg), _transform) as AutoValueNotifier<D>;
  }

  Object keyArg(T arg) => key;
}

mixin StorageMixin {
  dynamic get(Object key);
  Future<void> delete(Object key);
  Future<void> put(Object key, dynamic data);

  static T? wrapSync<T>(T? Function() body) {
    try {
      return body();
    } catch (e) {
      Log.w(e);
    }
    return null;
  }

  StrongValueNotifier<T?> readLate<T>(
    Object key,
    StorageTransform Function() transform, {
    StrongValueNotifier<T?>? notifier,
  }) {
    final t = transform();

    final v = _read<T>(key, t) ?? t.defaultValue;
    if (notifier case var n?) {
      n.value = v;
      return n;
    }

    StrongValueNotifier<T?> obx;
    if (v != null) {
      obx = StrongValueNotifier<T>(v);
    } else {
      obx = .new(v);
    }

    obx.addListener(() {
      _saveData(key, obx.value);
    });

    return obx;
  }

  T? _read<T>(Object key, StorageTransform transform) {
    return wrapSync(() {
      final data = get(key);
      if (data == null) {
        return null;
      }

      return transform.fn(jsonDecode(data));
    });
  }

  Future<void> _saveData<T>(Object key, T? data) async {
    if (data == null) {
      return delete(key);
    }

    try {
      final jsonData = jsonEncode(data);
      await put(key, jsonData);
    } catch (e) {
      Log.e(e);
    }
  }
}

extension AutoWrapxExt<D extends Object?> on ValueNotifier<D> {
  AutoValueNotifier<D> get alx {
    return .new(this);
  }
}

class StrongxValueNotifier<T extends Object?> extends ValueNotifier<T> {
  new(super._value);

  final _strongList = <Object>{};

  void addStrong(Object strong) {
    if (_disposed) return;
    _strongList.add(strong);
    final s = StrongxValueNotifier('11');
    s.al;
  }

  var _disposed = false;
  @override
  void dispose() {
    if (!_disposed) {
      _disposed = true;
      _strongList.clear();
    }
    super.dispose();
  }
}
