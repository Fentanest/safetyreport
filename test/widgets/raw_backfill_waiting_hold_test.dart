// 이슈 174: 원문 보충 카드가 paused 사유를 holds 수보다 먼저 보여 주고,
// 대기 hold 와 실제 실패 hold 를 다른 문구로 안내하는지 제품 위젯으로 확인한다.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/widgets/community_upload_panel.dart';

final _fixedNow = DateTime.utc(2026, 1, 1, 0, 0);
final _nowSec = _fixedNow.millisecondsSinceEpoch ~/ 1000;

String _kstHhMm(int epochSeconds) {
  final k = DateTime.fromMillisecondsSinceEpoch(
    epochSeconds * 1000,
    isUtc: true,
  ).add(const Duration(hours: 9));
  return '${k.hour.toString().padLeft(2, '0')}:'
      '${k.minute.toString().padLeft(2, '0')}';
}

Map<String, dynamic> _marker({
  String state = 'holds',
  String? reason,
  int holds = 0,
  int? waiting,
  int? failed,
  int pending = 0,
  int queued = 0,
  int? nextAttemptAt,
  int? nextHoldAt,
  Map<String, int>? failureCounts,
}) => {
  'state': state,
  'reason': ?reason,
  'stats': {
    'total': holds,
    'available': holds,
    'sent': 0,
    'raw_unavailable': 0,
    'filled': 0,
    'unfilled': 0,
    'holds': holds,
    'pending': pending,
    'queued': queued,
    'waiting_holds': ?waiting,
    'failed_holds': ?failed,
  },
  'next_attempt_at': ?nextAttemptAt,
  'next_hold_at': ?nextHoldAt,
  'failure_counts': ?failureCounts,
};

