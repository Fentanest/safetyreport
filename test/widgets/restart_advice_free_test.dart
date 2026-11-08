// 사용자 원칙(2026-11-08): 막힌 상태를 '앱을 껐다 켜세요'로 덮지 않는다. 회복은 그 자리의 다시 확인·자동 회수가 하고,
// 회복 경로가 없는 곳은 진단 기록을 남긴다. 화면 문구에 앱 재시작 안내가 다시 들어오지 않게 고정한다.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/main.dart';
import 'package:safetyreport/screens/rebuild_prepare_failure_screen.dart';
import 'package:safetyreport/screens/secure_storage_recovery_screen.dart';
import 'package:safetyreport/services/db_failure.dart';
import 'package:safetyreport/services/file_storage.dart'
    show DatabaseStorageBusy;
import 'package:safetyreport/services/secure_storage_migration.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Locked extends DatabaseException {
  _Locked() : super('database is locked');
  @override
  int? getResultCode() => 5;
  @override
  Object? get result => null;
}

const _restartAdvice = [
  '종료한 뒤 다시 열어',
  '완전히 종료한 뒤',
  '앱을 다시 실행',
  '앱을 다시 열어',
  '껐다',
  '재시작해',
];

void main() {
  test('no user-facing string in lib/ tells the user to restart the app', () {
    final hits = <String>[];
    for (final f in Directory(
      'lib',
    ).listSync(recursive: true).whereType<File>()) {
      if (!f.path.endsWith('.dart')) continue;
      final lines = f.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        final line = lines[i].trimLeft();
        if (line.startsWith('//')) continue;
        for (final phrase in _restartAdvice) {
          if (line.contains(phrase)) hits.add('${f.path}:${i + 1}: $phrase');
        }
      }
    }
    expect(hits, isEmpty);
  });

  test('plain causes for the startup check, never a restart', () {
    expect(plainDbFailureCause(_Locked()), '다른 작업이 신고 내용을 쓰고 있어요.');
    expect(
      plainDbFailureCause(const DatabaseStorageBusy()),
      '지금은 자료를 사용 중이에요.',
    );
    expect(
      plainDbFailureCause(const FileSystemException('x', '/data/user/0/p/x')),
      '신고 내용 파일을 읽거나 쓰지 못했어요.',
    );
    expect(
      plainDbFailureCause(const FormatException('j')),
      '신고 내용 복구 기록을 읽지 못했어요.',
    );
    expect(plainDbFailureCause(StateError('x')), '알 수 없는 문제로 확인하지 못했어요.');
    expect(
      describeDbFailure(StateError('x'), includeDetails: false),
      '알 수 없는 문제로 확인하지 못했어요. 다시 시도해 주세요.',
    );
    for (final kind in DbFailureKind.values) {
      final text = RebuildPrepareFailureScreen.messageFor(kind, cause: '원인');
      for (final phrase in _restartAdvice) {
        expect(text, isNot(contains(phrase)), reason: '$kind');
      }
    }
  });

  for (final (name, first, cause) in [
    ('locked', _Locked() as Object, '다른 작업이 신고 내용을 쓰고 있어'),
    (
      'other',
      const FileSystemException('x') as Object,
      '신고 내용 파일을 읽거나 쓰지 못했어요.',
    ),
  ]) {
    testWidgets(
      'startup check ($name): plain cause, and 다시 확인 really re-decides',
      (t) async {
        var calls = 0, done = 0;
        await t.pumpWidget(
          MaterialApp(
            home: StandaloneRebuildGate(
              lockRetryDelay: Duration.zero,
              prepare: () async {
                calls++;
                // locked waits and re-decides once by itself; other does not.
                if (calls <= (name == 'locked' ? 2 : 1)) throw first;
                return null;
              },
              onDone: () => done++,
            ),
          ),
        );
        await t.pumpAndSettle();
        expect(find.byKey(const Key('rebuildPrepareRetry')), findsOneWidget);
        final message = t
            .widget<Text>(find.byKey(const Key('rebuildPrepareMessage')))
            .data!;
        expect(message, contains(cause));
        expect(message, contains('다시 확인'));
        expect(find.text('다시 확인'), findsOneWidget);
        final before = calls;
        await t.tap(find.byKey(const Key('rebuildPrepareRetry')));
        for (var i = 0; i < 3; i++) {
          await t.pump();
        }
        expect(calls, greaterThan(before), reason: '같은 화면에서 실제로 다시 판정');
        expect(done, 1);
        expect(find.byKey(const Key('rebuildPrepareRetry')), findsNothing);
      },
    );
  }

  testWidgets(
    'secure storage read failure: 다시 확인 re-checks in place (no reopen advice)',
    (t) async {
      var recovered = 0;
      final answers = [
        SecureStorageReadiness.unavailable,
        SecureStorageReadiness.ready,
      ];
      await t.pumpWidget(
        SecureStorageRecoveryApp(
          recheck: () async => answers.removeAt(0),
          onRecovered: () async => recovered++,
        ),
      );
      await t.pumpAndSettle();
      expect(find.textContaining('다시 열어'), findsNothing);
      await t.tap(find.byKey(const Key('secureStorageRecheck')));
      await t.pumpAndSettle();
      expect(find.textContaining('아직 저장된 정보를 읽지 못했어요'), findsOneWidget);
      expect(recovered, 0);
      await t.tap(find.byKey(const Key('secureStorageRecheck')));
      await t.pumpAndSettle();
      expect(recovered, 1);
    },
  );
}
