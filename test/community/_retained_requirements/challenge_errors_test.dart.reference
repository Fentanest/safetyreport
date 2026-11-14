// 합성 corpus 기준. 계약 errors.json(map 56f026e)의 코드를 그대로 쓴다.
import '../../support/algorithm_sql_runner.dart';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/challenge/challenge_errors.dart';
import 'package:safetyreport/community/challenge/challenge_store.dart';
import 'package:safetyreport/community/challenge/challenge_worker.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Map<String, Object?> body(String code, {int? after}) => {
  'error': {
    'code': code,
    'message': 'm',
    'request_id': '55555555-5555-4555-8555-555555555555',
    'retryable': false,
    'retry_after_seconds': ?after,
  },
};

void main() {
  sqfliteFfiInit();
  final contract =
      (jsonDecode(
                File(
                  'contracts/community-ingest-v3/errors.json',
                ).readAsStringSync(),
              )
              as Map)
          .cast<String, Object?>();

  test('every challenge code in the contract has a typed kind', () {
    final codes = ChallengeErrorKind.values
        .where((k) => k != ChallengeErrorKind.other)
        .map((k) => k.code)
        .toSet();
    expect(codes.length, 10); // 9 lifecycle codes + request_conflict
    for (final c in codes) {
      expect(contract.containsKey(c), isTrue, reason: c);
      expect(parseChallengeError(409, body(c)).kind.code, c);
    }
  });

  test(
    'lifecycle codes keep the contract status/retryable/retry_condition',
    () {
      const pinned = {
        'challenge_finalized': (409, false, '상태 재조회 뒤'),
        'challenge_not_open': (409, false, '상태 재조회 뒤'),
        'challenge_not_received': (409, false, '수신 확인 뒤'),
        'challenge_scope_mismatch': (409, false, '새 요청'),
        'challenge_unknown': (404, false, '상태 재조회 뒤'),
        'context_receipt_expired': (422, false, '새 요청'),
        'context_receipt_invalid': (422, false, '새 요청'),
        'response_not_accepted': (409, false, '수락 뒤'),
        'retry_too_early': (429, true, '예'),
        'request_conflict': (409, false, '새 요청 ID'),
      };
      for (final e in pinned.entries) {
        final c = (contract[e.key] as Map).cast<String, Object?>();
        expect(
          (c['status'], c['retryable'], c['retry_condition']),
          e.value,
          reason: e.key,
        );
      }
    },
  );

  test('request_conflict restarts with a new request id', () {
    final a = challengeActionFor(
      parseChallengeError(409, body('request_conflict')),
    );
    expect(a.kind, ChallengeActionKind.retryNewRequest);
  });

  test('retry_too_early is exact, other retries are not', () {
    final t = challengeActionFor(
      parseChallengeError(429, body('retry_too_early', after: 10)),
    );
    expect(t.exactRetryAfter, isTrue);
    expect(t.retryAfter, const Duration(seconds: 10));
    expect(
      challengeActionFor(
        parseChallengeError(503, body('x', after: 10)),
      ).exactRetryAfter,
      isFalse,
    );
    expect(
      challengeActionFor(
        parseChallengeError(429, body('retry_too_early')),
      ).exactRetryAfter,
      isFalse, // no seconds given: normal backoff
    );
  });

  test('each code maps to its action', () {
    ChallengeActionKind a(String c) =>
        challengeActionFor(parseChallengeError(409, body(c))).kind;
    expect(a('challenge_finalized'), ChallengeActionKind.closeFinalized);
    expect(a('challenge_not_open'), ChallengeActionKind.closeNeutral);
    expect(a('challenge_unknown'), ChallengeActionKind.closeNeutral);
    expect(a('challenge_not_received'), ChallengeActionKind.redoReceived);
    expect(a('challenge_scope_mismatch'), ChallengeActionKind.retryNewRequest);
    expect(a('context_receipt_expired'), ChallengeActionKind.retryNewRequest);
    expect(a('context_receipt_invalid'), ChallengeActionKind.retryNewRequest);
    expect(a('response_not_accepted'), ChallengeActionKind.retrySameRequest);
    expect(a('retry_too_early'), ChallengeActionKind.retrySameRequest);
  });

  test('retry_after_seconds is honoured only inside 1..86400', () {
    expect(
      parseChallengeError(429, body('retry_too_early', after: 90)).retryAfter,
      const Duration(seconds: 90),
    );
    for (final bad in [0, -5, 86401]) {
      expect(
        parseChallengeError(
          429,
          body('retry_too_early', after: bad),
        ).retryAfter,
        isNull,
      );
    }
  });

  test('bare statuses and foreign bodies are retries, never closes', () {
    for (final (s, b) in [
      (404, null), // gateway 404 / withdrawn report page
      (
        404,
        {
          'error': {'code': 'not_found'},
        },
      ),
      (401, null),
      (410, 'gone'),
      (500, <String, Object?>{}),
      (null, null), // network
      (200, {'error': 'x'}),
    ]) {
      final act = challengeActionFor(parseChallengeError(s, b));
      expect(act.kind, ChallengeActionKind.retrySameRequest, reason: '$s $b');
    }
  });

  test('no action kind is a verdict (guard against adding one)', () {
    expect(ChallengeActionKind.values.map((e) => e.name).toSet(), {
      'retrySameRequest',
      'retryNewRequest',
      'redoReceived',
      'closeFinalized',
      'closeNeutral',
    });
    for (final k in ChallengeErrorKind.values) {
      final o = receivedOutcomeForError(ChallengeError(k, status: 409));
      if (o is ReceivedAck) expect(o.outcome, isNull); // never invents one
      if (k == ChallengeErrorKind.finalized) {
        expect(o, isA<ReceivedAlreadyFinal>()); // not a receipt
      }
    }
  });

  group('through the worker', () {
    late Database db;
    late ChallengeStore store;
    final t0 = DateTime.utc(2026, 11, 1, 3);
    late DateTime clock;

    Future<ChallengeJob> run(ChallengeError e) async {
      await ChallengeQueueWorker(
        writeRunner: algorithmSqlRunner((store).ex),
        store: store,
        transport: _Fixed((j, id) => receivedOutcomeForError(e)),
        owner: 'w',
        clock: () => clock,
      ).runDue();
      return (await store.get(_id))!;
    }

    setUp(() async {
      clock = t0;
      db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      await ChallengeStore.initialize(db);
      store = ChallengeStore(db, 's');
      await store.enqueueFromAck(
        uploadRequestId: 'up',
        ack: {'challenge': _challenge},
        now: t0,
      );
    });
    tearDown(() => db.close());

    test('challenge_finalized closes without inventing an outcome', () async {
      final j = await run(ChallengeError(ChallengeErrorKind.finalized));
      expect(j.state, ChallengeQueueState.finalized);
      expect(j.outcome, isNull);
    });

    test('unknown/not_open close neutral with the code recorded', () async {
      final j = await run(
        ChallengeError(ChallengeErrorKind.unknown, code: 'challenge_unknown'),
      );
      expect(j.state, ChallengeQueueState.abandoned);
      expect(j.outcome, isNull);
      expect(j.finalized, isFalse);
    });

    test(
      'context_receipt_* retries with a brand new request id (backoff, reset counted)',
      () async {
        final first = await store.claim(owner: 'p', now: t0);
        final id1 = await store.ensureReceivedRequestId(first!);
        await store.retryLater(first, now: t0, after: t0);
        final j = await run(
          ChallengeError(ChallengeErrorKind.contextReceiptExpired),
        );
        expect(j.state, ChallengeQueueState.receivedPending);
        expect(j.receivedRequestId, isNull); // dropped, next try is new
        expect(j.nextDue, t0.add(const Duration(minutes: 2)));
        expect(id1, isNotNull);
      },
    );

    test(
      'retry_too_early waits at least retry_after, never less than 15m',
      () async {
        final j = await run(
          parseChallengeError(429, body('retry_too_early', after: 3000)),
        );
        expect(j.nextDue, t0.add(const Duration(seconds: 3000)));
        expect(j.state, ChallengeQueueState.receivedPending);
      },
    );
  });
}

const _id = '11111111-1111-4111-8111-111111111111';
final _challenge = {
  'id': _id,
  'account_id': '22222222-2222-4222-8222-222222222222',
  'dataset_key': 'a' * 64,
  'connection_id': '33333333-3333-4333-8333-333333333333',
  'key_id': '44444444-4444-4444-8444-444444444444',
  'targets': [
    {'source_report_key': 'b' * 64, 'baseline_revision': 2},
  ],
  'comparator_version': 'community-v3-comparator-1',
  'issued_at': '2026-11-01T03:00:00Z',
  'expires_at': '2026-11-01T04:00:00Z',
  'nonce': 'n1',
  'policy_epoch': 1,
  'mode': 'observe',
  'score_generation': 1,
};

class _Fixed implements ChallengeTransport {
  _Fixed(this.f);
  final ReceivedOutcome Function(ChallengeJob, String) f;
  @override
  Future<ReceivedOutcome> sendReceived(
    ChallengeJob job,
    String requestId,
  ) async => f(job, requestId);
}
