import 'dart:async';

import 'package:common/common.dart';
import 'package:common/src/core/net.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nop/nop.dart';

void main() {
  test('retry dio', () async {
    final dio = Dio();
    final r = RetryInterceptor.test(retryClient: Dio());
    dio.interceptors.add(r);

    final data = DataStatusScope.idle();

    Timer? nt;
    final timer = Timer.periodic(.new(seconds: 1), (x) {
      final task = r.tasks.firstOrNull;
      if (task != null && nt == null) {
        nt = Timer(.new(seconds: 2), () => data.success('skip'));
      }
      Log.w('data: ${data.scope.runtimeType}');
    });

    try {
      await data.load(() => dio.get("https://example.com/"));
    } catch (_) {}
    Log.w('data: ${data.scope.data}');
    timer.cancel();
  });
}
