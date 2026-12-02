import 'dart:convert';
import 'dart:io';

import 'package:app_file_storage/app_file_storage.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:safetyreport/community/capture/raw_ingest.dart'
    show compactRawEvent, rawSnapshot;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/consent_history.dart';
import 'package:safetyreport/community/ingest_status.dart';
import 'package:safetyreport/community/report/progress_reporter.dart';
import 'package:safetyreport/community/sharing_restart_service.dart';
import 'package:safetyreport/community/sharing_restart_state.dart';
import 'package:safetyreport/services/runner_legacy_transfer_evidence.dart';
import 'package:safetyreport/services/shared_history_upload_obligations.dart';
import 'package:safetyreport/services/sharing_restart_request.dart';
import 'package:safetyreport/services/transfer_family.g.dart';
import 'package:safetyreport/services/transfer_intake.dart';
import 'package:safetyreport/services/transfer_intake_runner.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _id = '0f8fad5b-d9cb-469f-a165-70867728950e';
const _other = '9b2f7a3e-1c4d-4e8f-a1b2-c3d4e5f60718';
const _at = '2026-12-02T00:00:00.000Z';
const _secure = FlutterSecureStorage();
const _eligibility = {
  'verdict': 'not_eligible',
  'reason': 'control_family_lost',
  'planPhase': null,
  'planBound': null,
};