Future<void> _pumpPanel(
  WidgetTester tester,
  Map<String, dynamic> marker, {
  int pending = 0,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: CommunityUploadPanel(
            data: CommunityPanelData(
              clientMode: false,
              rawBackfill: marker,
              pending: pending,
            ),
            now: () => _fixedNow,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _expand(WidgetTester tester) async {
  await tester.tap(find.byType(ExpansionTile).first);
  await tester.pumpAndSettle();
}

void main() {
  tearDown(() => SyncEngine.setRunningForTest(false));

  group('rawBackfillProgress branch order and wording', () {
    test('paused reasons win over holds count', () {
      final syncBusy = _marker(state: 'paused', reason: 'sync_busy', holds: 44);
      expect(
        rawBackfillProgress(syncBusy, now: _fixedNow),
        '신고 내용 확인을 잠시 멈췄어요',
      );
      expect(
        rawBackfillProgress(syncBusy, syncing: true, now: _fixedNow),
        '동기화 중이라 잠시 기다려요',
      );
      expect(
        rawBackfillProgress(
          _marker(state: 'paused', reason: 'maintenance', holds: 44),
          now: _fixedNow,
        ),
        '서버를 점검 중이에요',
      );
      expect(
        rawBackfillProgress(
          _marker(
            state: 'paused',
            reason: 'official_login_required',
            holds: 44,
          ),
          now: _fixedNow,
        ),
        '안전신문고에 다시 로그인해 주세요',
      );
    });

    test(
      'transient pause shows the next time only when it is in the future',
      () {
        final future = _nowSec + 3600;
        expect(
          rawBackfillProgress(
            _marker(
              state: 'paused',
              reason: 'network',
              holds: 44,
              nextAttemptAt: future,
            ),
            now: _fixedNow,
          ),
          '잠시 기다렸다가 ${_kstHhMm(future)} 이후 이어서 보내요',
        );
        expect(
          rawBackfillProgress(
            _marker(state: 'paused', reason: 'network', holds: 44),
            now: _fixedNow,
          ),
          '잠시 기다렸다가 이어서 보내요',
        );
        expect(
          rawBackfillProgress(
            _marker(
              state: 'paused',
              reason: 'network',
              nextAttemptAt: _nowSec - 60,
            ),
            now: _fixedNow,
          ),
          '잠시 기다렸다가 이어서 보내요',
        );
      },
    );

    test('waiting-only holds never say they failed', () {
      final future = _nowSec + 3600;
      final message = rawBackfillProgress(
        _marker(holds: 44, waiting: 44, failed: 0, nextHoldAt: future),
        now: _fixedNow,
      );
      expect(
        message,
        '신고 내용 44건이 대기 중이에요 · ${_kstHhMm(future)} 이후 자동으로 이어서 보내요',
      );
      expect(message, isNot(contains('보내지 못했어요')));
      expect(
        rawBackfillProgress(
          _marker(holds: 44, waiting: 44, failed: 0),
          now: _fixedNow,
        ),
        '신고 내용 44건이 대기 중이에요 · 동기화가 끝나면 자동으로 이어서 보내요',
      );
      expect(
        rawBackfillProgress(
          _marker(holds: 44, waiting: 44, failed: 0, nextHoldAt: _nowSec - 60),
          now: _fixedNow,
        ),
        '신고 내용 44건이 대기 중이에요 · 동기화가 끝나면 자동으로 이어서 보내요',
      );
    });

    test('mixed and failed hold wording', () {
      expect(
        rawBackfillProgress(
          _marker(holds: 44, waiting: 40, failed: 4),
          now: _fixedNow,
        ),
        '신고 내용 4건을 보내지 못했어요 (대기 40건은 나중에 자동으로 다시 보내요)',
      );
      expect(
        rawBackfillProgress(
          _marker(holds: 3, waiting: 0, failed: 3),
          now: _fixedNow,
        ),
        '신고 내용 3건을 보내지 못했어요',
      );
      expect(
        rawBackfillProgress(
          _marker(state: 'failed', holds: 3, waiting: 0, failed: 3),
          now: _fixedNow,
        ),
        '신고 내용 3건을 보내지 못했어요',
      );
      // State failed 에서는 대기만 있어도 "자동으로 이어서"를 쓰지 않는다.
      final failedState = rawBackfillProgress(
        _marker(state: 'failed', holds: 1, waiting: 1, failed: 0),
        now: _fixedNow,
      );
      expect(failedState, isNot(contains('자동으로')));
      expect(
        rawBackfillProgress(_marker(holds: 0), now: _fixedNow),
        '일부 신고 내용을 보내지 못했어요',
      );
    });

    test('failed and paused consecutive_failures never promise auto retry', () {
      final failedMixed = rawBackfillProgress(
        _marker(state: 'failed', holds: 44, waiting: 40, failed: 4),
        now: _fixedNow,
      );
      expect(failedMixed, '신고 내용 4건을 보내지 못했어요');
      expect(failedMixed, isNot(contains('자동으로')));

      final pausedWaitingOnly = rawBackfillProgress(
        _marker(
          state: 'paused',
          reason: 'consecutive_failures',
          holds: 44,
          waiting: 44,
          failed: 0,
        ),
        now: _fixedNow,
      );
      expect(pausedWaitingOnly, '일부 신고 내용을 보내지 못했어요');
      expect(pausedWaitingOnly, isNot(contains('대기 중이에요')));
      expect(pausedWaitingOnly, isNot(contains('자동으로')));

      final pausedMixed = rawBackfillProgress(
        _marker(
          state: 'paused',
          reason: 'consecutive_failures',
          holds: 44,
          waiting: 40,
          failed: 4,
        ),
        now: _fixedNow,
      );
      expect(pausedMixed, '신고 내용 4건을 보내지 못했어요');
      expect(pausedMixed, isNot(contains('자동으로')));
    });

    test(
      'old marker without waiting/failed keys falls back to failure_counts',
      () {
        expect(
          rawBackfillProgress(
            _marker(holds: 44, failureCounts: {'no_prior_observation': 44}),
            now: _fixedNow,
          ),
          '신고 내용 44건이 대기 중이에요 · 동기화가 끝나면 자동으로 이어서 보내요',
        );
        expect(
          rawBackfillProgress(_marker(holds: 44), now: _fixedNow),
          '신고 내용 44건을 보내지 못했어요',
        );
        // 서버 실패인지 불명확한 upload_rejected 는 fail-closed.
        expect(
          rawBackfillProgress(
            _marker(holds: 44, failureCounts: {'upload_rejected': 44}),
            now: _fixedNow,
          ),
          '신고 내용 44건을 보내지 못했어요',
        );
        // raw_required 는 서버 거절에도 기록되므로 구 marker 에서도 실패다.
        expect(
          rawBackfillProgress(
            _marker(holds: 3, failureCounts: {'raw_required': 3}),
            now: _fixedNow,
          ),
          '신고 내용 3건을 보내지 못했어요',
        );
        // 합계가 holds 와 다르면 fail-closed.
        expect(
          rawBackfillProgress(
            _marker(holds: 44, failureCounts: {'no_prior_observation': 40}),
            now: _fixedNow,
          ),
          '신고 내용 44건을 보내지 못했어요',
        );
        // pending/queued 가 남아 있으면 failure_counts 로 대기를 판정하지 않는다.
        expect(
          rawBackfillProgress(
            _marker(
              holds: 44,
              pending: 1,
              failureCounts: {'no_prior_observation': 44},
            ),
            now: _fixedNow,
          ),
          '신고 내용 44건을 보내지 못했어요',
        );
      },
    );
  });

  group('CommunityUploadPanel renders the same wording', () {
    testWidgets('paused sync_busy with holds does not say the reports failed', (
      tester,
    ) async {
      SyncEngine.setRunningForTest(false);
      await _pumpPanel(
        tester,
        _marker(state: 'paused', reason: 'sync_busy', holds: 44, waiting: 44),
      );
      await _expand(tester);
      expect(find.text('신고 내용 확인을 잠시 멈췄어요'), findsNWidgets(2));
      expect(find.textContaining('보내지 못했어요'), findsNothing);
      SyncEngine.setRunningForTest(true);
      await tester.pumpAndSettle();
      expect(find.text('동기화 중이라 잠시 기다려요'), findsNWidgets(2));
      expect(find.textContaining('보내지 못했어요'), findsNothing);
    });

    testWidgets('paused maintenance and login required win over holds', (
      tester,
    ) async {
      await _pumpPanel(
        tester,
        _marker(state: 'paused', reason: 'maintenance', holds: 44, waiting: 44),
      );
      expect(find.text('서버를 점검 중이에요'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());

      await _pumpPanel(
        tester,
        _marker(
          state: 'paused',
          reason: 'official_login_required',
          holds: 44,
          waiting: 44,
        ),
      );
      expect(find.text('안전신문고에 다시 로그인해 주세요'), findsOneWidget);
      expect(find.textContaining('보내지 못했어요'), findsNothing);
    });

    testWidgets('waiting holds show the automatic retry wording', (
      tester,
    ) async {
      final future = _nowSec + 3600;
      await _pumpPanel(
        tester,
        _marker(holds: 44, waiting: 44, failed: 0, nextHoldAt: future),
      );
      final expected =
          '신고 내용 44건이 대기 중이에요 · ${_kstHhMm(future)} 이후 자동으로 이어서 보내요';
      expect(find.text(expected), findsOneWidget);
      await _expand(tester);
      expect(find.text(expected), findsNWidgets(2));
      expect(find.textContaining('보내지 못했어요'), findsNothing);
    });

    testWidgets('mixed holds and pending prefix render together', (
      tester,
    ) async {
      await _pumpPanel(tester, _marker(holds: 44, waiting: 40, failed: 4));
      expect(
        find.text('신고 내용 4건을 보내지 못했어요 (대기 40건은 나중에 자동으로 다시 보내요)'),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox.shrink());

      await _pumpPanel(
        tester,
        _marker(holds: 44, waiting: 40, failed: 4),
        pending: 1,
      );
      await _expand(tester);
      expect(
        find.textContaining('이전 신고 내용 확인: 신고 내용 4건을 보내지 못했어요'),
        findsOneWidget,
      );
    });

    testWidgets('old marker still shows fail-closed failure wording', (
      tester,
    ) async {
      await _pumpPanel(tester, _marker(holds: 1));
      expect(find.text('신고 내용 1건을 보내지 못했어요'), findsOneWidget);
    });
  });
}
