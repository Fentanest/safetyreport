// 이슈 174: hold 를 대기(자동 재시도 가능)와 실제 실패로 가르는 표를 고정한다.
// `wait_state` 가 아니라 failure.source/stage/error/official_failure_kind 를 보고,
// 모르는 코드는 fail-closed 로 실제 실패에 넣는다.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/backfill_store.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/raw_backfill.dart';
import 'package:safetyreport/community/raw_backfill_runtime.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Map<String, dynamic> _hold({
  String? error,
  Map<String, dynamic>? failure,
  String? officialKind,
  int? nextAttemptAt,
}) => {
  'state': 'hold',
  'eligible': true,
  'attempts': 3,
  'error': ?error,
  'failure': ?failure,
  'official_failure_kind': ?officialKind,
  'next_attempt_at': ?nextAttemptAt,
};

Map<String, dynamic> _failure({
  required String stage,
  required String code,
  required String source,
  bool retryable = true,
}) => {'stage': stage, 'code': code, 'source': source, 'retryable': retryable};

/// 서버가 거절한 항목: `wait_state: local_repair` 를 달아도 실제 실패다.
Map<String, dynamic> _serverRejected() => {
  ..._hold(
    error: 'upload_rejected',
    failure: _failure(
      stage: 'upload',
      code: 'upload_rejected',
      source: 'server',
    ),
    nextAttemptAt: 100,
  ),
  'wait_state': 'local_repair',
};

/// 업로드 단계에서 거절된 항목(로컬 판정). stage 가 upload 면 대기 코드여도 실패다.
Map<String, dynamic> _uploadStage({
  required String code,
  String source = 'local',
}) => _hold(
  error: code,
  failure: _failure(stage: 'upload', code: code, source: source),
  nextAttemptAt: 100,
);

Map<String, dynamic> _rawUnavailable() => _hold(
  error: 'raw_unavailable',
  failure: _failure(stage: 'raw', code: 'raw_unavailable', source: 'official'),
  nextAttemptAt: 100,
);

