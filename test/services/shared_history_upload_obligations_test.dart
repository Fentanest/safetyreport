import 'dart:convert';
import 'dart:io';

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
}
