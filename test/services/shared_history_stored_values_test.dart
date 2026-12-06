import 'dart:convert';
import 'dart:io';

import 'package:app_file_storage/app_file_storage.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/ingest_status.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'package:safetyreport/services/shared_history_upload_obligations.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/sharing_restart_service.dart';
import 'package:safetyreport/community/sharing_restart_state.dart';
import 'package:safetyreport/services/runner_legacy_transfer_evidence.dart';
import 'package:safetyreport/services/sharing_restart_judge.dart';
import 'package:safetyreport/services/sharing_restart_native.dart';
import 'package:safetyreport/services/sharing_restart_request.dart';
import 'package:safetyreport/services/transfer_family.g.dart';
import 'package:safetyreport/services/transfer_intake.dart';
import 'package:safetyreport/services/transfer_intake_runner.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _id = '0f8fad5b-d9cb-469f-a165-70867728950e';
const _secure = FlutterSecureStorage();

final class _Original implements SharingRestartNative {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  @override
  Future<void> claim() async {}

  @override
  Future<NativeRestartEligibility> eligibility() async =>
      const NativeEligibilityNotEligible(
        SharingRestartRefusal.controlFamilyLost,
      );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  late CommunityStore store;
  late SharingRestartRequestStore requests;
  late SharingRestartService service;
  late List<String> calls;
  late String? manifest;
  final ref = 'a' * 64;
  final dataset = 'b' * 64;

  Map<String, Object?> wire() => {
    'version': TransferEvidence.wireVersion,
    'sharedFiles': {
      for (final file in transferSharedFiles)
        file: {'state': 'absent', 'bytes': null},
    },
    'decisive': {
      'nativeControlFamily': 'absent',
      'ownerCreationRecord': 'absent',
      'attestationSequence': 'present',
      'nativeWorkState': 'absent',
    },
    'ledger': 'neverBound',
    'creationReceipt': {'state': 'absent', 'rows': null},
    'sharedDbIncarnation': {
      'state': 'absent',
      'value': null,
      'reason': 'noSharedDb',
    },
    'quarantine': {'state': 'none', 'id': null, 'phase': null},
    'userRestart': {'state': 'none', 'id': null},
    'communityRows': {
      'state': 'absent',
      'authorityTable': null,
      'authority': null,
      'deletionPending': null,
      'creationReceipt': null,
    },
  };

  Future<TransferIntakeOutcome> start() => TransferIntakeRunner(
    android: true,
    secure: _secure,
    restartRequests: requests,
    readPersonalChange: () async => TransferRead.absent,
    sharedHistoryWriterFence: <T>(Future<T> Function() body) => body(),
  ).run();