void main() {
  final waiting = <String, Map<String, dynamic>>{
    'no_prior_observation': _hold(
      error: 'no_prior_observation',
      nextAttemptAt: 100,
    ),
    'grant_changed': _hold(error: 'grant_changed', nextAttemptAt: 100),
    'origin_unavailable': _hold(
      error: 'origin_unavailable',
      nextAttemptAt: 100,
    ),
    'raw_unavailable': _rawUnavailable(),
    'raw_missing': _hold(error: 'raw_missing', nextAttemptAt: 100),
    'raw_other': _hold(error: 'raw_corrupt'),
    'transient_network': _hold(error: 'transient_network', nextAttemptAt: 100),
    'transient_timeout': _hold(error: 'transient_timeout'),
    'upload_retry': _hold(error: 'upload_retry', nextAttemptAt: 100),
  };
  final failed = <String, Map<String, dynamic>>{
    'server rejection (wait_state local_repair)': _serverRejected(),
    'server rejection with waiting-looking code': {
      ..._hold(
        error: 'raw_unavailable',
        failure: _failure(
          stage: 'raw',
          code: 'raw_unavailable',
          source: 'server',
        ),
        nextAttemptAt: 100,
      ),
      'wait_state': 'local_repair',
    },
    'upload stage rejection': _uploadStage(code: 'context_mismatch'),
    'upload stage with waiting-looking code': _uploadStage(
      code: 'raw_unavailable',
    ),
    'upload stage oversize': _uploadStage(code: 'oversize'),
    'raw_required server rejection': _hold(error: 'raw_required'),
    'fixed FormatException': _hold(
      error: 'FormatException',
      nextAttemptAt: 100,
    ),
    'fixed StateError': _hold(error: 'StateError'),
    'fixed TypeError': _hold(error: 'TypeError'),
    'iOS item failure': _hold(
      error: 'raw_unavailable',
      officialKind: 'unsupported_host',
      nextAttemptAt: 100,
    ),
    'unknown code': _hold(error: 'mystery_failure'),
    'no code': _hold(),
  };

  test('waiting/failed classification is fixed for every hold type', () {
    for (final entry in waiting.entries) {
      expect(
        isWaitingBackfillHold(entry.value),
        isTrue,
        reason: '${entry.key} should be a waiting hold',
      );
    }
    for (final entry in failed.entries) {
      expect(
        isWaitingBackfillHold(entry.value),
        isFalse,
        reason: '${entry.key} should be a real failure',
      );
    }
  });

  test('server rejection is failed even with wait_state local_repair', () {
    final item = _serverRejected();
    expect(item['wait_state'], 'local_repair');
    expect(isWaitingBackfillHold(item), isFalse);
    expect(isWaitingBackfillHoldCode(item['error'] as String), isFalse);
  });

  test('raw_required is a server rejection code, not a waiting code', () {
    expect(isWaitingBackfillHoldCode('raw_required'), isFalse);
    expect(isWaitingBackfillHold(_hold(error: 'raw_required')), isFalse);
    // 로컬 raw_* 코드는 계속 대기다.
    for (final code in ['raw_unavailable', 'raw_missing', 'raw_corrupt']) {
      expect(isWaitingBackfillHoldCode(code), isTrue, reason: code);
    }
  });

  test('screen-only counts stay out of the stored stats key set', () {
    final summary = summarizeBackfill([
      waiting['no_prior_observation']!,
      failed['server rejection (wait_state local_repair)']!,
    ]);
    expect(summary['waiting_holds'], 1);
    expect(summary['failed_holds'], 1);
    // Publish 는 summary.entries 를 stats 로 복사한다. 화면 전용 키가 여기 섞이면
    // 저장 값 검증(stats 키 집합)이 깨지므로 iteration 에서는 숨긴다.
    expect(summary.keys, isNot(contains('waiting_holds')));
    expect(summary.keys, isNot(contains('failed_holds')));
    expect(
      {for (final e in summary.entries) e.key: e.value}.keys,
      isNot(contains('waiting_holds')),
    );
  });

  group('MemoryBackfillItems', () {
    test(
      'summary splits waiting and failed holds and reports next time',
      () async {
        final items = MemoryBackfillItems();
        await items.reset('run-memory', {
          'A': waiting['no_prior_observation']!,
          'B': waiting['raw_unavailable']!,
          'C': failed['server rejection (wait_state local_repair)']!,
          'D': failed['fixed FormatException']!,
        });
        final summary = await items.summary('run-memory');
        expect(summary['holds'], 4);
        expect(summary['waiting_holds'], 2);
        expect(summary['failed_holds'], 2);
        expect(
          summary['waiting_holds']! + summary['failed_holds']!,
          summary['holds'],
        );
        expect(await items.nextWaitingHoldAt('run-memory'), 100);
      },
    );

    test('nextWaitingHoldAt ignores failed and non-positive times', () async {
      final items = MemoryBackfillItems();
      await items.reset('run-next', {
        'A': _hold(error: 'raw_missing'),
        'B': _hold(error: 'transient_network', nextAttemptAt: 0),
        'C': _hold(error: 'grant_changed', nextAttemptAt: 300),
        'D': _serverRejected(),
        'E': _hold(error: 'raw_corrupt', nextAttemptAt: 200),
      });
      expect(await items.nextWaitingHoldAt('run-next'), 200);
    });
  });

  group('SqliteBackfillItems (real SQLite)', () {
    sqfliteFfiInit();
    late Directory dir;
    late String path;
    late CommunityStore store;
    late SqliteBackfillItems items;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('sr_hold_class_');
      path = '${dir.path}/community.db';
      store = await CommunityStore.open(
        scopeRoot: '$path.scope',
        path: path,
        factory: databaseFactoryFfi,
      );
      items = SqliteBackfillItems(store, () async {});
    });

    tearDown(() async {
      await CommunityStore.closeForTest(path);
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });

    test(
      'summary splits waiting and failed holds and reports next time',
      () async {
        await items.reset('run-sqlite', {
          'A': waiting['no_prior_observation']!,
          'B': waiting['raw_unavailable']!,
          'C': failed['server rejection (wait_state local_repair)']!,
          'D': failed['iOS item failure']!,
        });
        final summary = await items.summary('run-sqlite');
        expect(summary['holds'], 4);
        expect(summary['waiting_holds'], 2);
        expect(summary['failed_holds'], 2);
        expect(
          summary['waiting_holds']! + summary['failed_holds']!,
          summary['holds'],
        );
        expect(await items.nextWaitingHoldAt('run-sqlite'), 100);
      },
    );

    test('nextWaitingHoldAt ignores failed and non-positive times', () async {
      await items.reset('run-next-sqlite', {
        'A': _hold(error: 'raw_missing'),
        'B': _hold(error: 'transient_network', nextAttemptAt: 0),
        'C': _hold(error: 'grant_changed', nextAttemptAt: 300),
        'D': _serverRejected(),
        'E': _hold(error: 'raw_corrupt', nextAttemptAt: 200),
      });
      expect(await items.nextWaitingHoldAt('run-next-sqlite'), 200);
    });

    test('mixed hold types match the memory classification', () async {
      final all = <String, Map<String, dynamic>>{...waiting, ...failed};
      await items.reset('run-all', all);
      final memory = MemoryBackfillItems();
      await memory.reset('run-all', all);
      final sqliteSummary = await items.summary('run-all');
      final memorySummary = await memory.summary('run-all');
      expect(sqliteSummary['holds'], all.length);
      expect(sqliteSummary['waiting_holds'], memorySummary['waiting_holds']);
      expect(sqliteSummary['failed_holds'], memorySummary['failed_holds']);
      expect(sqliteSummary['waiting_holds'], waiting.length);
      expect(sqliteSummary['failed_holds'], failed.length);
    });

    test(
      'display status adds waiting counts but stored marker stays clean',
      () async {
        await items.reset('run-display', {
          'A': _hold(error: 'no_prior_observation', nextAttemptAt: 900),
          'B': _hold(error: 'transient_network', nextAttemptAt: 500),
          'C': _serverRejected(),
        });
        await store.setMeta(
          'raw_backfill',
          jsonEncode({
            'run_id': 'run-display',
            'state': 'holds',
            'stats': {'holds': 3, 'pending': 0, 'queued': 0},
          }),
        );
        final stored = (await RawBackfillRuntime.status(store))!;
        expect((stored['stats'] as Map).containsKey('waiting_holds'), isFalse);
        expect(stored.containsKey('next_hold_at'), isFalse);

        final display = (await RawBackfillRuntime.status(store, true))!;
        final stats = display['stats'] as Map;
        expect(stats['waiting_holds'], 2);
        expect(stats['failed_holds'], 1);
        expect(display['next_hold_at'], 500);
      },
    );

    test(
      'display status SQL failure emits backfill_hold_display_failed and strips partial keys',
      () async {
        final lines = <String>[];
        final prevSink = RuntimeDiagnostics.sink;
        final prevEnabled = RuntimeDiagnostics.enabled;
        RuntimeDiagnostics.enabled = true;
        RuntimeDiagnostics.sink = lines.add;
        addTearDown(() {
          RuntimeDiagnostics.sink = prevSink;
          RuntimeDiagnostics.enabled = prevEnabled;
        });

        await store.setMeta(
          'raw_backfill',
          jsonEncode({
            'run_id': 'run-sql-fail',
            'state': 'holds',
            'next_hold_at': 777,
            'stats': {
              'holds': 2,
              'pending': 0,
              'queued': 0,
              'waiting_holds': 1,
              'failed_holds': 1,
            },
          }),
        );
        await store.db.execute('DROP TABLE raw_backfill_items');

        final display = (await RawBackfillRuntime.status(store, true))!;
        final stats = display['stats'] as Map;
        expect(display.containsKey('next_hold_at'), isFalse);
        expect(stats.containsKey('waiting_holds'), isFalse);
        expect(stats.containsKey('failed_holds'), isFalse);
        expect(stats['holds'], 2);

        final records = lines
            .where((l) => l.startsWith('${RuntimeDiagnostics.tag} '))
            .map(
              (l) =>
                  jsonDecode(l.substring(RuntimeDiagnostics.tag.length + 1))
                      as Map<String, dynamic>,
            )
            .toList();
        expect(
          records.any(
            (r) =>
                r['event'] == 'channel' &&
                r['stage'] == 'error' &&
                r['code'] == 'backfill_hold_display_failed' &&
                r['error'] == 'sqlite',
          ),
          isTrue,
          reason: 'SQL failure must emit backfill_hold_display_failed: $records',
        );
      },
    );

    test(
      'display status mid-way failure after summary cleans up waiting_holds and failed_holds',
      () async {
        final lines = <String>[];
        final prevSink = RuntimeDiagnostics.sink;
        final prevEnabled = RuntimeDiagnostics.enabled;
        RuntimeDiagnostics.enabled = true;
        RuntimeDiagnostics.sink = lines.add;
        addTearDown(() {
          RuntimeDiagnostics.sink = prevSink;
          RuntimeDiagnostics.enabled = prevEnabled;
        });

        await store.db.insert('raw_backfill_items', {
          'run_id': 'run-mid-fail',
          'report_id': 'R-bad-time',
          'position': 0,
          'state': 'hold',
          'eligible': 1,
          'filled': 0,
          'unfilled': 0,
          'was_missing': 0,
          'detail_json': jsonEncode({
            'state': 'hold',
            'eligible': true,
            'error': 'no_prior_observation',
            'next_attempt_at': 'not-a-number',
          }),
        });
        await store.setMeta(
          'raw_backfill',
          jsonEncode({
            'run_id': 'run-mid-fail',
            'state': 'holds',
            'next_hold_at': 999,
            'stats': {'holds': 1, 'pending': 0, 'queued': 0},
          }),
        );

        final display = (await RawBackfillRuntime.status(store, true))!;
        final stats = display['stats'] as Map;
        expect(display.containsKey('next_hold_at'), isFalse);
        expect(stats.containsKey('waiting_holds'), isFalse);
        expect(stats.containsKey('failed_holds'), isFalse);

        final records = lines
            .where((l) => l.startsWith('${RuntimeDiagnostics.tag} '))
            .map(
              (l) =>
                  jsonDecode(l.substring(RuntimeDiagnostics.tag.length + 1))
                      as Map<String, dynamic>,
            )
            .toList();
        expect(
          records.any(
            (r) =>
                r['event'] == 'channel' &&
                r['stage'] == 'error' &&
                r['code'] == 'backfill_hold_display_failed',
          ),
          isTrue,
          reason:
              'mid-way failure must emit backfill_hold_display_failed: $records',
        );
      },
    );
  });
}
