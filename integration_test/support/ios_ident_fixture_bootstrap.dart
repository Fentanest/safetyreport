import 'dart:async';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

/// Native foreground/view initialization finishes before testWidgets samples
/// its semantics-handle baseline. No sleeps or accessibility-check overrides.
Future<void> waitForIosIdentFixtureView() async {
  final binding = WidgetsBinding.instance;
  final live = binding as LiveTestWidgetsFlutterBinding;
  final previousPolicy = live.framePolicy;
  live.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  final observer = _Foreground();
  binding.addObserver(observer);
  try {
    if (binding.lifecycleState != AppLifecycleState.resumed) {
      await observer.resumed.future;
    }
    runApp(const SizedBox());
    await binding.waitUntilFirstFrameRasterized;
    await binding.endOfFrame;
  } finally {
    live.framePolicy = previousPolicy;
    binding.removeObserver(observer);
  }
}

class _Foreground extends WidgetsBindingObserver {
  final resumed = Completer<void>();
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !resumed.isCompleted) {
      resumed.complete();
    }
  }
}
