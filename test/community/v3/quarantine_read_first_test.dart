// b43 read-first decisions (D536).
//
// The fold stalled because a run re-opened write transactions and reloaded
// whole `batch:` bodies for quarantined events that can never change. These
// tests seed the fold shape with a real SqlV3State and assert, by value:
//   - write transactions / v3Atomic calls do not grow with N,
//   - the second run keeps 45s of the sharing window for the session POST,
//   - evidence is never removed (no storage-contract change),
//   - the existing reclassify successes and settle/handoff repair paths remain,
//   - `skip_superseded` and the quarantine loops do no writes, and
//   - the result counts are unchanged.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common/sqflite_logger.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart'
    show AuthFenceWait, AuthFreshSharingRequired;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/v3/client.dart' show V3Failure;
import 'package:safetyreport/community/v3/metadata.dart'
    show compactV3QuarantineMarker;
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/wire.dart';

import 'resume_review_regression_test.dart' as evidence;
import 'upload_test.dart' as f;

/// Statement counter over the community store connection (same shape the
/// upload cost budget test uses). It distinguishes a transaction that wrote
/// from one that only read.
class _Tally {
  int writeTx = 0;
  int statements = 0;
  final _openWrites = <int, bool>{};

  void reset() {
    writeTx = 0;
    statements = 0;
    _openWrites.clear();
  }

  static bool _isWrite(String sql) => RegExp(
    r'^\s*(INSERT|UPDATE|DELETE|REPLACE)',
    caseSensitive: false,
  ).hasMatch(sql);

  void onEvent(SqfliteLoggerEvent e) {
    if (e is SqfliteLoggerBatchEvent) {
      statements += e.operations.length;
      if (e.transactionId == null) return;
      if (e.operations.any((o) => _isWrite(o.sql))) {
        _openWrites[e.transactionId!] = true;
      }
      return;
    }
    if (e is! SqfliteLoggerSqlEvent) return;
    final sql = e.sql.trim().toUpperCase();
    if (sql.startsWith('BEGIN')) return;
    if (sql.startsWith('COMMIT') || sql.startsWith('ROLLBACK')) {
      final tx = e.transactionId;
      if (tx != null && (_openWrites.remove(tx) ?? false)) writeTx++;
      return;
    }
    statements++;
    if (_isWrite(sql) && e.transactionId != null) {
      _openWrites[e.transactionId!] = true;
    }
  }
}

/// Counts the write-shaped calls the upload makes through the public seam:
/// `v3Atomic` (a native-permit round on a device) and the outer autocommit
/// `write`/`remove` calls. Also counts `batch:` body decodes.
class _CountingState extends SqlV3State {
  _CountingState(super.db, super.scope);

  int atomics = 0, reads = 0, batchReads = 0, qbatchReads = 0, writes = 0, removes = 0;
  Duration readCost = Duration.zero, atomicCost = Duration.zero;
  void Function(Duration)? advance;

  void resetCounters() {
    atomics = reads = batchReads = qbatchReads = writes = removes = 0;
  }

  @override
  Future<Map<String, Object?>?> read(String key) {
    reads++;
    if (key.startsWith('batch:')) batchReads++;
    if (key.startsWith('qbatch:')) qbatchReads++;
    advance?.call(readCost);
    return super.read(key);
  }

  @override
  Future<bool> keyPresent(String key) {
    reads++;
    advance?.call(readCost);
    return super.keyPresent(key);
  }

  @override
  Future<T> atomic<T>(Future<T> Function(V3State tx) action) {
    atomics++;
    advance?.call(atomicCost);
    return super.atomic(action);
  }

  @override
  Future<void> write(String key, Map<String, Object?> value) {
    writes++;
    advance?.call(atomicCost);
    return super.write(key, value);
  }

  @override
  Future<void> remove(String key) {
    writes++;
    removes++;
    advance?.call(atomicCost);
    return super.remove(key);
  }
}

