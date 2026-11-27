// 사용자 원칙(2026-11-08): 막힌 상태를 '앱을 껐다 켜세요'로 덮지 않는다. 회복은 그 자리의 다시 확인·자동 회수가 하고,
// 회복 경로가 없는 곳은 진단 기록을 남긴다. 화면 문구에 앱 재시작 안내가 다시 들어오지 않게 고정한다.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/sharing_recovery_texts.dart';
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

/// 사용자가 "앱을 껐다 켜라"는 내용임을 알고 승인한 문장만 **문장 전체·그 파일**로 허용한다(파일·패턴 단위 허용 0).
/// 한 글자라도 바뀌거나, 같은 문장이 다른 파일에 생기거나, 다른 재시작 안내가 생기면 실패한다.
const _approvedRestartSentences = <({String path, String sentence, String decision})>[
  // D273 첫 문구(자동 복구 안내). 재시작으로 때우는 안내가 아니다: 새 프로세스가 실제로 답을 바꾸는 두 경우에만
  // 보인다 — lib/services/community_auth_service.dart `controlRecoveryNotice`의
  // `ControlRecoveryWaitKind.nativePhase`(native 계획이 이 실행이 답하지 않는 단계, 새 프로세스의 observe가 이어감:
  // lib/community/auth/recovery/control_recovery_source.dart run() 첫 분기·`_nativeOutcome`)와
  // `ControlRecoveryWaitKind.engineLease`(이 엔진의 원천 I/O 등록 없음 → 새 프로세스가 다시 등록:
  // `RecoverySourceIoUnregistered`). 거절·원 의무 대기·native 대기에는 나오지 않는다(auth_startup_wait_test가 값으로 고정).
  (
    path: 'lib/community/sharing_recovery_texts.dart',
    sentence: '공유를 다시 준비하지 못했어요. 앱을 완전히 종료한 뒤 다시 열어 주세요. 휴대폰에 저장된 신고는 지우지 마세요.',
    decision: 'D273',
  ),
  // D306 넷째 문구(공유 새로 시작 확인 뒤). 재시작이 설계상 필요한 단계다: 확인한 프로세스에서는 아무것도 옮기지 않고
  // 다음 cold start의 main() 단계가 다시 판정·이동한다(설계 v4 §2.3·§2.7, case 51). 총괄이 이 점을 따로 설명했고
  // 사용자가 그대로 승인했다(decisions.md D306).
  (
    path: 'lib/widgets/sharing_restart_notice.dart',
    sentence:
        '앱을 완전히 종료한 뒤 다시 열면 새로 시작돼요. 그다음 지도 탭에서 카카오로 로그인하고 공유를 다시 시작해 주세요.',
    decision: 'D306',
  ),
];

// Single- or double-quoted string literal on one line (the approved sentences contain neither quote).
final _literal = RegExp('\'([^\'\\\\]*)\'|"([^"\\\\]*)"');

/// [files] (경로 → 줄들)에서 재시작 안내를 찾는다. 승인 문장은 그 파일에서, 줄의 문자열 하나가 문장 전체와
/// 글자 그대로 같을 때만 허용한다.
List<String> restartAdviceHits(Map<String, List<String>> files) {
  final hits = <String>[];
  files.forEach((path, lines) {
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i].trimLeft();
      if (line.startsWith('//')) continue;
      final literals = [
        for (final m in _literal.allMatches(line)) m.group(1) ?? m.group(2)!,
      ];
      final approved = literals.any(
        (l) => _approvedRestartSentences.any(
          (a) => a.path == path && a.sentence == l,
        ),
      );
      for (final phrase in _restartAdvice) {
        if (!line.contains(phrase)) continue;
        // 승인 문장 줄이라도 승인 문장 밖에 다른 재시작 안내가 있으면 실패한다.
        final outside = literals
            .where(
              (l) => !_approvedRestartSentences.any(
                (a) => a.path == path && a.sentence == l,
              ),
            )
            .any((l) => l.contains(phrase));
        if (!approved || outside) hits.add('$path:${i + 1}: $phrase');
      }
    }
  });
  return hits;
}

Map<String, List<String>> _libFiles() => {
  for (final f in Directory('lib').listSync(recursive: true).whereType<File>())
    if (f.path.endsWith('.dart')) f.path: f.readAsLinesSync(),
};

void main() {
  test(
    'no user-facing string in lib/ tells the user to restart the app (approved sentences aside)',
    () {
      expect(restartAdviceHits(_libFiles()), isEmpty);
    },
  );

  test(
    'each approved sentence is the approved text and stays where it was approved',
    () {
      expect(controlRestartNeededText, _approvedRestartSentences[0].sentence);
      final files = _libFiles();
      for (final a in _approvedRestartSentences) {
        final lines = files[a.path];
        expect(lines, isNotNull, reason: a.path);
        final count = lines!
            .where(
              (l) => _literal
                  .allMatches(l)
                  .any((m) => (m.group(1) ?? m.group(2)) == a.sentence),
            )
            .length;
        expect(count, 1, reason: '${a.decision} ${a.path}');
      }
    },
  );

  test('mutations: the allowance is per sentence and per file', () {
    final a = _approvedRestartSentences[0];
    // 승인 문장을 한 글자 바꾸면 실패.
    final changed = a.sentence.replaceFirst('주세요.', '주세요!');
    expect(
      restartAdviceHits({
        a.path: ["const x = '$changed';"],
      }),
      isNotEmpty,
    );
    // 같은 문장이라도 다른 파일이면 실패.
    expect(
      restartAdviceHits({
        'lib/widgets/other.dart': ["const x = '${a.sentence}';"],
      }),
      isNotEmpty,
    );
    // 다른 파일의 새 재시작 안내는 실패.
    expect(
      restartAdviceHits({
        'lib/widgets/other.dart': ["const x = '앱을 다시 실행해 주세요.';"],
      }),
      isNotEmpty,
    );
    // 승인 문장 줄에 덧붙인 다른 재시작 안내도 실패.
    expect(
      restartAdviceHits({
        a.path: ["f('${a.sentence}', '앱을 다시 실행해 주세요.');"],
      }),
      isNotEmpty,
    );
    // 승인 문장 그대로는 통과.
    expect(
      restartAdviceHits({
        a.path: ["const x = '${a.sentence}';"],
      }),
      isEmpty,
    );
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