  setUp(() async {
    final root = await Directory.systemTemp.createTemp('restart-stored-values');
    final copy = Directory('${root.path}/sharing-restart-reads/$_id')
      ..createSync(recursive: true);
    store = await CommunityStore.open(
      path: '${copy.path}/community.db',
      scopeRoot: '${root.path}/scope',
      factory: databaseFactoryFfi,
    );
    await store.rotateDataset('fixture', newDatasetId: _id);
    requests = SharingRestartRequestStore(noBackupRoot: root.path);
    calls = [];
    manifest = null;
    MainProcessTransferEvidence.resetForTest();
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({
      'personal_credential': 'fixture',
    });
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(DatabaseStorage.channel, (call) async {
      calls.add(call.method);
      switch (call.method) {
        case 'transferEvidence':
          return wire();
        case 'transferRestartInspectHistory':
          return {
            'original': {
              'verdict': 'not_eligible',
              'reason': 'control_family_lost',
              'planPhase': null,
              'planBound': null,
            },
            'status': 'absent_family',
            'kind': 'no_plan',
            'sourceRef': ref,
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
          manifest = 'moving';
          return 'started';
        case 'transferRestartResumeHistory':
          return manifest;
        case 'transferQuarantineRecordKeys':
          manifest = 'keysRecorded';
        case 'transferQuarantineComplete':
          manifest = 'complete';
      }
      return null;
    });
    addTearDown(() async {
      messenger.setMockMethodCallHandler(DatabaseStorage.channel, null);
      MainProcessTransferEvidence.resetForTest();
      await store.db.close();
      await root.delete(recursive: true);
    });
    service = SharingRestartService(
      native: _Original(),
      requests: requests,
      android: true,
      unlinkProbe: () async => throw StateError('setup may not apply unlink'),
      newId: () => _id,
      readFacts: () async => const SharingRestartFacts(
        android: true,
        transferBlock: null,
        personalChange: TransferRead.absent,
        communityFile: TransferRead.absent,
        dbIncarnation: RestartFactValue.absent(),
        authorityDbUuid: RestartFactValue.absent(),
        deletionPending: TransferRead.absent,
        officialScopePending: TransferRead.absent,
        unlink: RestartUnlinkCheck.notChecked,
      ),
    );
    addTearDown(service.state.dispose);
    final initialized = await start();
    expect(initialized.decision, isA<NotTransferred>());
    MainProcessTransferEvidence.record(initialized);
  });

  Future<void> confirm() async {
    final offer = await service.evaluateForSharingSetup();
    expect(offer, isNotNull);
    await service.confirmSharedHistory(offer!, current: () => true);
    expect(
      (await requests.read() as RestartRequestPresent).record.restartId,
      _id,
    );
  }

  Future<SharedUploadObligations> read() async => readSharedUploadObligations(
    store.db.path,
    _secure,
    prefs: await SharedPreferences.getInstance(),
  );

  Future<void> expectRefusal(Future<Object?> Function() original) async {
    final before = await original();
    expect(await read(), SharedUploadObligations.unknown);
    calls.clear();
    expect((await start()).restart, isA<RestartStepFailed>());
    expect(
      calls.where((call) => call == 'transferRestartBeginHistory'),
      isEmpty,
    );
    expect(calls.where((call) => call == 'transferQuarantineMove'), isEmpty);
    expect(manifest, isNull);
    expect(await original(), before);
    expect(
      (await requests.read() as RestartRequestPresent).record.state,
      SharingRestartRequestState.requested,
    );
  }

  const at = '2026-12-02T00:00:00.000Z';
  final fingerprint = 'a' * 32;
  final context = {
    'id': 1,
    'state': 'active',
    'contributor_fingerprint': fingerprint,
    'dataset_key': dataset,
    'connection_id': _id,
    'writer_epoch': 1,
    'consent_grant_id': _id,
    'policy_version': 'v1',
    'consent_text_sha256': 'c' * 64,
    'source_app': 'mobile',
    'source_mode': 'standalone',
    'verified_at': at,
    'inactive_reason': null,
  };
  final suspended = {
    'account': fingerprint,
    'dataset_key': dataset,
    'local_dataset_id': _id,
    'context': null,
    'blocked_reason': 'consent_denied',
  };

  test(
    'writer ingest cache supports null slots and rechecks after confirmation',
    () async {
      await saveIngestStatus(store, {});
      expect(await read(), SharedUploadObligations.idle);
      await saveIngestStatus(store, {
        'consent': {'state': 'active', 'grant_id': _id, 'policy_version': 'v1'},
        'ingest': {
          'contracts': [1, 2],
          'raw_policy_version': 'v1',
        },
        'ownership_block_version': 1,
      });
      expect(await read(), SharedUploadObligations.idle);
      await confirm();
      await store.setMeta('ingest_status', '{"consent":42,"ingest":[]}');
      await expectRefusal(() => store.meta('ingest_status'));
    },
  );

  test(
    'offline capture keeps both writer branches and rechecks after confirmation',
    () async {
      await store.setMeta('offline_capture', jsonEncode(suspended));
      expect(await read(), SharedUploadObligations.idle);
      await store.setMeta(
        'offline_capture',
        jsonEncode({...suspended, 'context': context, 'blocked_reason': null}),
      );
      expect(await read(), SharedUploadObligations.idle);
      await confirm();
      await store.setMeta(
        'offline_capture',
        jsonEncode({...suspended, 'context': 42, 'blocked_reason': null}),
      );
      await expectRefusal(() => store.meta('offline_capture'));
    },
  );

  test('a stale offer rejects damage before writing a confirmation', () async {
    await saveIngestStatus(store, {});
    final offer = await service.evaluateForSharingSetup();
    expect(offer, isNotNull);
    await store.setMeta('ingest_status', '{"consent":42,"ingest":[]}');
    expect(await service.evaluateForSharingSetup(), isNull);
    await service.confirmSharedHistory(offer!, current: () => true);
    expect(await requests.read(), isA<RestartRequestAbsent>());
    expect(calls, isNot(contains('transferRestartConfirmHistory')));
  });

  test(
    'a partial attestation exchange written after confirmation stays in place',
    () async {
      await confirm();
      const key = 'community_v3_attestation_pending';
      final raw = jsonEncode({
        'scope': dataset,
        'value': {
          'request': {'challenge_id': _id},
          'nonce': {
            'protocol': 3,
            'challenge_id': _id,
            'request_hash': 'a' * 43,
            'key_fingerprint': dataset,
          },
        },
      });
      await _secure.write(key: key, value: raw);
      await expectRefusal(() => _secure.read(key: key));
    },
  );

  final neutral = <String, (String, String)>{
    'db_incarnation': (_id, 'broken'),
    'local_dataset_id': (_id, 'broken'),
    'legacy_db_instance': (_id, 'broken'),
    'next_revision': ('2', '0'),
    'work_generation': ('2', '-1'),
    'source_generation': ('2', '1.5'),
    'schema_version': ('5', '05'),
    'access_explicit_denial_v1': ('consent_required', 'false'),
    'access_denial_revision_v1': ('2', '01'),
    'dataset_history': (
      jsonEncode([
        {'dataset_id': _id, 'reason': 'restore', 'rotated_at': at},
      ]),
      '[{"dataset_id":[],"reason":"restore","rotated_at":"broken"}]',
    ),
    'creation_receipt': (
      jsonEncode({
        'v': 1,
        'creator': 'foreground',
        'operation': 'genesis',
        'created_at': at,
      }),
      '{"v":1,"creator":"foreground","operation":"genesis","created_at":1}',
    ),
    'progress_report.last': ('{"attempt_at":1}', '{"attempt_at":1,"key":2}'),
    'progress_report.maintenance': (
      jsonEncode({
        'at': at,
        'resume_at': null,
        'pause_message': null,
        'retry_after_s': 1,
      }),
      '{"at":"broken","resume_at":null,"pause_message":0,"retry_after_s":1}',
    ),
    'progress_report.result': (
      '{"at":1,"status":"sent","detail":"200"}',
      '{"at":1,"status":"sent","detail":"503"}',
    ),
    'sharing_capture_origin_v1': (
      '{"revocation_revision":1}',
      '{"revocation_revision":"1"}',
    ),
    'client_notice': (
      '{"level":"warning","message":"fixture","min_version":{"mobile":"2.8.0"},'
          '"url":{"mobile":null},"deadline":null}',
      '{"level":"warning","message":"fixture","min_version":{"mobile":"2.8.0"},'
          '"url":{"mobile":null},"deadline":[]}',
    ),
    'fine_estimate_resend_cursor': ('fixture', ' '),
    'v3_status:$fingerprint': (
      jsonEncode({
        'context': context,
        'counts': {
          'acked': 1,
          'published': 1,
          'waiting': 0,
          'blocked': 0,
          'not_public': 0,
        },
        'acked_at': at,
        'next_retry_at': null,
      }),
      jsonEncode({
        'context': {...context, 'state': 7},
        'counts': {
          'acked': 1,
          'published': 1,
          'waiting': 0,
          'blocked': 0,
          'not_public': 0,
        },
        'acked_at': at,
        'next_retry_at': null,
      }),
    ),
  };

  for (final entry in neutral.entries) {
    test('${entry.key} validates writer values on both reads', () async {
      final (valid, malformed) = entry.value;
      if (entry.key == 'access_explicit_denial_v1') {
        await store.setMeta('access_denial_revision_v1', '1');
      }
      if (entry.key == 'fine_estimate_resend_cursor') {
        const version = '2026-10-13.2|mobile-parser-13';
        await store.setMeta('fine_estimate_resend_done', version);
        await store.setMeta('fine_estimate_resend_cursor_version', version);
      }
      final writerValue = entry.key == 'db_incarnation'
          ? (await store.meta(entry.key))!
          : valid;
      await store.setMeta(entry.key, writerValue);
      expect(await read(), SharedUploadObligations.idle);
      await confirm();
      await store.setMeta(entry.key, malformed);
      await expectRefusal(() => store.meta(entry.key));
    });
  }

  final pending = <String, (String, String)>{
    'raw_login_manual': ('1', 'true'),
    'raw_login_pauses': ('1', '0'),
    'raw_backfill_retry': ('true', 'false'),
    'writer_reconnect_pending_v1': (
      jsonEncode({
        'fingerprint': fingerprint,
        'dataset': dataset,
        'connection': _id,
        'grant': _id,
        'local': _id,
      }),
      '{"fingerprint":42}',
    ),
    'revoke_pending': (
      jsonEncode({
        'grant_id': null,
        'account': fingerprint,
        'attempts': 0,
        'next_attempt_at': 0,
      }),
      '{"grant_id":null,"account":[],"attempts":0,"next_attempt_at":0}',
    ),
    'deletion_pending:$_id': (
      jsonEncode({'state': 'prepared', 'at': at}),
      jsonEncode({'state': 'prepared', 'at': at, 'scope': 7}),
    ),
    'official_account_change_shared_scope_v1': (
      jsonEncode({
        'v': 1,
        'change_id': _id,
        'target_digest': dataset,
        'remote_disposition': 'not_applicable',
        'remote_scopes': [],
        'external_stamp': dataset,
        'fenced_sql_stamp': dataset,
      }),
      '{"v":1,"remote_scopes":[42]}',
    ),
  };

  for (final entry in pending.entries) {
    test(
      '${entry.key} separates unfinished work from damaged evidence',
      () async {
        final (valid, malformed) = entry.value;
        await store.setMeta(entry.key, valid);
        expect(await read(), SharedUploadObligations.outstanding);
        await store.db.delete('meta', where: 'key=?', whereArgs: [entry.key]);
        await confirm();
        await store.setMeta(entry.key, malformed);
        await expectRefusal(() => store.meta(entry.key));
      },
    );
  }

  test('completed backfill summary cannot mask a damaged count', () async {
    final marker = {
      'contract': 'v2',
      'local_dataset_id': _id,
      'dataset_key': dataset,
      'contributor_fingerprint': fingerprint,
      'connection_id': _id,
      'consent_grant_id': _id,
      'writer_epoch': 1,
      'parser_target': 'mobile-parser-13',
      'run_id': '1764633600000000-42',
      'phase': 'uploading',
      'state': 'done',
      'listing_complete': true,
      'run_started_at': 1,
      'cursor': 0,
      'failures': 0,
      'transient_failures': 0,
      'updated_at': 2,
      'next_attempt_at': 0,
      'stats': {
        for (final key in [
          'total',
          'raw_unavailable',
          'available',
          'sent',
          'filled',
          'unfilled',
          'missing_reports',
          'holds',
          'pending',
          'queued',
        ])
          key: 0,
      },
      'failure_counts': <String, int>{},
      'holds': 0,
    };
    await store.setMeta('raw_backfill', jsonEncode(marker));
    expect(await read(), SharedUploadObligations.idle);
    await confirm();
    await store.setMeta(
      'raw_backfill',
      jsonEncode({
        ...marker,
        'stats': {...marker['stats']! as Map, 'sent': false},
      }),
    );
    await expectRefusal(() => store.meta('raw_backfill'));
  });

  test('full sync marker and checkpoint validate every stored field', () async {
    final scope = 'f' * 64;
    final jobKey = 'share_full_sync:v1:$scope';
    final checkpointKey = '$jobKey:collected:source';
    final job = {
      'scope': scope,
      'generation': 0,
      'paused': false,
      'collection_complete': false,
      'phase': 'queued',
      'updated_at': at,
      'created_reason': 'consentGranted',
      'next_retry_ms': 1,
    };
    final checkpoint = {
      'source_id': 'source',
      'journal_event_id': _id,
      'journal_revision': 1,
      'eligible': false,
      'raw_ready': true,
      'raw_sha256': dataset,
      'supplement_sha256': dataset,
      'saved_at': at,
    };
    await store.transaction((tx) async {
      await tx.insert('source_journal', {
        'event_id': _id,
        'project_namespace': 'fixture',
        'local_dataset_id': _id,
        'source_report_id': 'source',
        'source_revision': await store.nextRevision(tx),
        'event_type': 'report',
        'captured_at': at,
        'capture_trigger': 'fixture',
        'schema_version': 1,
        'parser_version': 'mobile-parser-13',
        'payload_json': '{}',
        'payload_sha256': dataset,
        'eligible': 0,
        'personal_save_state': 'saved',
        // D528: 비완료(eligible=0) 행도 정산 증거가 있어야 의무가 아니다.
        // 이 fixture 는 이미 저장·정산된 공유 DB 를 나타내므로 그 증거를 함께 둔다.
        'ack_status': 'stored',
        'receipt_id': _id,
        'acked_at': at,
        'projection_status': 'published',
        'raw_event_json': jsonEncode({
          'raw': {'sha256': dataset},
          'supplement_sha256': dataset,
        }),
      });
    });
    await store.setMeta(jobKey, jsonEncode(job));
    await store.setMeta(checkpointKey, jsonEncode(checkpoint));
    expect(await read(), SharedUploadObligations.outstanding);
    await store.db.delete(
      'meta',
      where: 'key IN (?,?)',
      whereArgs: [jobKey, checkpointKey],
    );
    await confirm();
    await store.setMeta(jobKey, jsonEncode({...job, 'next_retry_ms': []}));
    await expectRefusal(() => store.meta(jobKey));
    await store.setMeta(jobKey, jsonEncode(job));
    await store.setMeta(
      checkpointKey,
      jsonEncode({...checkpoint, 'raw_ready': false}),
    );
    await expectRefusal(() => store.meta(checkpointKey));
  });

  test('unsupported locator cannot be confused with neutral meta', () async {
    await confirm();
    for (final key in [
      'control_creation_v1',
      'raw_contract_scope',
      'legacy_outbox_schema_v1',
    ]) {
      await store.setMeta(key, '{}');
      await expectRefusal(() => store.meta(key));
      await store.db.delete('meta', where: 'key=?', whereArgs: [key]);
    }
  });

  test(
    'first share confirmation and pending rebuild markers block after corruption',
    () async {
      const firstKey = 'sharing_first_job_confirmation_v1';
      const rebuildKey = 'rebuild_shared_pending_v1:$_id';
      final first = {
        'id': _id,
        'scope': dataset,
        'database': (await store.meta('db_incarnation'))!,
        'login': _id,
        'revocation': 0,
        'new_consent': false,
      };
      final rebuild = {
        'run_id': _id,
        'local_dataset_id': _id,
        'state': 'pending',
        'updated_at': at,
      };
      await store.db.insert('rebuild_jobs', {
        'run_id': _id,
        'required_version': '2.7.14',
        'local_dataset_id': _id,
        'source_account_namespace': 'fixture',
        'state': 'completed',
        'updated_at': at,
        'completed_at': at,
      });
      await store.setMeta(firstKey, jsonEncode(first));
      await store.setMeta(rebuildKey, jsonEncode(rebuild));
      expect(await read(), SharedUploadObligations.outstanding);
      await store.db.delete(
        'meta',
        where: 'key IN (?,?)',
        whereArgs: [firstKey, rebuildKey],
      );
      await confirm();
      await store.setMeta(firstKey, jsonEncode({...first, 'id': 'broken'}));
      await expectRefusal(() => store.meta(firstKey));
      await store.db.delete('meta', where: 'key=?', whereArgs: [firstKey]);
      await store.setMeta(rebuildKey, jsonEncode({...rebuild, 'extra': true}));
      await expectRefusal(() => store.meta(rebuildKey));
    },
  );

  test('pending PKCE and rejected session are typed obligations', () async {
    final slots = <String, (String, String)>{
      'community_pending_login_v1': (
        jsonEncode({
          'v': 1,
          'attempt_id': _id,
          'verifier': 'a' * 43,
          'started_at': 1,
        }),
        '{"v":1,"attempt_id":"$_id","verifier":false,"started_at":1}',
      ),
      'community_v3_session_rejected_${v3Hash(_id)}': (
        jsonEncode({
          'scope': _id,
          'value': {'rejected': true},
        }),
        jsonEncode({
          'scope': _id,
          'value': {'rejected': 'true'},
        }),
      ),
    };
    for (final entry in slots.entries) {
      await _secure.write(key: entry.key, value: entry.value.$1);
      expect(await read(), SharedUploadObligations.outstanding);
      await _secure.delete(key: entry.key);
    }
    await confirm();
    for (final entry in slots.entries) {
      await _secure.write(key: entry.key, value: entry.value.$2);
      await expectRefusal(() => _secure.read(key: entry.key));
      await _secure.delete(key: entry.key);
    }
  });

  test(
    'a stored upload session validates the nested scope and cache timestamp',
    () async {
      const key = 'community_v3_upload_session';
      final session = {
        'protocol': 3,
        'purpose': 'upload',
        'session_id': _id,
        'key_id': _id,
        'account_id': _id,
        'issued_at': at,
        'renew_after': '2026-12-02T00:05:00.000Z',
        'expires_at': '2026-12-02T00:10:00.000Z',
        'policy_version': null,
        'policy_sha256': null,
        'upload_scope': {
          'account_id': _id,
          'dataset_key': dataset,
          'connection_id': _id,
          'consent_grant_id': _id,
          'consent_epoch': 1,
          'writer_epoch': 1,
          'policy_version': 'v1',
        },
        '_cache_read_at_ms': 1,
      };
      await _secure.write(
        key: key,
        value: jsonEncode({'scope': dataset, 'value': session}),
      );
      expect(await read(), SharedUploadObligations.idle);
      await confirm();
      await _secure.write(
        key: key,
        value: jsonEncode({
          'scope': dataset,
          'value': {...session, '_cache_read_at_ms': true},
        }),
      );
      await expectRefusal(() => _secure.read(key: key));
    },
  );

  test(
    'completed wait is idle, and a damaged timer cannot start a restart',
    () async {
      final key = 'community_v3_session_wait_${v3Hash(_id)}';
      await _secure.write(
        key: key,
        value: jsonEncode({
          'scope': _id,
          'value': {'stage': 0, 'until_ms': 0},
        }),
      );
      expect(await read(), SharedUploadObligations.idle);
      await confirm();
      await _secure.write(
        key: key,
        value: jsonEncode({
          'scope': _id,
          'value': {'stage': 0, 'until_ms': 42},
        }),
      );
      await expectRefusal(() => _secure.read(key: key));
    },
  );

  test('malformed nested health body is unknown and never moved', () async {
    final prefs = await SharedPreferences.getInstance();
    const key = 'diagnostics_health_pending:$_id';
    final body = {
      'contract_version': 1,
      'kind': 'health',
      'owner_user_id': _id,
      'report_id': _id,
      'observed_at_client': at,
      'stage': 'health',
      'client_reported_device': {
        'manufacturer': null,
        'model': null,
        'android_version': '15',
        'sdk': 35,
        'security_patch_date': null,
      },
    };
    await prefs.setString(key, jsonEncode(body));
    expect(await read(), SharedUploadObligations.outstanding);
    await prefs.remove(key);
    await confirm();
    await prefs.setString(
      key,
      jsonEncode({...body, 'client_reported_device': []}),
    );
    await expectRefusal(() async => prefs.getString(key));
  });
}
