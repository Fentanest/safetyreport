import '../sharing_fixture.dart';
// uploadStatus의 staging 분기를 DB fixture로 실제 호출한다(P3-2).
// legacy pending 10 + v3 waiting 10 + legacy 시각·사유·인증을 깔고,
// v3 JSON(새 형식·옛 형식·문맥 불일치)별로 패널 수치를 확인한다.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/upload/staging_status_view.dart';
import 'package:safetyreport/community/upload/upload_controller.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/community/v3/normal_backlog.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/models/app_mode.dart';

class _Gate implements CommunityGateCheck {
  @override
  Future<bool> requireFresh() async => true;
  @override
  String? get blockedState => null;
  @override
  void invalidate(String reason) {}
}

class _Tokens implements CommunityTokenSource {
  @override
  Future<CommunityTokenResult> getAccessTokenResult({String? rejected}) async =>
      const CommunityTokenResult(CommunityTokenStatus.ok, 't');
}

const _fp = 'fp1';
Map<String, Object?> _ctx() => {
      'contributor_fingerprint': _fp,
      'connection_id': 'c1',
      'writer_epoch': 7,
      'dataset_key': 'd1',
      'consent_grant_id': 'g1',
      'policy_version': 'p1',
      'consent_text_sha256': 's1',
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;

  int rev = 0;

  Future<void> journal(String eventId,
      {String? state,
      String? capturedAt,
      String? nextRetry,
      String? error,
      String? blockedReason,
      String? ackStatus,
      String? ackedAt,
      String? projection}) async {
    await store.db.insert('source_journal', {
      'event_id': eventId,
      'project_namespace': projectNamespace('https://example.supabase.co'),
      'local_dataset_id': 'local-1',
      'dataset_key': 'd1',
      'source_report_id': 'r-$eventId',
      'source_revision': ++rev,
      'event_type': 'completed_observation',
      'captured_at': capturedAt ?? '2026-10-20T00:00:00Z',
      'capture_trigger': 'manual',
      'schema_version': 1,
      'parser_version': 'v1',
      'payload_json': '{}',
      'payload_sha256': 'x',
      'eligible': 1,
      'contributor_fingerprint': _fp,
      'consent_grant_id': 'g1',
      'personal_save_state': 'saved',
      if (ackStatus case final v) 'ack_status': v,
      if (ackedAt case final v) 'acked_at': v,
      if (projection case final v) 'projection_status': v,
      if (blockedReason case final v) 'blocked_reason': v,
    });
    await store.db.insert('report_latest', {
      'local_dataset_id': 'local-1', 'source_report_id': 'r-$eventId',
      'event_id': eventId, 'payload_sha256': 'x', 'eligible': 1, 'source_generation': 0,
    });
    if (state != null) {
      await store.db.insert('outbox', {
        'event_id': eventId,
        'state': state,
        if (nextRetry case final v) 'next_retry_at': v,
        if (error case final v) 'last_error_code': v,
        'enqueued_trigger': 'manual',
        'enqueued_at': '2026-10-20T00:00:00Z',
      });
    }
  }

  Future<void> seedLegacy() async {
    for (var i = 0; i < 10; i++) {
      await journal('pending-$i',
          state: 'pending', nextRetry: '2026-01-01T00:00:00Z');
    }
    await journal('auth-0', state: 'auth_required');
    await journal('blocked-0',
        state: 'blocked', error: 'quota', blockedReason: 'quota');
    for (var i = 0; i < 2; i++) {
      await journal('acked-$i',
          ackStatus: 'acked',
          ackedAt: '2026-10-21T00:00:00Z',
          projection: 'published');
    }
  }

  Future<void> seedV3({Object? ackedAt = '2026-10-22T00:00:00Z'}) async {
    await store.setMeta(
      'v3_status:$_fp',
      jsonEncode({
        'context': {
          'dataset_key': 'd1',
          'connection_id': 'c1',
          'consent_grant_id': 'g1',
          'writer_epoch': 7,
        },
        'counts': {
          'sent': 10,
          'acked': 10,
          'waiting': 10,
          'published': 10,
          'not_public': 0,
          'blocked': 0,
        },
        'acked_at': ackedAt,
        'next_retry_at': '2026-10-22T00:15:00Z',
      }),
    );
  }

  CommunityUploader uploader({Future<CommunityStore> Function()? open}) =>
      CommunityUploader(sharing: AllowedSharing(),
        gate: _Gate(),
        tokens: _Tokens(),
        appMode: () async => AppMode.standalone,
        supabaseUrl: 'https://example.supabase.co',
        publishableKey: 'k',
        clientVersion: '2.7.0',
        openStore: open ?? () async => store,
        random: Random(1),
      );

  setUp(() async {
    sqfliteFfiInit();
    rev = 0;
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('v3-status-db-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', 
        path: '${dir.path}/community.db',
        factory: databaseFactoryFfi);
    await store.setContext(_ctx());
    await store.setMeta('local_dataset_id', 'local-1');
    CommunityUploader.stagingBranchForTest = true;
    addTearDown(() {
      CommunityUploader.stagingBranchForTest = null;
    });
  });

  tearDown(() async {
    final path = store.path;
    await store.db.close();
    await CommunityStore.closeForTest(path);
    await dir.delete(recursive: true);
  });

  test('cancellation while opening the store ends the status read', () async {
    var cancelled = false;
    final pending = uploader(open: () async {
      cancelled = true;
      return store;
    }).uploadStatus(isCancelled: () => cancelled);
    await expectLater(pending, throwsA(isA<NormalUploadBacklogCancelled>()));
  });

  test('v3 status uses 13 durable obligations rather than adding last-run waiting 10',
      () async {
    await seedLegacy();
    await seedV3();
    final s = await uploader().uploadStatus();
    // 14 latest eligible sources, one blocked; v1 ACK-only is not JSON proof.
    // Last-run waiting10 is never added to this durable source count.
    expect(s.pending, 13);
    expect(s.countsAreReports, isTrue);
    expect(s.stored, 0);
    expect(s.published, 0);
    expect(s.lastCentralAckAt, isNull);
    expect(s.lastCentralAckUnknown, isFalse);
    // 대기 시각·인증·보류 사유·전송 불가는 legacy에서 오지 않는다.
    expect(s.oldestUnsentAt, '2026-10-20T00:00:00Z');
    expect(s.nextRetryAt, '2026-10-22T00:15:00Z');
    expect(s.isV3, isTrue);
    expect(s.receiptCheckAt, '2026-10-22T00:15:00Z');
    expect(s.receiptWaitingCount, 10);
    expect(s.normalUploadRunning, isFalse);
    expect(s.normalNextRetryAt, isNull);
    expect(s.authRequired, 0);
    expect(s.deadLetter, 0);
    expect(s.blockedReasons, isEmpty);
    expect(s.quarantined, 0);
    expect(s.lastProjection, isNull);
    expect(s.states['blocked'], 1);
  });

  test('controller changes expose running and normal wake alongside receipt polling', () async {
    await seedV3();
    final previous = CommunityUploadController.instance;
    final controller = CommunityUploadController();
    CommunityUploadController.instance = controller;
    final built = Completer<CommunityUploader>();
    final entered = Completer<void>();
    addTearDown(() async {
      controller.stop();
      if (!built.isCompleted) built.complete(uploader());
      await controller.idle();
      CommunityUploadController.instance = previous;
    });

    final changes = <(bool, DateTime?)>[];
    controller.stateChanges.addListener(() {
      changes.add((controller.isRunning, controller.scheduledAt));
    });
    controller.start(() {
      entered.complete();
      return built.future;
    }, sharing: AllowedSharing());
    await entered.future;
    final due = DateTime.now().toUtc().add(const Duration(hours: 1));
    controller.requestWakeAt(due);
    final active = await uploader().uploadStatus();
    expect(active.normalUploadRunning, isTrue);
    expect(active.normalNextRetryAt, isoUtc(due));
    expect(active.receiptCheckAt, '2026-10-22T00:15:00Z');
    expect(active.receiptWaitingCount, 10);

    controller.stop();
    built.complete(uploader());
    await controller.idle();
    final stopped = await uploader().uploadStatus();
    expect(stopped.normalUploadRunning, isFalse);
    expect(stopped.normalNextRetryAt, isNull);
    expect(stopped.receiptCheckAt, active.receiptCheckAt);
    expect(
      changes,
      containsAllInOrder([(true, null), (true, due), (true, null), (false, null)]),
    );
  });

  test('old last-run format cannot establish storage or a confirmation time', () async {
    await seedLegacy();
    await seedV3(ackedAt: null);
    final s = await uploader().uploadStatus();
    expect(s.stored, 0);
    expect(s.lastCentralAckAt, isNull);
    expect(s.lastCentralAckUnknown, isFalse);
  });

  test('legacy lane uses its own records even with an old v3 outcome', () async {
    CommunityUploader.stagingBranchForTest = false;
    await seedLegacy();
    await store.setMeta(
      'v3_status:$_fp',
      jsonEncode({
        'context': {
          'dataset_key': 'd1',
          'connection_id': 'c1',
          'consent_grant_id': 'g1',
          'writer_epoch': 8,
        },
        'counts': {
          'acked': 10,
          'waiting': 10,
          'published': 10,
          'blocked': 0,
        },
      }),
    );
    final s = await uploader().uploadStatus();
    expect(s.stored, 2);
    expect(s.countsAreReports, isTrue);
    expect(s.lastCentralAckAt, '2026-10-21T00:00:00Z');
    expect(s.nextRetryAt, '2026-01-01T00:00:00Z');
    expect(s.isV3, isFalse);
    expect(s.receiptCheckAt, isNull);
    expect(s.receiptWaitingCount, 0);
    expect(s.normalNextRetryAt, '2026-01-01T00:00:00Z');
    expect(s.authRequired, 1);
    expect(s.blockedReasons, {'quota': 1});
  });

  test('exhausted queue rows surface as unread sources', () async {
    await seedLegacy();
    await store.setMeta('local_dataset_id', 'local-1');
    await store.db.execute(
      'CREATE TABLE IF NOT EXISTS v3_source_queue(position INTEGER PRIMARY KEY AUTOINCREMENT, scope TEXT NOT NULL, item_id TEXT NOT NULL UNIQUE, source_id TEXT NOT NULL, identity TEXT NOT NULL, source_state TEXT NOT NULL, input_json TEXT, supersedes_id TEXT, delivery TEXT NOT NULL DEFAULT \'pending\', retry_count INTEGER NOT NULL DEFAULT 0, next_retry_ms INTEGER)',
    );
    for (final id in ['u1', 'u2']) {
      await store.db.insert('v3_source_queue', {
        'scope': 'fp1/d1/local-1',
        'item_id': 'item-$id',
        'source_id': 'src-$id',
        'identity': 'id-$id',
        'source_state': 'unavailable_exhausted',
        'delivery': 'pending',
        'retry_count': 10,
      });
    }
    final s = await uploader().uploadStatus();
    expect(s.unreadSources, 2);
    // This is a source diagnostic, not a report total for the user panel.
  });

  test('storage confirmation ignores newer ACKs with the wrong binding or result',
      () async {
    const owner = 'synthetic-owner';
    const local = 'local-1';
    final ctx = _ctx()..['contributor_fingerprint'] = normalContributor(owner);
    final state = SqlV3State(
      store.db,
      v3StateScope(owner: owner, dataset: ctx['dataset_key'], local: local),
    );
    await state.initialize();
    final confirmedAt = DateTime.utc(2026, 11, 22);
    for (final (id, binding, status, seconds) in [
      ('current', 'c1', 'stored', 0),
      ('old-connection', 'c0', 'stored', 1),
      ('rejected', 'c1', 'rejected', 2),
    ]) {
      await state.write('tracking:$id', {
        'purpose': 'upload',
        'account_id': owner,
        'dataset_key': ctx['dataset_key'],
        'binding': {
          'connection_id': binding,
          'consent_grant_id': 'g1',
          'writer_epoch': 7,
        },
        'finalized_at_ms':
            confirmedAt.add(Duration(seconds: seconds)).millisecondsSinceEpoch,
        'ack': {
          'results': [
            {'status': status, 'durable': true},
          ],
        },
      });
    }
    expect(
      await readV3LastStorageConfirmation(
        store.db, owner: owner, local: local, context: ctx,
      ),
      isoUtc(confirmedAt),
    );
  });
}
