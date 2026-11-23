"""Original S1 assertions, isolated entry selection, and complete ordinary/widget result observation."""
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
subprocess.run([sys.executable, str(ROOT / 'tool/ios_s1/generate_storage_suite.py')], cwd=ROOT, check=True)
entry = ROOT / 'integration_test/.generated_ios_s1/ident_regression_test.dart'
entry.write_text(r'''// Generated test entry only. Ordinary test() and testWidgets() are both observed.
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
// Debug fixture runner only, pinned by pubspec.lock. No production import.
import 'package:test_api/src/backend/invoker.dart';
import 'package:test_api/src/backend/live_test.dart';
import 'main_test.dart' as scenarios;
import '../ios_storage_core_test.dart' as core;
import '../ios_files_test.dart' as files;
import '../support/ios_ident_fixture_bootstrap.dart';

String selectedSuite() {
  final getenv = DynamicLibrary.process().lookupFunction<Pointer<Utf8> Function(Pointer<Utf8>), Pointer<Utf8> Function(Pointer<Utf8>)>('getenv');
  final key = 'IOS_IDENT_STORAGE_SUITE'.toNativeUtf8();
  try {
    final value = getenv(key);
    if (value == nullptr) throw StateError('fixture suite is required');
    return value.toDartString();
  } finally { calloc.free(key); }
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final suite = selectedSuite();
  setUpAll(waitForIosIdentFixtureView);
  final live = <LiveTest>[];
  final completed = <Future<void>>[];
  final errors = <String, List<String>>{};
  setUp(() {
    final current = Invoker.current!.liveTest;
    live.add(current);
    current.onError.listen((error) => errors.putIfAbsent(current.test.name, () => []).add(error.error.toString()));
    completed.add(current.onComplete.then<void>((_) {}));
  });
  switch (suite) {
    case 'core': group('S1 core', core.main);
    case 'scenarios': group('S1 original scenarios', scenarios.main);
    case 'files': group('S5 files', files.main);
    default: throw StateError('unknown fixture suite');
  }
  tearDownAll(() async {
    await Future.wait(completed);
    final failed = <String>[
      for (final test in live)
        if (test.state.result.name != 'success') test.test.name,
      for (final result in binding.results.entries)
        if (result.value != 'success' && !live.any((test) => test.test.name == result.key)) result.key,
    ];
    final support = await getApplicationSupportDirectory();
    await File('${support.path}/ios-ident-storage-$suite-complete.json').writeAsString(jsonEncode({
      'suite': suite, 'passed': failed.isEmpty, 'tests': live.length,
      'failed': failed, 'errors': errors, 'widget_errors': {for (final failure in binding.failureMethodsDetails) failure.methodName: failure.details},
      'results': [for (var i = 0; i < live.length; i++) {'index': i, 'name': live[i].test.name, 'result': live[i].state.result.name}],
    }));
  });
}
''')
print('generated isolated S1 scenarios/core/S5 entry; all ordinary/widget LiveTest results observed')
