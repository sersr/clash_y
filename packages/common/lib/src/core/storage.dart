import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_nop/flutter_nop.dart';
import 'package:hive_ce/hive.dart';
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

  void refresh() {
    final cache = _storage.value(this, key: this) as StorageValue<D>?;
    target.readLate<D>(key, _transform, notifier: cache);
  }

  static final _storage = InstanceCreatorParams<StorageValue, StorageEnum>(
    (ref) => ref.params._getVal(),
  );

  StorageValue<D> get val => valOwner();

  D watch(BuildContext context) {
    return _storage.watch(context, this, key: this).watch(context);
  }

  StorageValue<D> valOwner() {
    return _storage.ref(this, key: this) as StorageValue<D>;
  }

  StorageValue<D> _getVal() {
    return target.readLate<D>(key, _transform);
  }

  dynamic get key => this;

  StorageTransform _transform() => transform;

  StorageTransform get transform;
}

mixin StorageEnumV<D, T> on StorageEnum<D> {
  StorageValue<D> alArg(T arg) {
    return target.readLate<D>(keyArg(arg), _transform);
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

  StorageValue<T> readLate<T>(
    Object key,
    StorageTransform Function() transform, {
    StorageValue<T>? notifier,
  }) {
    final t = transform();

    final v = _read<T>(key, t) ?? t.defaultValue;
    if (notifier case var n?) {
      n.value = v;
      return n;
    }

    StorageValue<T?> obx;

    if (v != null) {
      obx = StorageValue<T>(v);
    } else {
      obx = .new(v);
    }
    final Ref ref = .providerRef(
      owner: obx,
      onChanged: () {
        _saveData(key, obx.value);
      },
    );

    obx.hold(ref);

    return obx as StorageValue<T>;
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

class StorageValue<T> extends ValueNotifierRef<T> with StrongNotifierMixin {
  new(super.value);
}
