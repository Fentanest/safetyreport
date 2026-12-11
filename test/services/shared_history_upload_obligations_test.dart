import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/upload/share_full_sync_job.dart';
import 'package:safetyreport/community/upload/share_job_progress.dart';
import 'package:safetyreport/community/upload/share_upload_service.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/services/shared_history_upload_obligations.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _secure = FlutterSecureStorage();
const _event = '0f8fad5b-d9cb-469f-a165-70867728950e';
const _time = '2026-12-02T00:00:00.000Z';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  late CommunityStore store;
  late String path;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    final dir = await Directory.systemTemp.createTemp('history-obligations');
    path = '${dir.path}/community.db';
    store = await CommunityStore.open(
      path: path,
      scopeRoot: '${dir.path}/scope',
      factory: databaseFactoryFfi,
    );
    addTearDown(() async {
      await store.db.close();
      await dir.delete(recursive: true);
    });
  });

  Future<SharedUploadObligations> read() =>
      readSharedUploadObligations(path, _secure);

  test('a valid store with absent lazy tables is idle', () async {
    expect(await read(), SharedUploadObligations.idle);
  });

  test(
    'legacy Android locale table is neutral in the source and its copy',
    () async {
      await store.db.execute(
        'CREATE TABLE IF NOT EXISTS android_metadata (locale TEXT)',
      );
      expect(await read(), SharedUploadObligations.idle);
      await store.db.insert('android_metadata', {'locale': 'ko_KR'});
      expect(await read(), SharedUploadObligations.idle);

      final copyPath = '$path-copy';
      await store.db.execute('VACUUM INTO ?', [copyPath]);
      expect(
        await readSharedUploadObligations(copyPath, _secure),
        SharedUploadObligations.idle,
      );
    },
  );

  for (final columns in [
    'locale TEXT, payload TEXT',
    'locale INTEGER',
    'language TEXT',
    'locale TEXT NOT NULL',
    'locale TEXT, derived TEXT GENERATED ALWAYS AS (locale) VIRTUAL',
  ]) {
    test(
      'rejects an empty Android locale table declared with $columns',
      () async {
        await store.db.execute('CREATE TABLE android_metadata ($columns)');
        expect(await read(), SharedUploadObligations.unknown);
      },
    );
  }

  test('rejects an Android locale table with more than one row', () async {
    await store.db.execute('CREATE TABLE android_metadata (locale TEXT)');
    await store.db.insert('android_metadata', {'locale': 'ko_KR'});
    await store.db.insert('android_metadata', {'locale': 'en_US'});
    expect(await read(), SharedUploadObligations.unknown);
  });

  test('a queued full-sync job alone is still an obligation', () async {
    final ref = 'd' * 64;
    await store.setMeta(
      'share_full_sync:v1:$ref',
      jsonEncode({
        'scope': ref,
        'generation': 0,
        'paused': false,
        'collection_complete': false,
        'phase': 'queued',
        'updated_at': _time,
      }),
    );
    expect(await read(), SharedUploadObligations.outstanding);
  });

  for (final state in ['blocked', 'dead_letter']) {
    test('$state requires the original terminal evidence', () async {
      await store.raiseRevisionFloor(2);
      await store.db.insert('source_journal', {
        'event_id': _event,
        'project_namespace': 'fixture',
        'local_dataset_id': 'fixture-dataset',
        'source_report_id': 'fixture-report',
        'source_revision': 1,
        'event_type': 'report',
        'captured_at': _time,
        'capture_trigger': 'fixture',
        'schema_version': 1,
        'parser_version': '1',
        'payload_json': '{}',
        'payload_sha256': 'c' * 64,
        'eligible': 1,
        'personal_save_state': 'saved',
      });
      await store.db.insert('outbox', {
        'event_id': _event,
        'state': state,
        'enqueued_at': _time,
        'enqueued_trigger': 'fixture',
      });
      expect(await read(), SharedUploadObligations.outstanding);
      await store.db.update('source_journal', {
        'ack_status': 'accepted',
        'receipt_id': _event,
        'acked_at': _time,
        'projection_status': 'published',
      });
      expect(await read(), SharedUploadObligations.idle);
    });
  }

  // D528·D542(이슈 156): 완료(eligible=1)만 미정산 의무로 보면 비완료 백업 행이
  // 조용히 빠진다. 정산 증거가 없으면 eligible=0 도 outstanding 이다.
  test('an ineligible saved row without settlement is an obligation', () async {
    await store.raiseRevisionFloor(1);
    await store.db.insert('source_journal', {
      'event_id': _event,
      'project_namespace': 'fixture',
      'local_dataset_id': 'fixture-dataset',
      'source_report_id': 'fixture-report',
      'source_revision': 1,
      'event_type': 'completed_observation',
      'captured_at': _time,
      'capture_trigger': 'fixture',
      'schema_version': 1,
      'parser_version': '1',
      'payload_json': '{}',
      'payload_sha256': 'c' * 64,
      'eligible': 0,
      'personal_save_state': 'saved',
    });
    expect(await read(), SharedUploadObligations.outstanding);
    await store.db.update('source_journal', {
      'ack_status': 'accepted',
      'receipt_id': _event,
      'acked_at': _time,
      'projection_status': 'published',
    });
    expect(await read(), SharedUploadObligations.idle);
  });

  test(
    'unknown schemas, damaged JSON and due-only rows cannot be called idle',
    () async {
      await store.db.execute('CREATE TABLE future_writer(wire TEXT)');
      await store.db.insert('future_writer', {'wire': 'unknown'});
      expect(await read(), SharedUploadObligations.unknown);
      await store.db.execute('DROP TABLE future_writer');
      await store.db.execute(
        'CREATE TABLE v3_client_state(scope TEXT NOT NULL,key TEXT NOT NULL,value TEXT NOT NULL,PRIMARY KEY(scope,key))',
      );
      await store.db.insert('v3_client_state', {
        'scope': 'fixture-scope-a',
        'key': 'receipt_due:$_event',
        'value': '{"ms":1}',
      });
      await store.db.insert('v3_client_state', {
        'scope': 'fixture-scope-b',
        'key': 'receipt:$_event',
        'value': '{',
      });
      expect(await read(), SharedUploadObligations.unknown);
      await store.db.delete(
        'v3_client_state',
        where: 'scope=?',
        whereArgs: ['fixture-scope-b'],
      );
      expect(await read(), SharedUploadObligations.unknown);
    },
  );

  test(
    'pending secure request is an obligation even without a shared database',
    () async {
      FlutterSecureStorage.setMockInitialValues({
        'community_v3_attestation_pending': jsonEncode({
          'scope': 'a' * 64,
          'value': {
            'request': {
              'protocol': 3,
              'request_id': _event,
              'attempt_id': _event,
              'challenge_id': _event,
              'provider': 'play_integrity',
              'integrity_token': 'fixture',
              'client_reported_device': {
                'manufacturer': null,
                'model': null,
                'android_release': '15',
                'sdk': 35,
                'security_patch': null,
              },
            },
            'nonce': {
              'protocol': 3,
              'challenge_id': _event,
              'nonce': 'fixture',
              'request_hash': 'a' * 43,
              'expires_at': _time,
              'key_id': _event,
              'key_fingerprint': 'a' * 64,
            },
          },
        }),
      });
      expect(
        await readSharedUploadObligations(null, _secure),
        SharedUploadObligations.outstanding,
      );
      FlutterSecureStorage.setMockInitialValues({
        'community_v3_attestation_pending': jsonEncode({
          'scope': 'fixture-scope',
          'value': {
            'request': {'challenge_id': _event},
            'nonce': {
              'protocol': 3,
              'challenge_id': _event,
              'request_hash': 'a' * 43,
              'key_fingerprint': 'a' * 64,
            },
          },
        }),
      });
      expect(
        await readSharedUploadObligations(null, _secure),
        SharedUploadObligations.unknown,
      );
      FlutterSecureStorage.setMockInitialValues({
        'community_v3_attestation_pending': '{',
      });
      expect(
        await readSharedUploadObligations(null, _secure),
        SharedUploadObligations.unknown,
      );
    },
  );

  // Issue #56: rebuild_shared_pending_v1 with personal_v2 origin has no shared
  // rebuild_jobs row (it completed in personal DB) and is still an obligation.
  test('rebuild_shared_pending_v1 personal_v2 marker is an obligation', () async {
    const runId = '11111111-1111-4111-8111-111111111111';
    const localId = '22222222-2222-4222-8222-222222222222';
    await store.setMeta('local_dataset_id', localId);
    await store.setMeta(
      'rebuild_shared_pending_v1:$runId',
      jsonEncode({
        'run_id': runId,
        'local_dataset_id': localId,
        'state': 'pending',
        'origin': 'personal_v2',
        'updated_at': _time,
      }),
    );
    expect(await read(), SharedUploadObligations.outstanding);
  });

  // Issue #56 (Neon review dual-path contract):
  // - Path 1: share_full_sync job present with collection_complete=true and a
  //   permanent cannotSend row -> readShareJobProgress returns ShareUploadPhase.blocked
  //   -> shared_history_upload_obligations marks outstanding (conservative D507 hide).
  // - Phase whitelist: persisting phase='blocked' on disk is rejected as unknown.
  test(
    'cannotSend under a completed full-sync job is outstanding, and persisted phase=blocked is unknown',
    () async {
      const owner = '33333333-3333-4333-8333-333333333333';
      const grant = '44444444-4444-4444-8444-444444444444';
      const localId = '55555555-5555-4555-8555-555555555555';
      const namespace = 'fixture';
      final dataset = 'd' * 64;
      final scope = ShareUploadScope(
        projectNamespace: namespace,
        ownerId: owner,
        datasetKey: dataset,
        localDatasetId: localId,
        consentGrantId: grant,
      );
      final ref = normalObligationScope(scope);
      final jobKey = shareFullSyncKey(scope);
      final contributor = normalContributor(owner);
      await store.raiseRevisionFloor(3);
      await store.setMeta('local_dataset_id', localId);
      final dbIncarnation = (await store.meta('db_incarnation'))!;
      await store.db.execute(AuthCommitFence.schema);
      await store.db.insert('auth_authority', {
        'id': 1,
        'format_version': 1,
        'db_incarnation': dbIncarnation,
        'auth_generation': 1,
        'phase': 'stable',
        'owner_id': owner,
        'login_instance': _event,
        'last_completed_op_id': _event,
        'last_completed_descriptor': AuthTransitionTarget.login(
          owner,
          _event,
        ).descriptor,
        'last_completed_generation': 1,
        'last_completed_phase': 'stable',
      });
      await store.setContext({
        'contributor_fingerprint': contributor,
        'dataset_key': dataset,
        'consent_grant_id': grant,
        'connection_id': _event,
        'writer_epoch': 1,
        'policy_version': '2026-12-08.1',
        'consent_text_sha256': 'b' * 64,
        'source_app': 'safetyreport-mobile',
        'source_mode': 'standalone',
      });
      // Collect 1 ineligible saved report (n=1) so checkpoint validation passes
      // while 1 eligible report with personal_save_state='failed' gives owed=1,
      // cannotSend=1, k=0 -> ShareUploadPhase.blocked -> outstanding.
      await store.db.insert('source_journal', {
        'event_id': _event,
        'project_namespace': namespace,
        'local_dataset_id': localId,
        'contributor_fingerprint': contributor,
        'dataset_key': dataset,
        'consent_grant_id': grant,
        'connection_id': _event,
        'writer_epoch': 1,
        'source_report_id': 'r-saved',
        'source_revision': 1,
        'event_type': 'report',
        'captured_at': _time,
        'capture_trigger': 'fixture',
        'schema_version': 1,
        'parser_version': 'mobile-parser-13',
        'payload_json': '{}',
        'payload_sha256': 'c' * 64,
        'eligible': 0,
        'personal_save_state': 'saved',
        'ack_status': 'stored',
        'receipt_id': _event,
        'acked_at': _time,
        'projection_status': 'published',
        'raw_event_json': jsonEncode({
          'raw': {'sha256': 'c' * 64},
          'supplement_sha256': 'c' * 64,
        }),
      });
      const failedEvent = '66666666-6666-4666-8666-666666666666';
      await store.db.insert('source_journal', {
        'event_id': failedEvent,
        'project_namespace': namespace,
        'local_dataset_id': localId,
        'contributor_fingerprint': contributor,
        'dataset_key': dataset,
        'consent_grant_id': grant,
        'connection_id': _event,
        'writer_epoch': 1,
        'source_report_id': 'r-saved',
        'source_revision': 2,
        'event_type': 'report',
        'captured_at': _time,
        'capture_trigger': 'fixture',
        'schema_version': 1,
        'parser_version': 'mobile-parser-13',
        'payload_json': '{}',
        'payload_sha256': 'e' * 64,
        'eligible': 1,
        'personal_save_state': 'failed',
      });
      final job = {
        'scope': ref,
        'generation': 0,
        'paused': false,
        'collection_complete': true,
        'phase': 'confirming',
        'updated_at': _time,
      };
      await store.setMeta(jobKey, jsonEncode(job));
      await store.setMeta(
        '$jobKey:collected:r-saved',
        jsonEncode({
          'source_id': 'r-saved',
          'journal_event_id': _event,
          'journal_revision': 1,
          'eligible': false,
          'raw_ready': true,
          'raw_sha256': 'c' * 64,
          'supplement_sha256': 'c' * 64,
          'saved_at': _time,
        }),
      );
      await store.setMeta(
        'sharing_capture_origin_v1',
        jsonEncode({
          'grant_id': grant,
          'owner_id': owner,
          'dataset_key': dataset,
          'local_dataset_id': localId,
          'db_incarnation': (await store.meta('db_incarnation'))!,
          'revocation_revision': 0,
          'recorded_at': _time,
          'contributor_fingerprint': contributor,
          'connection_id': _event,
          'writer_epoch': 1,
        }),
      );
      final progress = await readShareJobProgress(
        db: store.db,
        scope: scope,
        job: job,
      );
      expect(progress.phase, ShareUploadPhase.blocked);
      expect(progress.cannotSendReports, 1);
      expect(progress.pendingReports, 0);
      expect(await read(), SharedUploadObligations.outstanding);

      // Persisting phase='blocked' in meta violates the disk phase whitelist
      // (only queued/collecting/waiting/paused/confirming/complete are valid).
      await store.setMeta(jobKey, jsonEncode({...job, 'phase': 'blocked'}));
      expect(await read(), SharedUploadObligations.unknown);
    },
  );

  group('auth_transition_preparation settled receipt (P0-1)', () {
    const owner = '33333333-3333-4333-8333-333333333333';
    const opId = '77777777-7777-4777-8777-777777777777';
    const loginTag = '88888888-8888-4888-8888-888888888888';

    const prepSchema = '''CREATE TABLE IF NOT EXISTS auth_transition_preparation(
      id INTEGER PRIMARY KEY CHECK(id=1),
      producer_version INTEGER NOT NULL,
      db_incarnation TEXT NOT NULL,
      auth_generation INTEGER NOT NULL,
      operation_id TEXT NOT NULL,
      descriptor TEXT NOT NULL)''';

    Future<String> seedSettled({
      String phase = 'stable',
      int authGeneration = 1,
      int? lastCompletedGeneration = 1,
      String? lastCompletedOpId = opId,
      String? lastCompletedDescriptor,
      String? lastCompletedPhase,
      String? pendingOpId,
      String? transitionKind,
      String? targetDescriptor,
      bool includeAuthority = true,
      Map<String, Object?>? prepOverride,
    }) async {
      final dbIncarnation = (await store.meta('db_incarnation'))!;
      final descriptor = phase == 'logged_out'
          ? AuthTransitionTarget.logout().descriptor
          : AuthTransitionTarget.login(owner, loginTag).descriptor;
      final effectiveLastDesc =
          lastCompletedOpId == null ? null : (lastCompletedDescriptor ?? descriptor);
      final effectiveLastGen =
          lastCompletedOpId == null ? null : lastCompletedGeneration;
      final effectiveLastPhase = lastCompletedOpId == null
          ? null
          : (lastCompletedPhase ??
              (phase == 'transitioning' ? 'stable' : phase));

      await store.db.execute('DROP TABLE IF EXISTS auth_authority');
      await store.db.execute('DROP TABLE IF EXISTS auth_transition_preparation');
      if (includeAuthority) {
        await store.db.execute(AuthCommitFence.schema);
        await store.db.insert('auth_authority', {
          'id': 1,
          'format_version': 1,
          'db_incarnation': dbIncarnation,
          'auth_generation': authGeneration,
          'phase': phase,
          'owner_id': phase == 'logged_out' ? null : owner,
          'login_instance': phase == 'logged_out' ? null : loginTag,
          'pending_op_id': pendingOpId,
          'transition_kind': transitionKind,
          'target_descriptor': targetDescriptor,
          'last_completed_op_id': lastCompletedOpId,
          'last_completed_descriptor': effectiveLastDesc,
          'last_completed_generation': effectiveLastGen,
          'last_completed_phase': effectiveLastPhase,
        });
      }
      await store.db.execute(prepSchema);
      await store.db.insert('auth_transition_preparation', {
        'id': 1,
        'producer_version': 1,
        'db_incarnation': dbIncarnation,
        'auth_generation': authGeneration,
        'operation_id': opId,
        'descriptor': descriptor,
        ...?prepOverride,
      });
      return dbIncarnation;
    }

    test('settled 1-row receipt matching stable authority is idle', () async {
      await seedSettled(phase: 'stable', authGeneration: 1);
      expect(await read(), SharedUploadObligations.idle);
    });

    test('settled 1-row receipt matching logged_out authority is idle', () async {
      await seedSettled(
        phase: 'logged_out',
        authGeneration: 2,
        lastCompletedGeneration: 2,
      );
      expect(await read(), SharedUploadObligations.idle);
    });

    test('negative (a): transitioning phase with matching receipt stays outstanding', () async {
      await seedSettled(
        phase: 'transitioning',
        authGeneration: 1,
        lastCompletedGeneration: 1,
        pendingOpId: '99999999-9999-4999-8999-999999999999',
        transitionKind: 'login',
        targetDescriptor: AuthTransitionTarget.login(owner, loginTag).descriptor,
      );
      expect(await read(), SharedUploadObligations.outstanding);
    });

    test('negative (b): reauth_required phase with matching receipt stays outstanding', () async {
      await seedSettled(phase: 'reauth_required', authGeneration: 1);
      expect(await read(), SharedUploadObligations.outstanding);
    });

    test('negative (c): any field mismatch between receipt and authority stays outstanding', () async {
      // operation_id mismatch
      await seedSettled(
        prepOverride: {'operation_id': '11111111-1111-4111-8111-111111111111'},
      );
      expect(await read(), SharedUploadObligations.outstanding);

      // descriptor mismatch
      await seedSettled(
        prepOverride: {'descriptor': AuthTransitionTarget.logout().descriptor},
      );
      expect(await read(), SharedUploadObligations.outstanding);

      // auth_generation mismatch (prep != last_completed_generation)
      await seedSettled(
        authGeneration: 2,
        lastCompletedGeneration: 2,
        prepOverride: {'auth_generation': 1},
      );
      expect(await read(), SharedUploadObligations.outstanding);

      // last_completed_generation != authority.generation
      await seedSettled(
        authGeneration: 2,
        lastCompletedGeneration: 1,
        prepOverride: {'auth_generation': 1},
      );
      expect(await read(), SharedUploadObligations.outstanding);

      // db_incarnation mismatch
      await seedSettled(
        prepOverride: {'db_incarnation': '00000000-0000-4000-8000-000000000000'},
      );
      expect(await read(), SharedUploadObligations.outstanding);

      // producer_version mismatch
      await seedSettled(prepOverride: {'producer_version': 2});
      expect(await read(), SharedUploadObligations.outstanding);
    });

    test('negative (d): missing auth_authority with 1 receipt row stays outstanding', () async {
      await seedSettled(includeAuthority: false);
      expect(await read(), SharedUploadObligations.outstanding);
    });

    test('negative (e): 2 or more preparation rows stays outstanding', () async {
      final dbIncarnation = await seedSettled();
      final descriptor = AuthTransitionTarget.login(owner, loginTag).descriptor;
      await store.db.execute('DROP TABLE auth_transition_preparation');
      await store.db.execute('''CREATE TABLE auth_transition_preparation(
        id INTEGER PRIMARY KEY,
        producer_version INTEGER NOT NULL,
        db_incarnation TEXT NOT NULL,
        auth_generation INTEGER NOT NULL,
        operation_id TEXT NOT NULL,
        descriptor TEXT NOT NULL)''');
      await store.db.insert('auth_transition_preparation', {
        'id': 1,
        'producer_version': 1,
        'db_incarnation': dbIncarnation,
        'auth_generation': 1,
        'operation_id': opId,
        'descriptor': descriptor,
      });
      await store.db.insert('auth_transition_preparation', {
        'id': 2,
        'producer_version': 1,
        'db_incarnation': dbIncarnation,
        'auth_generation': 1,
        'operation_id': opId,
        'descriptor': descriptor,
      });
      expect(await read(), SharedUploadObligations.outstanding);
    });

    test('negative (f): null last_completed_op_id with 1 receipt row stays outstanding', () async {
      await seedSettled(lastCompletedOpId: null);
      expect(await read(), SharedUploadObligations.outstanding);
    });

    test('B1 positive: login receipt superseded by completed officialScope is idle', () async {
      const officialOpId = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
      final officialDesc = AuthTransitionTarget.officialScope(
        owner,
        loginTag,
        'a' * 64,
      ).descriptor;
      await seedSettled(
        phase: 'stable',
        authGeneration: 2,
        lastCompletedGeneration: 2,
        lastCompletedOpId: officialOpId,
        lastCompletedDescriptor: officialDesc,
        prepOverride: {
          'auth_generation': 1,
          'operation_id': opId,
          'descriptor': AuthTransitionTarget.login(owner, loginTag).descriptor,
        },
      );
      expect(await read(), SharedUploadObligations.idle);
    });

    test('B1 negative (1): superseded receipt with prep auth_generation >= last_completed_generation stays outstanding', () async {
      const officialOpId = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
      final officialDesc = AuthTransitionTarget.officialScope(
        owner,
        loginTag,
        'a' * 64,
      ).descriptor;
      for (final prepGen in [2, 3]) {
        await seedSettled(
          phase: 'stable',
          authGeneration: 2,
          lastCompletedGeneration: 2,
          lastCompletedOpId: officialOpId,
          lastCompletedDescriptor: officialDesc,
          prepOverride: {
            'auth_generation': prepGen,
            'operation_id': opId,
            'descriptor': AuthTransitionTarget.login(owner, loginTag).descriptor,
          },
        );
        expect(
          await read(),
          SharedUploadObligations.outstanding,
          reason: 'prep auth_generation=$prepGen must not be superseded by completed gen 2',
        );
      }
    });

    test('B1 negative (2): superseded receipt with mismatched prep login_instance stays outstanding', () async {
      const officialOpId = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
      const otherLoginTag = '99999999-9999-4999-8999-999999999999';
      final officialDesc = AuthTransitionTarget.officialScope(
        owner,
        loginTag,
        'a' * 64,
      ).descriptor;
      await seedSettled(
        phase: 'stable',
        authGeneration: 2,
        lastCompletedGeneration: 2,
        lastCompletedOpId: officialOpId,
        lastCompletedDescriptor: officialDesc,
        prepOverride: {
          'auth_generation': 1,
          'operation_id': opId,
          'descriptor':
              AuthTransitionTarget.login(owner, otherLoginTag).descriptor,
        },
      );
      expect(await read(), SharedUploadObligations.outstanding);
    });

    test('B1 negative (3): superseded receipt rejects non-officialScope or non-64-hex scope in last_completed_descriptor', () async {
      const officialOpId = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
      final badCompletedDescriptors = <String, String>{
        'login descriptor': AuthTransitionTarget.login(owner, loginTag).descriptor,
        'logout descriptor': AuthTransitionTarget.logout().descriptor,
        'non-hex scope': jsonEncode({
          'v': 1,
          'kind': 'officialScope',
          'phase': 'stable',
          'owner': owner,
          'login': loginTag,
          'scope': 'g' * 64,
        }),
        'short scope (63 chars)': jsonEncode({
          'v': 1,
          'kind': 'officialScope',
          'phase': 'stable',
          'owner': owner,
          'login': loginTag,
          'scope': 'a' * 63,
        }),
        'uppercase hex scope': jsonEncode({
          'v': 1,
          'kind': 'officialScope',
          'phase': 'stable',
          'owner': owner,
          'login': loginTag,
          'scope': 'A' * 64,
        }),
      };
      for (final entry in badCompletedDescriptors.entries) {
        await seedSettled(
          phase: 'stable',
          authGeneration: 2,
          lastCompletedGeneration: 2,
          lastCompletedOpId: officialOpId,
          lastCompletedDescriptor: entry.value,
          prepOverride: {
            'auth_generation': 1,
            'operation_id': opId,
            'descriptor': AuthTransitionTarget.login(owner, loginTag).descriptor,
          },
        );
        expect(
          await read(),
          SharedUploadObligations.outstanding,
          reason: 'last_completed_descriptor=${entry.key} must stay outstanding',
        );
      }
    });
  });

  group('v2.7.5 operational and neutral meta keys (P0-4)', () {
    final digest = 'a' * 64;
    const owner = '11111111-1111-4111-8111-111111111111';

    String fingerprint(String owner) => sha256
        .convert(utf8.encode('sr-community-account|v1|$owner'))
        .toString()
        .substring(0, 32);

    ({
      String id,
      String base,
      Map<String, Object?> row,
    }) catchupPass({String phase = 'done'}) {
      const local = '22222222-2222-4222-8222-222222222222';
      const connection = 'conn-1';
      const grant = 'grant-1';
      const epoch = 1;
      final fp = fingerprint(owner);
      final base = sha256
          .convert(
            utf8.encode(
              [owner, fp, digest, local, connection, epoch, grant].join('␟'),
            ),
          )
          .toString()
          .substring(0, 32);
      final job = 'consent_catchup:$fp:$grant:$digest';
      return (
        id: '$base#1',
        base: base,
        row: {
          'v': 3,
          'ver': 1,
          'binding': {
            'owner_id': owner,
            'fp': fp,
            'dataset': digest,
            'local': local,
            'connection': connection,
            'epoch': epoch,
            'grant': grant,
          },
          'job': job,
          'phase': phase,
          'cursor': '',
          'count': 0,
          'rebind_done': false,
          'created_at': _time,
        },
      );
    }

    test('last_status_work_at valid UTC timestamps are idle', () async {
      for (final ok in [
        '2026-12-10T23:01:52.296466Z',
        '2026-12-10T23:01:52.296Z',
      ]) {
        await store.setMeta('last_status_work_at', ok);
        expect(await read(), SharedUploadObligations.idle, reason: ok);
      }
    });

    test('last_status_work_at non-UTC or non-canonical is unknown', () async {
      for (final bad in [
        '2026-12-10T23:01:52.296+09:00',
        '2026-12-10 23:01:52.296Z',
        '2026-12-10T23:01:52.2960Z',
        '2026-12-10T23:01:52Z',
      ]) {
        await store.setMeta('last_status_work_at', bad);
        expect(await read(), SharedUploadObligations.unknown, reason: bad);
      }
    });

    test('raw_backfill_pace valid is idle and damaged is unknown', () async {
      await store.setMeta(
        'raw_backfill_pace',
        jsonEncode({'day': '2026-12-10', 'fg': 3, 'bg': 2}),
      );
      expect(await read(), SharedUploadObligations.idle);
      await store.setMeta(
        'raw_backfill_pace',
        jsonEncode({'day': '2026-12-10', 'fg': -1, 'bg': 2}),
      );
      expect(await read(), SharedUploadObligations.unknown);
      await store.setMeta(
        'raw_backfill_pace',
        jsonEncode({'day': '12/10/2026', 'fg': 1, 'bg': 2}),
      );
      expect(await read(), SharedUploadObligations.unknown);
    });

    test(
      'raw_backfill_progress_call valid is idle and damaged is unknown',
      () async {
        final progress = jsonEncode([
          'uploading',
          null,
          null,
          'ok',
          true,
          false,
          false,
        ]);
        await store.setMeta(
          'raw_backfill_progress_call',
          jsonEncode({'day': '2026-12-10', 'at': 17, 'key': progress}),
        );
        expect(await read(), SharedUploadObligations.idle);
        await store.setMeta(
          'raw_backfill_progress_call',
          jsonEncode({
            'day': '2026-12-10',
            'at': 17,
            'key': jsonEncode(['uploading', null, null, 'ok', true]),
          }),
        );
        expect(await read(), SharedUploadObligations.unknown);
      },
    );

    test('upload_pause valid is idle and damaged is unknown', () async {
      await store.setMeta(
        'upload_pause',
        jsonEncode({
          'paused': true,
          'resume_at': null,
          'wake_at': null,
          'message': '점검 중',
          'source': 'status',
          'saved_at': 123,
        }),
      );
      expect(await read(), SharedUploadObligations.idle);
      await store.setMeta(
        'upload_pause',
        jsonEncode({
          'paused': false,
          'resume_at': null,
          'wake_at': null,
          'message': null,
          'source': 'status',
          'saved_at': 123,
        }),
      );
      expect(await read(), SharedUploadObligations.unknown);
    });

    test('cloud_availability valid keys are idle and damaged is unknown', () async {
      const ns = '0123456789abcdef';
      for (final entry in {
        'cloud_availability:$ns': _time,
        'cloud_availability:unconfigured:failures': '3',
        'cloud_availability:$ns:server_wait_v1': '503',
        'cloud_availability:$ns:failures': '1',
      }.entries) {
        await store.setMeta(entry.key, entry.value);
      }
      expect(await read(), SharedUploadObligations.idle);
      await store.setMeta('cloud_availability:$ns:failures', '0');
      expect(await read(), SharedUploadObligations.unknown);
      await store.setMeta('cloud_availability:$ns:failures', '1');
      await store.setMeta('cloud_availability:$ns:server_wait_v1', '500');
      expect(await read(), SharedUploadObligations.unknown);
      await store.setMeta('cloud_availability:$ns:server_wait_v1', '503');
      await store.setMeta('cloud_availability:$ns', 'not-a-time');
      expect(await read(), SharedUploadObligations.unknown);
    });

    test('pc_import_current valid is idle and damaged is unknown', () async {
      await store.setMeta(
        'pc_import_current:$owner',
        'source-rebuild-2026-10-11.1',
      );
      expect(await read(), SharedUploadObligations.idle);
      await store.db.delete(
        'meta',
        where: 'key = ?',
        whereArgs: ['pc_import_current:$owner'],
      );
      await store.setMeta('pc_import_current:not-a-uuid', 'source-rebuild');
      expect(await read(), SharedUploadObligations.unknown);
      await store.db.delete(
        'meta',
        where: 'key = ?',
        whereArgs: ['pc_import_current:not-a-uuid'],
      );
      await store.setMeta('pc_import_current:$owner', '');
      expect(await read(), SharedUploadObligations.unknown);
    });

    test('consent_record_pending valid fingerprint is outstanding, damage unknown', () async {
      for (final key in ['consent_record_pending', 'consent_record_pending_v1']) {
        await store.setMeta(key, 'a' * 32);
        expect(await read(), SharedUploadObligations.outstanding, reason: key);
        await store.setMeta(key, 'not-a-fingerprint');
        expect(await read(), SharedUploadObligations.unknown, reason: key);
        await store.db.delete('meta', where: 'key = ?', whereArgs: [key]);
      }
    });

    test('v3_activation valid is idle and damaged is unknown', () async {
      final key = 'v3_activation:$owner/$digest';
      await store.setMeta(key, jsonEncode({'since': _time}));
      expect(await read(), SharedUploadObligations.idle);
      await store.setMeta(
        key,
        jsonEncode({
          'since': _time,
          'contributor_fingerprint': fingerprint(owner),
        }),
      );
      expect(await read(), SharedUploadObligations.idle);
      await store.setMeta(
        key,
        jsonEncode({
          'since': _time,
          'contributor_fingerprint': 'b' * 32,
        }),
      );
      expect(await read(), SharedUploadObligations.unknown);
      await store.setMeta(key, jsonEncode({'since': '2026-12-02'}));
      expect(await read(), SharedUploadObligations.unknown);
    });

    test('official_account_change_receipt valid is idle and damaged is unknown', () async {
      const opId = '33333333-3333-4333-8333-333333333333';
      Map<String, Object?> receipt() => {
        'v': 1,
        'operation_id': opId,
        'owner': owner,
        'generation': '0',
        'effects': [
          {
            'effect': 'deactivated',
            'before': null,
            'after': {
              'id': 1,
              'state': 'inactive',
              'writer_epoch': null,
              'verified_at': null,
              'inactive_reason': 'official_account_change',
              'contributor_fingerprint': null,
              'connection_id': null,
              'dataset_key': null,
              'consent_grant_id': null,
              'policy_version': null,
              'consent_text_sha256': null,
              'source_app': null,
              'source_mode': null,
            },
            'before_dataset': '',
            'after_dataset': '',
          },
        ],
      };
      final key = 'official_account_change_receipt:$opId';
      await store.setMeta(key, jsonEncode(receipt()));
      expect(await read(), SharedUploadObligations.idle);
      await store.setMeta(
        key,
        jsonEncode({...receipt(), 'effects': const []}),
      );
      expect(await read(), SharedUploadObligations.unknown);
    });

    test('ccpass done/superseded is idle and rebinding/rebound/handed is outstanding', () async {
      for (final phase in ['done', 'superseded']) {
        final pass = catchupPass(phase: phase);
        await store.setMeta('ccpass:${pass.id}', jsonEncode(pass.row));
        expect(await read(), SharedUploadObligations.idle, reason: phase);
      }
      for (final phase in ['rebinding', 'rebound', 'handed']) {
        final pass = catchupPass(phase: phase);
        await store.setMeta('ccpass:${pass.id}', jsonEncode(pass.row));
        expect(await read(), SharedUploadObligations.outstanding, reason: phase);
      }
    });

    test('ccpass damaged is unknown', () async {
      final pass = catchupPass();
      await store.setMeta(
        'ccpass:${pass.id}',
        jsonEncode({...pass.row, 'count': -1}),
      );
      expect(await read(), SharedUploadObligations.unknown);
    });

    test('ccpassk valid pointer is idle and broken is unknown', () async {
      final pass = catchupPass();
      await store.setMeta('ccpass:${pass.id}', jsonEncode(pass.row));
      await store.setMeta('ccpassk:${pass.base}', '1');
      expect(await read(), SharedUploadObligations.idle);
      await store.setMeta('ccpassk:${pass.base}', '0');
      expect(await read(), SharedUploadObligations.unknown);
    });

    test('ccjobp valid list is idle and broken is unknown', () async {
      final pass = catchupPass();
      final suffix = sha256
          .convert(utf8.encode(pass.row['job'] as String))
          .toString()
          .substring(0, 32);
      await store.setMeta('ccpass:${pass.id}', jsonEncode(pass.row));
      await store.setMeta('ccjobp:$suffix', jsonEncode([pass.id]));
      expect(await read(), SharedUploadObligations.idle);
      await store.setMeta(
        'ccjobp:$suffix',
        jsonEncode(['44444444-4444-4444-8444-444444444444#1']),
      );
      expect(await read(), SharedUploadObligations.unknown);
    });

    test('ccjobx and ccrate valid are idle and damaged is unknown', () async {
      await store.setMeta(
        'ccjobx:${'b' * 32}',
        jsonEncode({
          'v': 3,
          'ver': 1,
          'state': 'superseded_by_grant',
          'by': 'newer_grant',
          'at': _time,
        }),
      );
      await store.setMeta(
        'ccrate:${'c' * 64}',
        jsonEncode({
          'rolls': [0, 1, 2],
        }),
      );
      expect(await read(), SharedUploadObligations.idle);
      await store.setMeta(
        'ccjobx:${'b' * 32}',
        jsonEncode({
          'v': 3,
          'ver': 1,
          'state': 'unknown',
          'by': 'newer_grant',
          'at': _time,
        }),
      );
      expect(await read(), SharedUploadObligations.unknown);
    });

    test('ccm markers valid are idle and damaged is unknown', () async {
      final pass = catchupPass();
      await store.setMeta('ccm:${pass.id}:report-1:${'d' * 64}', _event);
      await store.setMeta(
        'ccm:${pass.id}:report-2:rr7',
        '77777777-7777-4777-8777-777777777777',
      );
      expect(await read(), SharedUploadObligations.idle);
      await store.setMeta('ccm:${pass.id}:report-1:${'d' * 64}', 'not-a-uuid');
      expect(await read(), SharedUploadObligations.unknown);
    });

    test('rebuild_manifest finished run is idle, missing run is unknown', () async {
      const run = '33333333-3333-4333-8333-333333333333';
      const localId = '44444444-4444-4444-8444-444444444444';
      await store.db.insert('rebuild_jobs', {
        'run_id': run,
        'required_version': 'v1',
        'local_dataset_id': localId,
        'source_account_namespace': 'ns',
        'state': 'completed',
        'updated_at': _time,
        'completed_at': _time,
        'list_complete': 1,
        'counts_json': '{}',
      });
      await store.setMeta('rebuild_manifest:$run', '{}');
      expect(await read(), SharedUploadObligations.idle);
      await store.setMeta('rebuild_manifest:missing-run', '{}');
      expect(await read(), SharedUploadObligations.unknown);
      await store.setMeta('rebuild_manifest:$run', '[]');
      expect(await read(), SharedUploadObligations.unknown);
    });

    test('rebuild_manifest open run is outstanding', () async {
      const run = '55555555-5555-4555-8555-555555555555';
      const localId = '66666666-6666-4666-8666-666666666666';
      await store.db.insert('rebuild_jobs', {
        'run_id': run,
        'required_version': 'v1',
        'local_dataset_id': localId,
        'source_account_namespace': 'ns',
        'state': 'listing',
        'updated_at': _time,
        'list_complete': 0,
        'counts_json': '{}',
      });
      await store.setMeta('rebuild_manifest:$run', '{}');
      expect(await read(), SharedUploadObligations.outstanding);
    });
  });

  group('real v2.7.5 v3 shared seed (P0-4)', () {
    final digest = 'a' * 64;
    const owner = '11111111-1111-4111-8111-111111111111';
    const loginTag = '88888888-8888-4888-8888-888888888888';
    const prepOpId = '77777777-7777-4777-8777-777777777777';
    const prepSchema = '''CREATE TABLE IF NOT EXISTS auth_transition_preparation(
      id INTEGER PRIMARY KEY CHECK(id=1),
      producer_version INTEGER NOT NULL,
      db_incarnation TEXT NOT NULL,
      auth_generation INTEGER NOT NULL,
      operation_id TEXT NOT NULL,
      descriptor TEXT NOT NULL)''';

    String fingerprint(String owner) => sha256
        .convert(utf8.encode('sr-community-account|v1|$owner'))
        .toString()
        .substring(0, 32);

    Future<void> seed({
      required String passPhase,
      bool consentPending = false,
      Map<String, String> extra = const {},
    }) async {
      final dbIncarnation = (await store.meta('db_incarnation'))!;
      await store.db.execute('DROP TABLE IF EXISTS auth_authority');
      await store.db.execute('DROP TABLE IF EXISTS auth_transition_preparation');
      await store.db.execute(AuthCommitFence.schema);
      await store.db.insert('auth_authority', {
        'id': 1,
        'format_version': 1,
        'db_incarnation': dbIncarnation,
        'auth_generation': 1,
        'phase': 'stable',
        'owner_id': owner,
        'login_instance': loginTag,
        'last_completed_op_id': prepOpId,
        'last_completed_descriptor': AuthTransitionTarget.login(
          owner,
          loginTag,
        ).descriptor,
        'last_completed_generation': 1,
        'last_completed_phase': 'stable',
      });
      await store.db.execute(prepSchema);
      await store.db.insert('auth_transition_preparation', {
        'id': 1,
        'producer_version': 1,
        'db_incarnation': dbIncarnation,
        'auth_generation': 1,
        'operation_id': prepOpId,
        'descriptor': AuthTransitionTarget.login(owner, loginTag).descriptor,
      });

      final fp = fingerprint(owner);
      const local = '22222222-2222-4222-8222-222222222222';
      const connection = 'conn-1';
      const grant = 'grant-1';
      const epoch = 1;
      final base = sha256
          .convert(
            utf8.encode(
              [owner, fp, digest, local, connection, epoch, grant].join('␟'),
            ),
          )
          .toString()
          .substring(0, 32);
      final passId = '$base#1';
      final job = 'consent_catchup:$fp:$grant:$digest';
      final jobpSuffix = sha256
          .convert(utf8.encode(job))
          .toString()
          .substring(0, 32);
      final pass = {
        'v': 3,
        'ver': 1,
        'binding': {
          'owner_id': owner,
          'fp': fp,
          'dataset': digest,
          'local': local,
          'connection': connection,
          'epoch': epoch,
          'grant': grant,
        },
        'job': job,
        'phase': passPhase,
        'cursor': '',
        'count': 0,
        'rebind_done': false,
        'created_at': _time,
      };
      final meta = <String, String>{
        'last_status_work_at': '2026-12-10T23:01:52.296466Z',
        'raw_backfill_pace': jsonEncode({
          'day': '2026-12-10',
          'fg': 3,
          'bg': 1,
        }),
        'raw_backfill_progress_call': jsonEncode({
          'day': '2026-12-10',
          'at': 17,
          'key': jsonEncode([
            'uploading',
            null,
            null,
            'ok',
            true,
            false,
            false,
          ]),
        }),
        'upload_pause': jsonEncode({
          'paused': true,
          'resume_at': null,
          'wake_at': null,
          'message': '점검 중',
          'source': 'status',
          'saved_at': 123,
        }),
        'cloud_availability:0123456789abcdef': _time,
        'cloud_availability:0123456789abcdef:failures': '2',
        'cloud_availability:unconfigured:server_wait_v1': '503',
        'v3_activation:$_event/$digest': jsonEncode({
          'since': _time,
          'contributor_fingerprint': fingerprint(_event),
        }),
        'ccpass:$passId': jsonEncode(pass),
        'ccpassk:$base': '1',
        'ccjobp:$jobpSuffix': jsonEncode([passId]),
        'ccrate:${'c' * 64}': jsonEncode({
          'rolls': [0, 1],
        }),
        'ccm:$passId:report-1:${'d' * 64}': _event,
        ...extra,
      };
      if (consentPending) meta['consent_record_pending_v1'] = 'a' * 32;
      for (final entry in meta.entries) {
        await store.setMeta(entry.key, entry.value);
      }
    }

    test('all obligations complete opens V4 (idle)', () async {
      await seed(passPhase: 'done');
      expect(await read(), SharedUploadObligations.idle);
    });

    test('unfinished ccpass keeps the obligation (outstanding)', () async {
      await seed(passPhase: 'rebinding');
      expect(await read(), SharedUploadObligations.outstanding);
    });

    test('pending consent record keeps the obligation (outstanding)', () async {
      await seed(passPhase: 'done', consentPending: true);
      expect(await read(), SharedUploadObligations.outstanding);
    });

    test('damaged operational value fails closed (unknown)', () async {
      await seed(
        passPhase: 'done',
        extra: {'last_status_work_at': 'not-a-time'},
      );
      expect(await read(), SharedUploadObligations.unknown);
    });
  });
}