class _RetryWriteFailingState extends _CountingState {
  _RetryWriteFailingState(super.db, super.scope);

  @override
  Future<void> write(String key, Map<String, Object?> value) async {
    if (key == 'retry') throw const AuthFenceWait('db_unverified');
    await super.write(key, value);
  }
}

final _tally = _Tally();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late Directory dir;
  late CommunityStore store;
  late Database db;
  late _CountingState state;
  late f.Api api;
  late DateTime now;

  Future<_CountingState> freshState(String suffix) async {
    final created = _CountingState(db, 'read-first-$suffix');
    await created.initialize();
    // Baseline marker: no migration write inside the measured run.
    await created.write('receipt_due_backfilled', {'v': 1});
    return created;
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('quarantine-read-first-');
    // ignore: experimental_member_use
    final factory = SqfliteDatabaseFactoryLogger(
      databaseFactoryFfiNoIsolate,
      options: SqfliteLoggerOptions(
        type: SqfliteDatabaseFactoryLoggerType.all,
        log: _tally.onEvent,
      ),
    );
    store = await CommunityStore.open(
      scopeRoot: '${dir.path}/read-first.db.scope',
      path: '${dir.path}/read-first.db',
      factory: factory,
    );
    db = store.db;
    now = DateTime.utc(2026, 11, 2, 12);
    api = f.Api()..receiptState = 'published';
    state = await freshState('base');
    _tally.reset();
  });

  tearDown(() async {
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  final oldBinding = <String, Object?>{
    ...evidence.binding,
    'connection_id': '99999999-9999-4999-8999-999999999999',
    'writer_epoch': 1,
  };

  V3Upload uploader({
    Future<void> Function()? checkpoint,
    void Function()? onSession,
  }) => V3Upload(
    api: api,
    state: state,
    session: () async {
      onSession?.call();
      return f.issued();
    },
    sequence: (_) async => 1,
    sign: (_) async => evidence.der(),
    current: () async => true,
    freshnessCheckpoint: checkpoint,
    runId: () async => 'read-first-run',
    now: () => now,
  );

  Future<V3UploadResult> run({
    List<Map<String, Object?>> inputs = const [],
    List<V3QueueObservation> observations = const [],
    Map<String, Object?>? binding,
    Future<void> Function()? checkpoint,
  }) => uploader(checkpoint: checkpoint).run(
    inputs: inputs,
    observations: observations,
    version: '2.7.6',
    trigger: 'realtime',
    datasetKey: 'a' * 64,
    binding: binding ?? evidence.binding,
  );

  Map<String, Object?> supersededAck(Map<String, Object?> body) {
    final e = (body['events'] as List).single as Map;
    return {
      'protocol': 3,
      'request_id': body['request_id'],
      'request_digest': v3HashForRequest(body),
      'dataset_revision': '1',
      'eligibility_revision': '1',
      'challenge': null,
      'results': [
        {
          'event_id': e['event_id'],
          'status': 'superseded',
          'durable': true,
          'attested': false,
          'receipt_id': null,
          'parse_status': 'not_applicable',
          'publication_status': 'pending',
          'not_public_reason': null,
          'content': {
            'source_report_key': v3SourceKey(e['source_report_id'] as String),
            'raw_sha256': (e['raw'] as Map)['sha256'],
            'supplement_sha256': e['supplement_sha256'],
            'content_revision': e['source_revision'],
          },
        },
      ],
    };
  }

  /// A signed body. `fold == true` reproduces the fold shape: the body and
  /// its observation are bound to an older connection, so the reclassify
  /// pre-check stops at `supersede`.
  Future<Map<String, Object?>> seedBody(
    String source, {
    bool fold = false,
  }) async {
    final event = await uploader().event(
      f.input(source),
      binding: fold ? oldBinding : evidence.binding,
    );
    final envelope = v3Envelope(
      session: f.issued(),
      events: [event],
      sequence: 1,
      runId: 'read-first-seed',
      version: '2.7.6',
      trigger: 'realtime',
    );
    final signed = await signV3Batch(envelope, (_) async => evidence.der());
    final body = signed.body;
    if (fold) {
      body['connection_id'] = oldBinding['connection_id'];
      body['writer_epoch'] = oldBinding['writer_epoch'];
    }
    return body;
  }

  /// Fold shape: a body bound to an older connection, its superseded ACK,
  /// matching observation, a quarantine marker with its guard, and a head that
  /// already points at a newer event.
  Future<String> seedFoldItem(String source) async {
    final body = await seedBody(source, fold: true);
    final e = (body['events'] as List).single as Map;
    final id = e['event_id'] as String;
    final ack = supersededAck(body);
    final observation = (await state.read('observation:$id'))!;
    await quarantineEntry(
      state,
      keyId: id,
      body: body,
      cachedAck: ack,
      reason: 'ack_batch_mismatch',
      sourceReportId: source,
      rawSha256: (e['raw'] as Map)['sha256'],
      supplementSha256: e['supplement_sha256'],
      connectionId: body['connection_id'],
      consentGrantId: body['consent_grant_id'],
      writerEpoch: body['writer_epoch'],
      observation: observation,
    );
    await state.write('batch:$id', body);
    await state.write('head:$source', {
      'revision': (e['source_revision'] as int) + 1,
      'content': 'c' * 64,
      'binding': v3Hash(evidence.binding),
      'event': {
        'event_id': newUuidV4(),
        'source_report_id': source,
        'source_revision': (e['source_revision'] as int) + 1,
        'raw': {'sha256': (e['raw'] as Map)['sha256']},
        'supplement_sha256': e['supplement_sha256'],
      },
    });
    return id;
  }

  Future<List<String>> seedFold(int n, {String prefix = 'rf'}) async {
    final ids = <String>[];
    for (var i = 0; i < n; i++) {
      ids.add(await seedFoldItem('$prefix-$i'));
    }
    return ids;
  }

  group('Q1 write transactions do not grow with N', () {
    test('atomics, write transactions and batch body decodes are flat', () async {
      final atomics = <int, int>{};
      final writes = <int, int>{};
      final batchReads = <int, int>{};

      for (final n in [0, 16, 128]) {
        state = await freshState('q1-$n');
        await seedFold(n, prefix: 'q1-$n');
        state.resetCounters();
        _tally.reset();
        final first = await run();
        state.resetCounters();
        _tally.reset();
        final second = await run();

        expect(second['quarantined'], n);
        expect(second['superseded'], 0);
        expect(first['quarantined'], n);
        expect(first['superseded'], 0);
        atomics[n] = state.atomics;
        writes[n] = _tally.writeTx + state.writes;
        batchReads[n] = state.batchReads;

        // The whole run wrote nothing: no quarantine rewrite, no guard write,
        // no receipt_due cleanup, no batch body decode. The reclassify gate
        // still reads qbatch for the frozen-body classification (at most one
        // per quarantine); the batch loop adds none.
        expect(state.atomics, 0, reason: 'N=$n second run opens no v3Atomic');
        expect(_tally.writeTx, 0, reason: 'N=$n second run has no write tx');
        expect(state.writes, 0, reason: 'N=$n second run has no autocommit write');
        expect(state.batchReads, 0, reason: 'N=$n never decodes a batch body');
        expect(
          state.qbatchReads,
          lessThanOrEqualTo(n),
          reason: 'N=$n batch loop adds no qbatch decode',
        );
      }
      expect(atomics[128], atomics[16]);
      expect(atomics[128], atomics[0]);
      expect(writes[128], writes[0]);
      expect(batchReads[128], batchReads[0]);
    });
  });

  group('Q2 the 45s window is left to the send', () {
    test('N=128 sends the session request well inside 45s', () async {
      state = await freshState('q2');
      await seedFold(128, prefix: 'q2');
      final send = f.input('q2-send');

      var windowStart = now;
      var sessionCalls = 0;
      state.readCost = const Duration(milliseconds: 1);
      state.atomicCost = const Duration(milliseconds: 104);
      state.advance = (d) => now = now.add(d);

      // Status response (window anchor) -> run entry: 1.5s, as measured on the
      // fold. The local reads/writes and the 4.5s nonce+token follow.
      now = now.add(const Duration(milliseconds: 1500));
      final result = await uploader(
        checkpoint: () async {
          if (now.difference(windowStart) >= const Duration(seconds: 45)) {
            throw const AuthFreshSharingRequired();
          }
        },
        onSession: () {
          sessionCalls++;
          if (now.difference(windowStart) >= const Duration(seconds: 45)) {
            throw const AuthFreshSharingRequired();
          }
          now = now.add(const Duration(milliseconds: 4500));
        },
      ).run(
        inputs: [send],
        version: '2.7.6',
        trigger: 'realtime',
        datasetKey: 'a' * 64,
        binding: evidence.binding,
      );

      expect(sessionCalls, 1);
      expect(api.sent, hasLength(1));
      expect(result['acked'], 1);
      expect(result['yielded_for_fresh_status'], isNull);
      expect(now.difference(windowStart), lessThan(const Duration(seconds: 45)));
    });
  });

  group('Q8 catch (writeError) end to end', () {
    test('a failed retry write keeps both failures and the back-off', () async {
      final failing = _RetryWriteFailingState(db, 'read-first-catch');
      await failing.initialize();
      await failing.write('receipt_due_backfilled', {'v': 1});
      state = failing;

      final sink = <String>[];
      final previousSink = RuntimeDiagnostics.sink;
      final previousEnabled = RuntimeDiagnostics.enabled;
      RuntimeDiagnostics.enabled = true;
      RuntimeDiagnostics.sink = sink.add;
      RuntimeDiagnostics.resetUploadStallsForTest();
      try {
        final upload = V3Upload(
          api: api,
          state: failing,
          session: () async => throw const V3Failure(
            'normal_admission_busy',
            retryable: true,
            retryAfter: Duration(seconds: 47),
          ),
          sequence: (_) async => 1,
          sign: (_) async => evidence.der(),
          current: () async => true,
          runId: () async => 'catch-run',
          now: () => now,
        );
        await expectLater(
          upload.run(
            inputs: [f.input('catch-1')],
            version: '2.7.6',
            trigger: 'realtime',
            datasetKey: 'a' * 64,
            binding: evidence.binding,
          ),
          throwsA(
            isA<V3StorageWait>()
                .having((e) => e.code, 'code', 'storage_wait')
                .having(
                  (e) => e.original,
                  'original',
                  'normal_admission_busy',
                )
                .having((e) => e.cause, 'cause', 'db_unverified')
                .having(
                  (e) => e.retryAfter,
                  'retryAfter',
                  const Duration(seconds: 47),
                ),
          ),
        );
        final rows = sink
            .map(
              (line) => (jsonDecode(line.substring('SR_U2 '.length)) as Map)
                  .cast<String, Object?>(),
            )
            .where((row) => row['event'] == 'uploadStall')
            .toList();
        expect(rows, hasLength(1));
        final row = rows.single;
        expect(row['phase'], 'v3Execution');
        expect(row['code'], 'storage_wait');
        expect(row['error'], 'storage_wait');
        expect(row['original'], 'normal_admission_busy');
        expect(row['cause'], 'db_unverified');
        expect(row['error'], isNot('attestation_exchange'));
        expect(row.containsKey('original_ref'), isFalse);
        expect(row.containsKey('cause_ref'), isFalse);
      } finally {
        RuntimeDiagnostics.sink = previousSink;
        RuntimeDiagnostics.enabled = previousEnabled;
        RuntimeDiagnostics.resetUploadStallsForTest();
      }
    });
  });

  group('Q5 read-first boundaries keep existing behavior', () {
    test('(l) an equal prior ACK still reclassifies and removes the batch',
        () async {
      state = await freshState('q5l');
      final body = await seedBody('q5l');
      final e = (body['events'] as List).single as Map;
      final id = e['event_id'] as String;
      final ack = supersededAck(body);
      final observation = (await state.read('observation:$id'))!;
      await quarantineEntry(
        state,
        keyId: id,
        body: body,
        cachedAck: ack,
        reason: 'ack_batch_mismatch',
        sourceReportId: 'q5l',
        rawSha256: (e['raw'] as Map)['sha256'],
        supplementSha256: e['supplement_sha256'],
        connectionId: body['connection_id'],
        consentGrantId: body['consent_grant_id'],
        writerEpoch: body['writer_epoch'],
        observation: observation,
      );
      await state.write('batch:$id', body);
      await state.write('ack:$id', ack);

      final result = await run();
      expect(result['superseded'], 1);
      expect(await state.read('batch:$id'), isNull);
      expect(await state.read('tracking:$id'), isNotNull);
      // The guard is released with the reclassification.
      expect(await state.entries('qguard:'), isEmpty);
      final guardKey = quarantineGuardKey(
        sourceReportId: 'q5l',
        rawSha256: (e['raw'] as Map)['sha256'],
        supplementSha256: e['supplement_sha256'],
        connectionId: body['connection_id'],
        consentGrantId: body['consent_grant_id'],
        writerEpoch: body['writer_epoch'],
      );
      expect(await v3UnresolvedIntents(state, guardKey), isEmpty);
    });

    test('(m) a v1 guard summary still reclassifies', () async {
      state = await freshState('q5m');
      final body = await seedBody('q5m');
      final e = (body['events'] as List).single as Map;
      final id = e['event_id'] as String;
      final ack = supersededAck(body);
      final observation = (await state.read('observation:$id'))!;
      await quarantineEntry(
        state,
        keyId: id,
        body: body,
        cachedAck: ack,
        reason: 'ack_batch_mismatch',
        sourceReportId: 'q5m',
        rawSha256: (e['raw'] as Map)['sha256'],
        supplementSha256: e['supplement_sha256'],
        connectionId: body['connection_id'],
        consentGrantId: body['consent_grant_id'],
        writerEpoch: body['writer_epoch'],
        observation: observation,
      );
      await state.write('batch:$id', body);
      final guardKey = quarantineGuardKey(
        sourceReportId: 'q5m',
        rawSha256: (e['raw'] as Map)['sha256'],
        supplementSha256: e['supplement_sha256'],
        connectionId: body['connection_id'],
        consentGrantId: body['consent_grant_id'],
        writerEpoch: body['writer_epoch'],
      );
      final guard = (await state.read(guardKey))!;
      await state.write(guardKey, {...guard, 'guard_version': 1});
      await state.remove('${v3IntentPrefix(guardKey)}$id');

      final result = await run();
      expect(result['superseded'], 1);
      expect(await state.read('batch:$id'), isNull);
    });

    test('(n) a write_attempt marker does not block reclassification', () async {
      state = await freshState('q5n');
      final body = await seedBody('q5n');
      final e = (body['events'] as List).single as Map;
      final id = e['event_id'] as String;
      final ack = supersededAck(body);
      final observation = (await state.read('observation:$id'))!;
      await quarantineEntry(
        state,
        keyId: id,
        body: body,
        cachedAck: ack,
        reason: 'ack_batch_mismatch',
        sourceReportId: 'q5n',
        rawSha256: (e['raw'] as Map)['sha256'],
        supplementSha256: e['supplement_sha256'],
        connectionId: body['connection_id'],
        consentGrantId: body['consent_grant_id'],
        writerEpoch: body['writer_epoch'],
        observation: observation,
      );
      await state.write('batch:$id', body);
      await state.write('write_attempt:$id', {'phase': 'prepared'});

      final result = await run();
      expect(result['superseded'], 1);
      expect(await state.read('batch:$id'), isNull);
    });

    test('(o) an empty marker source still creates the observation guard',
        () async {
      state = await freshState('q5o');
      final body = await seedBody('q5o', fold: true);
      final e = (body['events'] as List).single as Map;
      final id = e['event_id'] as String;
      await state.write('batch:$id', body);
      await state.write('quarantined:$id', {
        'reason': 'test_marker',
        'request_id': body['request_id'],
        'source_report_id': '',
        'raw_sha256': '',
        'supplement_sha256': '',
        'connection_id': '',
        'consent_grant_id': '',
        'writer_epoch': '',
        'quarantined_at_ms': 1,
      });

      final result = await run();
      expect(result['quarantined'], 1);
      expect(result['superseded'], 0);
      // The guard is built from the observation, not from the empty marker.
      final guardKey = quarantineGuardKey(
        sourceReportId: 'q5o',
        rawSha256: (e['raw'] as Map)['sha256'],
        supplementSha256: e['supplement_sha256'],
        connectionId: body['connection_id'],
        consentGrantId: body['consent_grant_id'],
        writerEpoch: body['writer_epoch'],
      );
      expect(await state.read(guardKey), isNotNull);
      expect(await state.read('${v3IntentPrefix(guardKey)}$id'), isNotNull);
      expect(await state.read('qbatch:$id'), isNotNull);
    });

    for (final variant in ['missing', 'different']) {
      test('(p) a $variant settlement is repaired as quarantinedDurable',
          () async {
        state = await freshState('q5p-$variant');
        final body = await seedBody('q5p-$variant', fold: true);
        final e = (body['events'] as List).single as Map;
        final id = e['event_id'] as String;
        final ack = supersededAck(body);
        final observation = (await state.read('observation:$id'))!;
        await quarantineEntry(
          state,
          keyId: id,
          body: body,
          cachedAck: ack,
          reason: 'ack_batch_mismatch',
          sourceReportId: 'q5p-$variant',
          rawSha256: (e['raw'] as Map)['sha256'],
          supplementSha256: e['supplement_sha256'],
          connectionId: body['connection_id'],
          consentGrantId: body['consent_grant_id'],
          writerEpoch: body['writer_epoch'],
          observation: observation,
        );
        await state.write('batch:$id', body);
        final source = e['source_report_id'] as String;
        final identity = v3Hash({
          'source_report_id': source,
          'state': 'ready',
          'raw_sha256': (e['raw'] as Map)['sha256'],
          'supplement_sha256': e['supplement_sha256'],
        });
        final item = V3QueueObservation(
          scope: 'q5p-scope',
          itemId: 'q5p-item',
          identity: identity,
          sourceId: source,
          state: 'ready',
        );
        await state.write('intent_item:${v3Hash(item.scope)}:${item.itemId}', {
          'event_id': id,
          'identity': identity,
          'source_id': source,
          'scope': item.scope,
          'item_id': item.itemId,
          'state': 'ready',
          'source_revision': e['source_revision'],
        });
        final handoffKey = 'handoff:$id:${v3Hash(item.scope)}:${item.itemId}';
        final settlementKey =
            'settlement:${v3Hash(item.scope)}:${item.itemId}';
        if (variant == 'different') {
          // A stale settlement with another kind/reference must not be
          // treated as "already written".
          await state.write(handoffKey, {
            ...item.toJson(),
            'event_id': id,
            'kind': 'delivered',
            'reference': 'batch:$id',
          });
          await state.write(
            settlementKey,
            V3Settlement(
              observation: item,
              eventId: id,
              kind: 'delivered',
              reference: 'batch:$id',
            ).toJson(),
          );
        }

        final result = await run(observations: [item]);
        expect(result['quarantined'], 1);
        expect(await state.read(handoffKey), {
          ...item.toJson(),
          'event_id': id,
          'kind': 'quarantinedDurable',
          'reference': 'quarantined:$id',
        });
        expect(
          await state.read(settlementKey),
          V3Settlement(
            observation: item,
            eventId: id,
            kind: 'quarantinedDurable',
            reference: 'quarantined:$id',
          ).toJson(),
        );
        // D536: the active copy stays.
        expect(await state.read('batch:$id'), body);
      });
    }

    test('(q) a repaired legacy orphan needs no write', () async {
      state = await freshState('q5q');
      const id = 'q5q-orphan';
      final marker = {
        ...compactV3QuarantineMarker({
          'reason': 'legacy_marker',
          'source_report_id': '',
          'raw_sha256': '',
          'supplement_sha256': '',
          'connection_id': '',
          'consent_grant_id': '',
          'writer_epoch': '',
          'quarantined_at_ms': 1,
        }),
        'evidence': 'missing',
      };
      await state.write('quarantined:$id', marker);
      await state.write('repair:$id', {'event_id': id});

      state.resetCounters();
      _tally.reset();
      final result = await run();
      expect(result['quarantined'], 1);
      expect(state.atomics, 0);
      expect(_tally.writeTx, 0);
      expect(await state.entries('qguard:'), isEmpty);
    });

    test('(r) a normalized in-place decode marker needs no write', () async {
      state = await freshState('q5r');
      const id = 'q5r-inplace';
      final stored = {
        '_v3_decode_error': 'stored_row_too_large',
        'bytes': 4 * 1024 * 1024,
        'row_id': 7,
      };
      await state.write('batch:$id', stored);
      final marker = {
        ...compactV3QuarantineMarker({
          'reason': 'decode_failure_shape',
          'source_report_id': '',
          'raw_sha256': '',
          'supplement_sha256': '',
          'connection_id': '',
          'consent_grant_id': '',
          'writer_epoch': '',
          'quarantined_at_ms': 1,
        }),
        'evidence': 'in_place',
        'payload_ref': 'batch:$id',
      };
      await state.write('quarantined:$id', marker);

      state.resetCounters();
      _tally.reset();
      final result = await run();
      expect(result['quarantined'], 1);
      expect(state.atomics, 0);
      expect(_tally.writeTx, 0);
      expect(await state.read('batch:$id'), stored);
      expect(await state.read('quarantined:$id'), marker);
    });

    test('(s) the fold evidence set is preserved byte for byte', () async {
      state = await freshState('q5s');
      final ids = await seedFold(8, prefix: 'q5s');
      final before = <String, Map<String, Object?>?>{};
      for (final id in ids) {
        for (final prefix in [
          'quarantined:',
          'qbatch:',
          'qack:',
          'observation:',
          'batch:',
        ]) {
          before['$prefix$id'] = await state.read('$prefix$id');
        }
      }
      final guards = await state.entries('qguard:');
      final intents = await state.entries('qintent:');

      await run();
      await run();

      for (final entry in before.entries) {
        expect(await state.read(entry.key), entry.value, reason: entry.key);
      }
      expect(await state.entries('qguard:'), guards);
      expect(await state.entries('qintent:'), intents);
    });
  });

  group('Q7 skip_superseded makes no writes', () {
    test('100 superseded batches: zero removes and zero write transactions',
        () async {
      state = await freshState('q7');
      for (var i = 0; i < 100; i++) {
        final id = 'superseded-$i';
        await state.write('batch:$id', {'purpose': 'upload'});
        await state.write('superseded:$id', {'purpose': 'upload'});
      }

      for (final _ in [1, 2]) {
        state.resetCounters();
        _tally.reset();
        final result = await run();
        expect(result['quarantined'], 0);
        expect(state.removes, 0);
        expect(state.atomics, 0);
        expect(_tally.writeTx, 0);
      }
    });
  });

  group('Q11 result counts are unchanged', () {
    test('N=128 counts every quarantine in both runs', () async {
      state = await freshState('q11');
      await seedFold(128, prefix: 'q11');
      final first = await run();
      final second = await run();
      expect(first['quarantined'], 128);
      expect(first['superseded'], 0);
      expect(second['quarantined'], 128);
      expect(second['superseded'], 0);
    });
  });
}
