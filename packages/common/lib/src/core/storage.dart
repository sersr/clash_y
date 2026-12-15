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

  void refresh({Object? arg}) {
    final item = StorageValue.provider.value((this, arg));
    item?.reset();
  }

  D watch(BuildContext context, {Object? arg}) {
    return StorageValue.provider.watch(context, (this, arg)).watch(context);
  }

  D read({Object? arg}) {
    return StorageValue.provider.ref((this, arg)).value;
  }

  void setValue(D value, {Object? arg}) {
    StorageValue.provider.ref((this, arg)).value = value;
  }

  StorageValue<D> get val {
    return StorageValue.provider.ref((this, null)) as StorageValue<D>;
  }

  StorageValue<D> valArg(Object? arg) {
    return StorageValue.provider.ref((this, arg)) as StorageValue<D>;
  }

  StorageValue<D> _create(Object? arg) {
    return .arg(this, arg);
  }

  D _getValue(Object? arg) {
    final t = _transform();
    return target._read<D>(keyArg(arg), t) ?? t.defaultValue;
  }

  Object keyArg(Object? arg) => key;

  Future<void> _saveValue(D? value) {
    return target._saveData(key, value);
  }

  dynamic get key => this;

  StorageTransform _transform() => transform;

  StorageTransform get transform;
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

class StorageValue<D>
    with
        RefListenableMixin,
        RefNodeMixin<ProviderRef>,
        NotifierRefMixin,
        ValueListenableRefMixin<D>,
        StrongNotifierMixin {
  new arg(this.storageItem, this.arg) {
    watch(_ref);
  }

  late final Ref _ref = .providerRef(onChanged: _onChanged, owner: this);

  final Object? arg;
  final StorageEnum<D> storageItem;

  static final provider =
      InstanceCreatorParams<StorageValue, (StorageEnum, Object?)>.withoutRef((
        params,
      ) {
        final (target, arg) = params;
        return target._create(arg);
      });

  late D _value = _read;
  D get _read => storageItem._getValue(arg);

  @override
  set value(D value) {
    if (_read == value) return;
    _value = value;
    notifyListeners();
  }

  Future<void>? _future;
  Future<void>? get future => _future;

  void _onChanged() {
    _future = storageItem._saveValue(value);
  }

  @override
  D readValue() {
    return _value;
  }

  void reset() {
    value = _read;
  }

  @override
  void dispose() {
    _ref.dispose();
    super.dispose();
  }
}
