export 'package:nativeapi_flutter/nativeapi_flutter.dart';
export 'package:nativeapi_flutter/windowing.dart';

import 'dart:ui';

import 'package:common/multi_window.dart'; // DisplayManager

/// Clamps the previously saved window rectangle to the currently available screen work area
Rect clampToScreen(Rect saved, {Size minSize = const Size(432, 400)}) {
  final works = [
    for (final d in DisplayManager.instance.getAll()) d.workArea.toRect(),
  ];

  Rect? target;
  for (final r in works) {
    if (r.contains(saved.center)) {
      target = r;
      break;
    } // use whichever screen the saved position belongs to
  }
  target ??= DisplayManager.instance
      .getPrimary()
      ?.workArea
      .toRect(); // fall back to the primary screen if that screen was unplugged
  if (target == null) return saved;

  final size = Size(
    saved.width.clamp(minSize.width, target.width),
    saved.height.clamp(minSize.height, target.height),
  );
  return Rect.fromLTWH(
    saved.left.clamp(target.left, target.right - size.width),
    saved.top.clamp(target.top, target.bottom - size.height),
    size.width,
    size.height,
  );
}