class _SupportPath extends PathProviderPlatform {
  _SupportPath(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late CommunityStore store;
  late SharingRestartRequestStore requests;
  late SharingRestartService service;
  late List<String> calls;
  late String database;

  Future<void> writeReceipt(String installId, String incarnation) =>
      store.setMeta(
        'creation_receipt',
        jsonEncode({
          'v': 2,
          'creator': 'foreground',
          'operation': 'genesis',
          'created_at': _at,
          'creationOperationId': _id,
          'installationId': installId,
          'dbUuid': incarnation,
          'logicalStore': store.db.path,
          'phase': 'activated',
          'revision': 1,
          'activation': null,
        }),
      );

  Future<TransferIntakeOutcome> start() => TransferIntakeRunner(
    android: true,
    secure: _secure,
    restartRequests: requests,
    readPersonalChange: () async => TransferRead.absent,
    sharedHistoryWriterFence: <T>(Future<T> Function() body) => body(),
  ).run();

  void expectNoBegin() {
    expect(calls, isNot(contains('transferRestartBeginHistory')));
    expect(calls, isNot(contains('transferQuarantineMove')));
  }

  Future<void> confirm() async {
    final offer = await service.evaluateForSharingSetup();
    expect(offer, isNotNull);
    await service.confirmSharedHistory(offer!, current: () => true);
    expect(
      (await requests.read() as RestartRequestPresent).record.state,
      SharingRestartRequestState.requested,
    );
  }

  setUp(() async {
    calls = [];
    FlutterSecureStorage.setMockInitialValues({
      'personal_credential': 'fixture',
    });
    SharedPreferences.setMockInitialValues({});
    MainProcessTransferEvidence.resetForTest();
    final root = await Directory.systemTemp.createTemp('restart-consistency');
    final previousPath = await databaseFactory.getDatabasesPath();
    final previousProvider = PathProviderPlatform.instance;
    await databaseFactory.setDatabasesPath(root.path);
    PathProviderPlatform.instance = _SupportPath(root.path);
    final personal = await databaseFactory.openDatabase(
      '${root.path}/standalone_reports.db',
    );
    await personal.execute(
      'CREATE TABLE sync_meta(key TEXT PRIMARY KEY, value TEXT)',
    );
    await personal.close();
    final snapshot = Directory('${root.path}/sharing-restart-reads/$_id')
      ..createSync(recursive: true);
    store = await CommunityStore.open(
      path: '${snapshot.path}/$communityStoreFileName',
      scopeRoot: '${root.path}/scope',
      factory: databaseFactory,
    );
    database = (await store.meta('db_incarnation'))!;
    await writeReceipt(_id, database);
    requests = SharingRestartRequestStore(noBackupRoot: root.path);
    const installation = MethodChannel(
      'com.fentanest.mysafetyreport/attestation',
    );
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(installation, (call) async {
      expect(call.method, 'inspectExistingInstallation');
      return {'status': 'present', 'installId': _id};
    });
    messenger.setMockMethodCallHandler(DatabaseStorage.channel, (call) async {
      calls.add(call.method);
      switch (call.method) {
        case 'transferEvidence':
          final receipt = [
            {'t': 'text', 'v': await store.meta('creation_receipt')},
          ];
          return {
            'version': TransferEvidence.wireVersion,
            'sharedFiles': {
              for (final file in transferSharedFiles)
                file: file == 'databases/$communityStoreFileName'
                    ? {
                        'state': 'present',
                        'bytes': await File(store.db.path).length(),
                      }
                    : {'state': 'absent', 'bytes': null},
            },
            'decisive': {
              'nativeControlFamily': 'absent',
              'ownerCreationRecord': 'absent',
              'attestationSequence': 'present',
              'nativeWorkState': 'absent',
            },
            'ledger': 'neverBound',
            'creationReceipt': {'state': 'present', 'rows': receipt},
            'sharedDbIncarnation': {
              'state': 'present',
              'value': await store.meta('db_incarnation'),
              'reason': 'read',
            },
            'quarantine': {'state': 'none', 'id': null, 'phase': null},
            'userRestart': {'state': 'none', 'id': null},
            'communityRows': {
              'state': 'present',
              'authorityTable': false,
              'authority': [],
              'deletionPending': [],
              'creationReceipt': receipt,
            },
          };
        case 'transferRestartEligibility':
          return _eligibility;
        case 'transferRestartConfirm':
          final request = SharingRestartRecord.fromWire(
            jsonDecode((call.arguments as Map)['request'] as String),
          );
          expect(request.restartId, _id);
          expect(request.state, SharingRestartRequestState.requested);
          expect(request.eligibility, SharingRestartVerdict.unboundDamage);
          return 'already_requested';
        case 'transferRestartInspectHistory':
          return {
            'original': _eligibility,
            'status': 'absent_family',
            'kind': 'no_plan',
            'sourceRef': 'a' * 64,
            'captureId': _id,
            'snapshotPath': store.db.path,
            'captureRetryPath': null,
          };
        case 'transferRestartConfirmHistory':
        case 'transferRestartUpdateHistory':
          await requests.write(
            SharingRestartRecord.fromWire(
              jsonDecode((call.arguments as Map)['request'] as String),
            ),
          );
          return call.method == 'transferRestartConfirmHistory' ? true : null;
        case 'transferRestartBeginHistory':
          fail('The OWNER must receive no begin for changed evidence');
      }
      return null;
    });
    addTearDown(() async {
      messenger.setMockMethodCallHandler(DatabaseStorage.channel, null);
      messenger.setMockMethodCallHandler(installation, null);
      MainProcessTransferEvidence.resetForTest();
      PathProviderPlatform.instance = previousProvider;
      await databaseFactory.setDatabasesPath(previousPath);
      await store.db.close();
      await root.delete(recursive: true);
    });
    final startup = await start();
    expect(startup.decision, isA<NotTransferred>());
    MainProcessTransferEvidence.record(startup);
    service = SharingRestartService(
      android: true,
      requests: requests,
      newId: () => _id,
      unlinkProbe: () async => fail('V4 must not run the unlink probe'),
    );
    addTearDown(service.state.dispose);
  });

  Future<SharedUploadObligations> read() =>
      readSharedUploadObligations(store.db.path, _secure);

  Future<void> expectBeforeConfirmRefusal(
    SharingSetupRestartOffer offer,
  ) async {
    calls.clear();
    expect(await read(), SharedUploadObligations.unknown);
    expect(await service.evaluateForSharingSetup(), isNull);
    await service.confirmSharedHistory(offer, current: () => true);
    expect(await requests.read(), isA<RestartRequestAbsent>());
    expect(calls, isNot(contains('transferRestartConfirmHistory')));
  }

  Future<void> expectColdRefusal(String key, String raw) async {
    calls.clear();
    expect(await read(), SharedUploadObligations.unknown);
    expect((await start()).restart, isA<RestartStepFailed>());
    expectNoBegin();
    expect(await store.meta(key), raw);
    final request = (await requests.read() as RestartRequestPresent).record;
    expect(request.state, SharingRestartRequestState.requested);
    expect(request.restartId, _id);
  }

  Future<Map<String, Object?>> backfill(String dataset) async => {
    'contract': 'v2',
    'local_dataset_id': dataset,
    'dataset_key': 'b' * 64,
    'contributor_fingerprint': 'c' * 32,
    'connection_id': _id,
    'consent_grant_id': _id,
    'writer_epoch': 1,
    'parser_target': 'mobile-parser-13',
    'run_id': '1764633600000000-42',
    'phase': 'uploading',
    'state': 'done',
    'listing_complete': true,
    'run_started_at': 1,
    'cursor': 1,
    'failures': 0,
    'transient_failures': 0,
    'updated_at': 2,
    'next_attempt_at': 0,
    'stats': <String, int>{
      'total': 1,
      'raw_unavailable': 0,
      'available': 1,
      'sent': 1,
      'filled': 1,
      'unfilled': 0,
      'missing_reports': 0,
      'holds': 0,
      'pending': 0,
      'queued': 0,
    },
    'failure_counts': <String, int>{},
    'holds': 0,
  };

  for (final key in ['creation_receipt', 'raw_backfill']) {
    Future<(String, String)> fixture() async {
      final raw = key == 'creation_receipt'
          ? (await store.meta(key))!
          : jsonEncode(await backfill(await store.localDatasetId()));
      final row = jsonDecode(raw) as Map<String, Object?>;
      final corrupted = key == 'creation_receipt'
          ? {...row, 'dbUuid': _other}
          : {...row, 'holds': 1};
      return (raw, jsonEncode(corrupted));
    }

    test('$key conflict cancels a stale offer without confirming', () async {
      final (valid, corrupt) = await fixture();
      await store.setMeta(key, valid);
      expect(await read(), SharedUploadObligations.idle);
      final offer = await service.evaluateForSharingSetup();
      expect(offer, isNotNull);
      await store.setMeta(key, corrupt);
      await expectBeforeConfirmRefusal(offer!);
    });

    test(
      '$key conflict after confirmation preserves the request and source',
      () async {
        final (valid, corrupt) = await fixture();
        await store.setMeta(key, valid);
        expect(await read(), SharedUploadObligations.idle);
        await confirm();
        await store.setMeta(key, corrupt);
        await expectColdRefusal(key, corrupt);
      },
    );
  }

  test(
    'v2 receipts require the same D and the two actual lifecycle forms',
    () async {
      const key = 'creation_receipt';
      final raw = (await store.meta(key))!;
      final row = jsonDecode(raw) as Map<String, Object?>;
      await store.setMeta(key, jsonEncode({...row, 'phase': 'PREPARED'}));
      expect(await read(), SharedUploadObligations.idle);
      for (final bad in [
        {...row, 'revision': 2},
        {...row, 'installationId': null},
        {...row, 'phase': 'PREPARED', 'activation': 'a' * 64},
        {...row, 'activation': 'a' * 64},
      ]) {
        await store.setMeta(key, jsonEncode(bad));
        expect(await read(), SharedUploadObligations.unknown, reason: '$bad');
      }
      await store.setMeta(key, raw);
      await store.db.delete(
        'meta',
        where: 'key = ?',
        whereArgs: ['db_incarnation'],
      );
      expect(await read(), SharedUploadObligations.unknown);
    },
  );

  test(
    'backfill counts retain coherent pending work and reject impossible totals',
    () async {
      const key = 'raw_backfill';
      final marker = await backfill(await store.localDatasetId());
      final counts = marker['stats']! as Map<String, int>;
      await store.setMeta(
        key,
        jsonEncode({
          ...marker,
          'state': 'holds',
          'holds': 1,
          'stats': {...counts, 'holds': 1, 'total': 2, 'available': 2},
        }),
      );
      expect(await read(), SharedUploadObligations.outstanding);
      for (final bad in [
        {
          ...marker,
          'stats': {...counts, 'available': 0},
        },
        {
          ...marker,
          'stats': {...counts, 'raw_unavailable': 2},
        },
        {
          ...marker,
          'stats': {...counts, 'sent': 2},
        },
        {
          ...marker,
          'stats': {...counts, 'sent': 0},
        },
        {...marker, 'listing_complete': false},
      ]) {
        await store.setMeta(key, jsonEncode(bad));
        expect(await read(), SharedUploadObligations.unknown);
      }
    },
  );

  test(
    'rotation preserves historical capture, guide, and backfill datasets',
    () async {
      final old = await store.localDatasetId();
      final backfillMarker = await backfill(old);
      final offline = {
        'account': 'c' * 32,
        'dataset_key': 'b' * 64,
        'local_dataset_id': old,
        'context': null,
        'blocked_reason': 'consent_unknown',
      };
      await store.setMeta('offline_capture', jsonEncode(offline));
      await store.setMeta('raw_backfill', jsonEncode(backfillMarker));
      await store.setMeta('rebuild_guide_ack:2.7.14|$old|', _at);
      await store.rotateDataset('restore', newDatasetId: _other);
      expect(await read(), SharedUploadObligations.idle);
      final foreign = '980df4a9-783e-49b2-ba73-998a6306693f';
      await store.setMeta(
        'offline_capture',
        jsonEncode({...offline, 'local_dataset_id': foreign}),
      );
      expect(await read(), SharedUploadObligations.unknown);
      await store.setMeta('offline_capture', jsonEncode(offline));
      await store.setMeta(
        'raw_backfill',
        jsonEncode({...backfillMarker, 'local_dataset_id': foreign}),
      );
      expect(await read(), SharedUploadObligations.unknown);
      await store.setMeta('raw_backfill', jsonEncode(backfillMarker));
      await store.setMeta('rebuild_guide_ack:2.7.14|$foreign|', _at);
      expect(await read(), SharedUploadObligations.unknown);
    },
  );

  test(
    'the cached local dataset is tied to reconnect and to the rebuild run',
    () async {
      final old = await store.localDatasetId();
      const reconnect = 'writer_reconnect_pending_v1';
      const rebuild = 'rebuild_shared_pending_v1:$_id';
      final intent = {
        'fingerprint': 'c' * 32,
        'dataset': 'b' * 64,
        'connection': _id,
        'grant': _id,
        'local': old,
      };
      await store.db.insert('rebuild_jobs', {
        'run_id': _id,
        'required_version': '2.7.14',
        'local_dataset_id': old,
        'source_account_namespace': 'fixture',
        'state': 'completed',
        'updated_at': _at,
        'completed_at': _at,
      });
      final marker = {
        'run_id': _id,
        'local_dataset_id': old,
        'state': 'pending',
        'updated_at': _at,
      };
      await store.rotateDataset('restore', newDatasetId: _other);
      await store.setMeta(reconnect, jsonEncode(intent));
      await store.setMeta(rebuild, jsonEncode(marker));
      expect(await read(), SharedUploadObligations.outstanding);
      await store.setMeta(reconnect, jsonEncode({...intent, 'local': _id}));
      expect(await read(), SharedUploadObligations.unknown);
      await store.setMeta(reconnect, jsonEncode(intent));
      await store.setMeta(
        rebuild,
        jsonEncode({...marker, 'local_dataset_id': _other}),
      );
      expect(await read(), SharedUploadObligations.unknown);
      await store.setMeta(rebuild, jsonEncode(marker));
      await store.db.update('rebuild_jobs', {'state': 'abandoned'});
      expect(await read(), SharedUploadObligations.unknown);
    },
  );

  test(
    'a first-share confirmation names its own database and recorded revocation',
    () async {
      const key = 'sharing_first_job_confirmation_v1';
      final marker = {
        'id': _id,
        'scope': 'a' * 64,
        'database': database,
        'login': _id,
        'revocation': 0,
        'new_consent': false,
      };
      await store.setMeta(key, jsonEncode(marker));
      expect(await read(), SharedUploadObligations.outstanding);
      for (final bad in [
        {...marker, 'database': _other},
        {...marker, 'revocation': 1},
      ]) {
        await store.setMeta(key, jsonEncode(bad));
        expect(await read(), SharedUploadObligations.unknown);
      }
    },
  );

  test(
    'ingest consent pairs follow the status contract independently of raw policy',
    () async {
      for (final state in ['active', 'outdated', 'none', 'revoked']) {
        final currentGrant = state == 'active' || state == 'outdated';
        await saveIngestStatus(store, {
          'consent': {
            'state': state,
            'grant_id': currentGrant ? _id : null,
            'policy_version': currentGrant ? 'older-policy' : null,
          },
          'ingest': {
            'contracts': [1, 2],
            'raw_policy_version': 'current-policy',
          },
        });
        expect(await read(), SharedUploadObligations.idle, reason: state);
      }
      await saveIngestStatus(store, {
        'consent': {'state': 'active', 'grant_id': _id},
      });
      expect(await read(), SharedUploadObligations.unknown);
    },
  );

  test(
    'report progress preserves a former success across the next attempt',
    () async {
      const key = 'progress_report.last';
      final sent = DateTime.parse(_at).millisecondsSinceEpoch;
      final row = {
        'attempt_at': sent + 10000,
        'sent_at': sent,
        'state': 'done',
        'day': '2026-12-02',
        'key': ProgressReporter.stateKey(
          {'state': 'done'},
          {'required': false, 'running': false, 'holds_only': false},
          'ok',
        ),
      };
      await store.setMeta(key, jsonEncode(row));
      expect(await read(), SharedUploadObligations.idle);
      await store.setMeta(key, jsonEncode({...row, 'day': '2026-12-03'}));
      expect(await read(), SharedUploadObligations.unknown);
      await store.setMeta(key, jsonEncode({...row, 'state': 'paused'}));
      expect(await read(), SharedUploadObligations.unknown);
    },
  );

  test(
    'a completed rebuild gap list names the items the writer committed',
    () async {
      final local = await store.localDatasetId();
      const key = 'rebuild_offered_gaps:$_id';
      await store.db.insert('rebuild_jobs', {
        'run_id': _id,
        'required_version': '2.7.14',
        'local_dataset_id': local,
        'source_account_namespace': 'fixture',
        'state': 'completed_with_gaps',
        'list_complete': 1,
        'updated_at': _at,
        'completed_at': _at,
        'gaps_accepted_at': _at,
      });
      await store.db.insert('rebuild_items', {
        'run_id': _id,
        'source_report_id': 'failed',
        'state': 'failed_permanent',
      });
      await store.setMeta(key, '["failed"]');
      expect(await read(), SharedUploadObligations.idle);
      await store.setMeta(key, '["different"]');
      expect(await read(), SharedUploadObligations.unknown);
    },
  );

  test(
    'clock-skewed second local-revoke cut before SQL revoke_pending blocks restart',
    () async {
      final history = ConsentHistory(store, storage: _secure);
      final account = 'c' * 32;
      final key = ConsentHistory.key(account);
      // 1) First revoke completes with a writer-bound clearG1, then simulate a
      // device clock that jumped backward by seeding reset_completed_at +10m.
      await history.event(
        account,
        'consent_required',
        'local-revoke',
        grant: _id,
        localRevoke: true,
      );
      expect(await read(), SharedUploadObligations.outstanding);
      await history.clearG1(account);
      expect(await read(), SharedUploadObligations.idle);
      final futureReset = DateTime.now()
          .toUtc()
          .add(const Duration(minutes: 10))
          .toIso8601String();
      final afterFirst = (await history.latest(account))!;
      await _secure.write(
        key: key,
        value: jsonEncode({...afterFirst, 'reset_completed_at': futureReset}),
      );
      expect(await read(), SharedUploadObligations.idle);

      // 2) Re-consent -> valid idle state -> user confirms restart.
      await history.acceptedExplicitly(account);
      await history.event(account, 'ok', 'status', grant: _other);
      expect(await read(), SharedUploadObligations.idle);
      await confirm();
      final beforeSecondRevoke = await _secure.read(key: key);
      expect(beforeSecondRevoke, isNotNull);

      // 3) Second local-revoke starts via real writer and cuts before SQL revoke_pending.
      await history.event(
        account,
        'consent_required',
        'local-revoke',
        grant: _other,
        localRevoke: true,
      );
      final savedSecondRevoke = (await _secure.read(key: key))!;
      expect(await store.meta('revoke_pending'), isNull);
      expect(await read(), SharedUploadObligations.outstanding);
      expect(await service.evaluateForSharingSetup(), isNull);

      calls.clear();
      final outcome = await start();
      expect(
        outcome.restart,
        isA<RestartStepNotApplied>().having(
          (step) => step.reason,
          'reason',
          SharingRestartRefusal.sourceReasonChanged,
        ),
      );
      expect(
        (await requests.read() as RestartRequestPresent).record.outcome,
        SharedHistoryRestartRefusal.outstanding.wire,
      );
      expectNoBegin();
      expect(await _secure.read(key: key), savedSecondRevoke);

      // Tampered transition count values are rejected as unknown.
      final secondRow = jsonDecode(savedSecondRevoke) as Map<String, Object?>;
      for (final badCount in [0, -1, 99, '1']) {
        await _secure.write(
          key: key,
          value: jsonEncode({
            ...secondRow,
            'reset_completed_transition_count': badCount,
          }),
        );
        expect(await read(), SharedUploadObligations.unknown);
      }
    },
  );

  test(
    'v2 creation_receipt logicalStore pointing to personal DB blocks cold apply',
    () async {
      const key = 'creation_receipt';
      await confirm();
      final row = jsonDecode((await store.meta(key))!) as Map<String, Object?>;
      final personalPath =
          '${File(store.db.path).parent.path}/standalone_reports.db';
      final corrupted = jsonEncode({...row, 'logicalStore': personalPath});
      await store.setMeta(key, corrupted);
      await expectColdRefusal(key, corrupted);
    },
  );

  test(
    'raw_receipt requires raw or compacted raw evidence with raw ACK status',
    () async {
      final local = await store.localDatasetId();
      final rawText = jsonEncode(
        rawSnapshot('{"result":{"R_NO":"r1"}}', _at, 'portal', {'report_id': 'r1'}),
      );
      final compact = compactRawEvent(rawText)!;
      await store.db.insert('source_journal', {
        'event_id': _id,
        'project_namespace': 'fixture',
        'local_dataset_id': local,
        'source_report_id': 'r1',
        'source_revision': 1,
        'event_type': 'upsert',
        'captured_at': _at,
        'capture_trigger': 'sync',
        'schema_version': 2,
        'parser_version': 'mobile-parser-13',
        'payload_json': '{}',
        'payload_sha256': 'a' * 64,
        'raw_event_json': compact,
        'personal_save_state': 'saved',
        'eligible': 1,
        'ack_status': 'stored',
        'acked_at': _at,
        'receipt_id': _id,
        'projection_status': 'published',
        'dataset_key': 'a' * 64,
        'contributor_fingerprint': 'b' * 32,
        'connection_id': _id,
        'consent_grant_id': _id,
        'writer_epoch': 1,
      });
      await store.db.insert('source_journal', {
        'event_id': _other,
        'project_namespace': 'fixture',
        'local_dataset_id': local,
        'source_report_id': 'r2',
        'source_revision': 2,
        'event_type': 'upsert',
        'captured_at': _at,
        'capture_trigger': 'sync',
        'schema_version': 2,
        'parser_version': 'mobile-parser-13',
        'payload_json': '{}',
        'payload_sha256': 'a' * 64,
        'raw_event_json': null,
        'personal_save_state': 'saved',
        'eligible': 1,
        'ack_status': 'accepted',
        'acked_at': _at,
        'receipt_id': _other,
        'projection_status': 'published',
        'dataset_key': 'a' * 64,
        'contributor_fingerprint': 'b' * 32,
        'connection_id': _id,
        'consent_grant_id': _id,
        'writer_epoch': 1,
      });
      await store.setMeta('next_revision', '3');
      await store.setMeta('raw_receipt:$_id', 'stored');
      expect(await read(), SharedUploadObligations.idle);

      await confirm();
      const badKey = 'raw_receipt:$_other';
      await store.setMeta(badKey, 'stored');
      await expectColdRefusal(badKey, 'stored');
      expect(local, isNotEmpty);
    },
  );

  test(
    'completed_with_gaps requires offered list and gaps_accepted_at on cold apply',
    () async {
      final local = await store.localDatasetId();
      const key = 'rebuild_offered_gaps:$_id';
      await store.db.insert('rebuild_jobs', {
        'run_id': _id,
        'required_version': '2.7.14',
        'local_dataset_id': local,
        'source_account_namespace': 'fixture',
        'state': 'completed_with_gaps',
        'list_complete': 1,
        'updated_at': _at,
        'completed_at': _at,
        'gaps_accepted_at': _at,
      });
      await store.db.insert('rebuild_items', {
        'run_id': _id,
        'source_report_id': 'failed',
        'state': 'failed_permanent',
      });
      await store.setMeta(key, '["failed"]');
      expect(await read(), SharedUploadObligations.idle);
      await confirm();
      final beforeId =
          (await requests.read() as RestartRequestPresent).record.restartId;

      // Case 1: offered list deleted after confirmation.
      await store.db.delete('meta', where: 'key = ?', whereArgs: [key]);
      calls.clear();
      expect((await start()).restart, isA<RestartStepFailed>());
      expectNoBegin();
      final afterDelete =
          (await requests.read() as RestartRequestPresent).record;
      expect(afterDelete.restartId, beforeId);
      expect(afterDelete.state, SharingRestartRequestState.requested);

      // Case 2: offered list restored, gaps_accepted_at cleared to NULL.
      await store.setMeta(key, '["failed"]');
      await store.db.update(
        'rebuild_jobs',
        {'gaps_accepted_at': null},
        where: 'run_id = ?',
        whereArgs: [_id],
      );
      calls.clear();
      expect((await start()).restart, isA<RestartStepFailed>());
      expectNoBegin();
      final afterNull =
          (await requests.read() as RestartRequestPresent).record;
      expect(afterNull.restartId, beforeId);
      expect(afterNull.state, SharingRestartRequestState.requested);
    },
  );

  test(
    'consent event and tail may diverge only outside the written event fields',
    () async {
      final history = ConsentHistory(store, storage: _secure);
      final account = 'c' * 32;
      final key = ConsentHistory.key(account);
      await history.event(account, 'consent_required', 'fixture', grant: _id);
      await history.acceptedExplicitly(account);
      expect(await read(), SharedUploadObligations.idle);
      final row = (await history.latest(account))!;
      await _secure.write(
        key: key,
        value: jsonEncode({...row, 'grant_id': _other}),
      );
      expect(await read(), SharedUploadObligations.unknown);
    },
  );
}
