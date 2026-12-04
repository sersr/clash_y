import 'dart:async';
import 'dart:collection';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nop/utils.dart';

typedef ScreenLayout = double? Function(ScreenDetails details);
typedef ScreenDetails = ({Size size, double devicePixelRatio});

mixin ScreenAdapterBinding on WidgetsBinding {
  ScreenLayout? _screenLayout;
  set screenLayout(ScreenLayout? v) {
    _screenLayout = v;
    Log.w('layout changed.');
    handleMetricsChanged();
  }

  /// [GestureBinding]
  @override
  void initInstances() {
    super.initInstances();

    platformDispatcher.onPointerDataPacket = _handlePointerDataPacket;
  }

  @override
  void unlocked() {
    super.unlocked();
    _flushPointerEventQueue();
  }

  final Queue<PointerEvent> _pendingPointerEvents = Queue<PointerEvent>();

  void _handlePointerDataPacket(ui.PointerDataPacket packet) {
    // We convert pointer data to logical pixels so that e.g. the touch slop can be
    // defined in a device-independent manner.
    try {
      _pendingPointerEvents.addAll(
        PointerEventConverter.expand(packet.data, _devicePixelRatioForView),
      );
      if (!locked) {
        _flushPointerEventQueue();
      }
    } catch (error, stack) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stack,
          library: 'gestures library',
          context: ErrorDescription('while handling a pointer data packet'),
        ),
      );
    }
  }

  double? _devicePixelRatioForView(int viewId) {
    final newPixelRatio = _screens[viewId];
    if (newPixelRatio case var d?) {
      return d;
    }
    _screens.removeWhere((id, _) => platformDispatcher.view(id: id) == null);
    return platformDispatcher.view(id: viewId)?.devicePixelRatio;
  }

  @override
  void cancelPointer(int pointer) {
    if (_pendingPointerEvents.isEmpty && !locked) {
      scheduleMicrotask(_flushPointerEventQueue);
    }
    _pendingPointerEvents.addFirst(PointerCancelEvent(pointer: pointer));
  }

  void _flushPointerEventQueue() {
    assert(!locked);

    while (_pendingPointerEvents.isNotEmpty) {
      handlePointerEvent(_pendingPointerEvents.removeFirst());
    }
  }

  /// [GestureBinding] -- end

  // Iphone Duo 展开
  // const duoE = 0.70;
  // Iphone duo 折叠
  // const duoS = 0.68;
  // 通用比例
  // const custom = 0.45;
  double? _screen(ScreenDetails details) {
    if (_screenLayout case var s?) {
      return s(details);
    }

    // Size? newSize = switch (details.size.shortestSide) {
    //   <= 150 => null,
    //   <= 600 => .new(402, 874),
    //   _ => null,
    // };

    // if (details.size.width > details.size.height && newSize != null) {
    //   newSize = newSize.flipped;
    // }

    var newPixelRatio = details.devicePixelRatio;

    switch (defaultTargetPlatform) {
      case TargetPlatform.linux:
      case TargetPlatform.macOS:
      case TargetPlatform.windows:
        newPixelRatio = newPixelRatio * 0.9;
      case .iOS || .android || .fuchsia:
        const designShort = 402.0;
        final ratio = (details.size.shortestSide / designShort).clamp(
          0.92,
          1.12,
        );
        newPixelRatio = details.devicePixelRatio / ratio; // 逻辑短边 = 真实短边 × ratio

      // case _:
    }

    return newPixelRatio;
  }

  final _screens = <int, double>{};

  double? getPixelRatio(ui.Display? display) {
    if (display == null) return null;

    final physicalSize = display.size;
    final devicePixelRatio = display.devicePixelRatio;
    final size = physicalSize / devicePixelRatio;
    return _screen((size: size, devicePixelRatio: devicePixelRatio));
  }

  @override
  ViewConfiguration createViewConfigurationFor(RenderView renderView) {
    final newPixelRatio = getPixelRatio(renderView.flutterView.display);
    if (newPixelRatio == null) {
      return ViewConfiguration.fromView(renderView.flutterView);
    }
    _screens[renderView.flutterView.viewId] = newPixelRatio;

    final physicalConstraints = BoxConstraints.fromViewConstraints(
      renderView.flutterView.physicalConstraints,
    );

    return .new(
      physicalConstraints: physicalConstraints,
      logicalConstraints: physicalConstraints / newPixelRatio,
      devicePixelRatio: newPixelRatio,
    );
  }
}

final class MyFlutterBinding extends WidgetsFlutterBinding
    with ScreenAdapterBinding {
  MyFlutterBinding._() {
    _instance = this;
  }

  static MyFlutterBinding? _instance;
  static MyFlutterBinding get instance => BindingBase.checkInstance(_instance);
  static WidgetsBinding ensureInitialized() {
    if (_instance == null) {
      MyFlutterBinding._();
    }
    return WidgetsBinding.instance;
  }
}
