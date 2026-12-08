export 'package:nativeapi_flutter/nativeapi_flutter.dart';
export 'package:nativeapi_flutter/windowing.dart';

import 'dart:ui';

import 'package:common/multi_window.dart'; // DisplayManager

/// 把上次保存的窗口矩形夹到当前实际可用的屏幕工作区内
Rect clampToScreen(Rect saved, {Size minSize = const Size(432, 400)}) {
  final works = [
    for (final d in DisplayManager.instance.getAll()) d.workArea.toRect(),
  ];

  Rect? target;
  for (final r in works) {
    if (r.contains(saved.center)) {
      target = r;
      break;
    } // 保存位置在哪块屏就用哪块
  }
  target ??= DisplayManager.instance
      .getPrimary()
      ?.workArea
      .toRect(); // 屏被拔了就回主屏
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
