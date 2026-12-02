import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/rating_service.dart';
import 'package:safetyreport/services/work_log.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('run the pinned checkout producer against the Kotlin writer', () async {
    final env = Platform.environment;
    final command = (jsonDecode(env['D251_BRIDGE']!) as List).cast<String>();
    final process = await Process.start(
      command.first,
      command.sublist(1),
      workingDirectory: env['D251_NATIVE_CWD'],
    );
    final stderr = process.stderr.transform(utf8.decoder).join();
    final replies = StreamIterator(
      process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
    );
    final methods = <String>[];
    Future<dynamic> send(String method, Map args) async {
      methods.add(method);
      process.stdin.writeln(jsonEncode({'method': method, 'args': args}));
      await process.stdin.flush();
      expect(await replies.moveNext(), isTrue, reason: 'native writer stopped');
      return jsonDecode(replies.current)['result'];
    }

    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      WorkLog.channel,
      (call) => send(
        call.method,
        (call.arguments as Map?) ?? const <String, Object?>{},
      ),
    );
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.secureStorageV11Initialized: true,
      AppPrefsKeys.standaloneDemoMode: true,
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standalonePhoneNumber: '01000000000',
    });
    WorkLog.enabledForTest = true;
    try {
      var posts = 0;
      StandaloneApiService.sleepForTest = (_) async {};
      StandaloneApiService.httpClientFactoryForTest = () =>
          MockClient((request) async {
            if (request.url.path.endsWith('/satisfactionstatistics')) {
              expect(request.method, 'POST');
              posts++;
              return http.Response('{}', 400);
            }
            if (request.url.path.contains('/satisfactionstatistics/score/')) {
              return http.Response('{"result":{"STSFDG_SCORE":0}}', 200);
            }
            expect(request.url.path, isIn(['', '/']));
            return http.Response('{}', 200);
          });
      final result = await RatingService.submit(
        appMode: AppMode.standalone,
        selectedReports: [
          Report.fromJson({'ID': '1', '신고번호': 'synthetic'}),
        ],
        score: 5,
        isStandaloneDemo: false,
      );
      expect(posts, greaterThan(0));
      expect(result.failureCount, 1);
      expect(methods.where((m) => m == 'workLogBegin'), hasLength(1));
      expect(methods.where((m) => m == 'workLogFinish'), hasLength(1));
      expect(
        (await SharedPreferences.getInstance()).getString(
          'work_log_writer_failure',
        ),
        isNull,
      );
    } finally {
      messenger.setMockMethodCallHandler(WorkLog.channel, null);
      await process.stdin.close();
      // Drain the final summary before waiting for the child.
      while (await replies.moveNext()) {
        stdout.writeln(replies.current);
      }
      await replies.cancel();
      expect(await process.exitCode, 0, reason: await stderr);
    }
  });
}
