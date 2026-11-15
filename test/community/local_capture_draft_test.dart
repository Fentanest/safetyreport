import 'package:safetyreport/community/capture/capture_retry_store.dart';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/capture/local_capture_draft.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/gate/access_evidence.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'v3/normal_source_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late NormalSourceFixture f;
  late SharingStatusService sharing;
  int server = 0;
  late Map<String, Object?> recorded;
  setUp(() async {
    f = NormalSourceFixture();
    await f.open();
    server = 0;
    await f.store.setMeta('db_incarnation', 'draft-db');
    recorded = {
      'grant_id': f.scope.consentGrantId,
      'owner_id': f.scope.ownerId,
      'dataset_key': f.scope.datasetKey,
      'local_dataset_id': f.scope.localDatasetId,
      'db_incarnation': 'draft-db',
      'contributor_fingerprint': f.context['contributor_fingerprint'],
      'connection_id': f.context['connection_id'],
      'writer_epoch': 7,
      'revocation_revision': 0,
    };
    sharing = SharingStatusService(
      store: f.store,
      serverCheck: () async {
        server++;
        throw StateError('server must not be awaited by capture');
      },
    );
  });
  tearDown(() => f.close());
  Future<LocalCaptureDraft> origin() => LocalCaptureDraft.beforeFetch(
    sharing: sharing,
    store: f.store,
    projectNamespace: f.scope.projectNamespace,
  );
  Future<SavedDetail> save(LocalCaptureDraft draft) {
    final body = <String, dynamic>{
      'C_NO': 'draft-report',
      'STTEMNT_NO': 'SPP-2611-00000001',
      'C_NOW': 10,
      'C_TITLE': '합성 신고',
      'C_DATE': '2026-11-01',
      'C_A_CONTENTS': '합성 내용',
      'answers': [
        {
          'C_MANAGER_TYPE_NM': '수용',
          'C_MANAGE_ORG_NAME': '시험기관',
          'C_MANAGE_CONTENTS': '답변',
          'C_DATE': '2026-11-02',
        },
      ],
    };
    return SyncEngine.captureAndSaveDetail(
      cNo: 'draft-report',
      item: const {},
      detail: body,
      envelope: {'result': body},
      rawFileDir: f.dir,
      trigger: 'realtime',
      tracker: CaptureTracker(),
      communityStore: f.store,
      retryFile: File('${f.dir.path}/retry.json'),
      projectNamespace: f.scope.projectNamespace,
      localDraft: draft,
    );
  }

  for (final state in ['unselected', 'selected-only', 'revoked']) {
    test(
      '$state: private raw succeeds; shared journal/outbox/witness and fresh check are zero',
      () async {
        if (state == 'unselected') SharedPreferences.setMockInitialValues({});
        if (state == 'revoked') {
          await f.store.setMeta(
            localCaptureOriginMetaKey,
            jsonEncode({'revocation_revision': 1}),
          );
        }
        final fixed = await origin();
        expect(fixed.hasKnownGrant, isFalse);
        final saved = await save(fixed);
        expect(saved.capture, isNull);
        expect(saved.rawReady, isTrue);
        expect(await f.personal.query('reports'), hasLength(1));
        expect(await f.personal.query('report_detail_raw'), hasLength(1));
        expect(await f.store.db.query('source_journal'), isEmpty);
        expect(await f.store.db.query('outbox'), isEmpty);
        expect(server, 0);
        expect(
          await f.personal.rawQuery(
            "SELECT key FROM sync_meta WHERE key GLOB 'community_capture_commit_v1:*'",
          ),
          isEmpty,
        );
      },
    );
  }
  test(
    'known final grant: fresh raw preserved without cached capability; outbox promotion zero',
    () async {
      await f.store.setMeta(localCaptureOriginMetaKey, jsonEncode(recorded));
      final fixed = await origin();
      expect(fixed.hasKnownGrant, isTrue);
      await f.store.db.delete(
        'meta',
        where: 'key=?',
        whereArgs: ['ingest_status'],
      );
      final saved = await save(fixed);
      expect(saved.capture!.eventId, isNotNull);
      final row = (await f.store.db.query('source_journal')).single;
      expect(row['personal_save_state'], 'saved');
      expect(row['consent_grant_id'], recorded['grant_id']);
      expect(row['raw_event_json'], isNotNull);
      expect(await f.store.db.query('outbox'), isEmpty);
      expect(server, 0);
      final witness = (await f.personal.rawQuery(
        "SELECT value FROM sync_meta WHERE key GLOB 'community_capture_commit_v1:*'",
      )).single;
      expect(
        (jsonDecode(witness['value'] as String) as Map)['event_id'],
        row['event_id'],
      );
    },
  );
  for (final retained in ['empty', 'same-scope', 'foreign-scope']) {
    test(
      'inactive $retained context cannot stop private save or authorize transmission',
      () async {
        await f.store.setMeta(localCaptureOriginMetaKey, jsonEncode(recorded));
        if (retained == 'empty') {
          await f.store.db.delete('context');
        } else if (retained == 'foreign-scope') {
          await f.store.setContext({
            ...f.context,
            'dataset_key': 'foreign-dataset',
          });
        }
        await f.store.deactivateContext('gate:needs_foreground');
        final inactive = (await f.store.context())!;
        expect(inactive['state'], 'inactive');
        expect(
          inactive['dataset_key'],
          retained == 'empty'
              ? isNull
              : retained == 'foreign-scope'
              ? 'foreign-dataset'
              : recorded['dataset_key'],
        );
        final fixed = await origin();
        final result = await save(fixed);
        expect(result.rawReady, true);
        expect(await f.personal.query('reports'), hasLength(1));
        expect(await f.personal.query('report_detail_raw'), hasLength(1));
        final journals = await f.store.db.query('source_journal');
        if (retained == 'foreign-scope') {
          expect(fixed.hasKnownGrant, false);
          expect(journals, isEmpty);
        } else {
          expect(fixed.hasKnownGrant, true);
          expect(journals.single['personal_save_state'], 'saved');
          expect(journals.single['consent_grant_id'], recorded['grant_id']);
        }
        expect(await f.store.db.query('outbox'), isEmpty);
        expect(await f.store.db.query('v3_source_queue'), isEmpty);
        expect(server, 0);
      },
    );
  }
  test(
    'active context identity mismatch still rejects a draft before private save',
    () async {
      await f.store.setMeta(localCaptureOriginMetaKey, jsonEncode(recorded));
      await f.store.setContext({
        ...f.context,
        'dataset_key': 'foreign-dataset',
      });
      await expectLater(origin(), throwsA(isA<CaptureStoreUnavailable>()));
      expect(await f.personal.query('reports'), isEmpty);
      expect(await f.store.db.query('source_journal'), isEmpty);
      expect(server, 0);
    },
  );
  test(
    'active context null value still rejects a draft before private save',
    () async {
      await f.store.setMeta(localCaptureOriginMetaKey, jsonEncode(recorded));
      await f.store.setContext({...f.context, 'dataset_key': null});
      final active = await f.store.context();
      expect(active!['state'], 'active');
      expect(active['dataset_key'], isNull);
      await expectLater(origin(), throwsA(isA<CaptureStoreUnavailable>()));
      expect(await f.personal.query('reports'), isEmpty);
      expect(await f.store.db.query('source_journal'), isEmpty);
      expect(server, 0);
    },
  );
  test(
    'mid-response consent cannot relabel the original scope-less response',
    () async {
      final fixed = await origin();
      expect(fixed.hasKnownGrant, isFalse);
      await f.store.setMeta(localCaptureOriginMetaKey, jsonEncode(recorded));
      await save(fixed);
      expect(await f.store.db.query('source_journal'), isEmpty);
      expect(server, 0);
    },
  );
  for (final transition in ['revoke', 'new-grant']) {
    test(
      '$transition during response: private save continues; original/new grant draft zero',
      () async {
        await f.store.setMeta(localCaptureOriginMetaKey, jsonEncode(recorded));
        final fixed = await origin();
        await f.store.setMeta(
          localCaptureOriginMetaKey,
          jsonEncode(
            transition == 'revoke'
                ? {'revocation_revision': 1}
                : {
                    ...recorded,
                    'grant_id': 'different-grant',
                    'revocation_revision': 1,
                  },
          ),
        );
        final result = await save(fixed);
        expect(result.capture, isNull);
        expect(await f.personal.query('reports'), hasLength(1));
        expect(await f.store.db.query('source_journal'), isEmpty);
        expect(await f.store.db.query('outbox'), isEmpty);
        expect(server, 0);
      },
    );
  }
  test('connection-only change preserves the original draft binding', () async {
    await f.store.setMeta(localCaptureOriginMetaKey, jsonEncode(recorded));
    final fixed = await origin();
    await f.store.setMeta(
      localCaptureOriginMetaKey,
      jsonEncode({...recorded, 'connection_id': 'new', 'writer_epoch': 8}),
    );
    await f.store.setContext({
      ...f.context,
      'connection_id': 'new',
      'writer_epoch': 8,
    });
    await save(fixed);
    final row = (await f.store.db.query('source_journal')).single;
    expect(row['connection_id'], recorded['connection_id']);
    expect(row['writer_epoch'], 7);
    expect(server, 0);
  });
  for (final boundary in ['before-fetch', 'during-response']) {
    test(
      'confirmed sharing rejection $boundary keeps private save and produces zero journal despite retained grant row',
      () async {
        await f.store.setMeta(localCaptureOriginMetaKey, jsonEncode(recorded));
        final evidence = AccessEvidence(
          f.store,
          await SharedPreferences.getInstance(),
        );
        if (boundary == 'before-fetch') {
          await evidence.reject('consent_revoked');
        }
        final fixed = await origin();
        if (boundary == 'before-fetch') {
          expect(
            fixed.sharingStopReason,
            'sharing_changed',
            reason:
                'known revocation is settled in the D235 consumer; other sharing holds remain undetermined',
          );
        }
        if (boundary == 'during-response') {
          await evidence.reject('consent_revoked');
        }
        expect(
          await f.store.meta('access_explicit_denial_v1'),
          'consent_revoked',
        );
        expect((await f.store.context())!['state'], 'inactive');
        expect(
          (await f.store.context())!['consent_grant_id'],
          recorded['grant_id'],
        );
        final result = await save(fixed);
        expect(result.rawReady, true);
        expect(result.capture, isNull);
        expect(await f.personal.query('reports'), hasLength(1));
        expect(await f.personal.query('report_detail_raw'), hasLength(1));
        expect(await f.store.db.query('source_journal'), isEmpty);
        expect(await f.store.db.query('outbox'), isEmpty);
        expect(await f.store.db.query('v3_source_queue'), isEmpty);
        expect(
          await f.personal.rawQuery(
            "SELECT key FROM sync_meta WHERE key GLOB 'community_capture_commit_v1:*'",
          ),
          isEmpty,
        );
        expect(server, 0);
      },
    );
  }
  test(
    'unavailable origin errors before fetch; never none or fake saved',
    () async {
      await f.store.setMeta(localCaptureOriginMetaKey, 'broken-json');
      await expectLater(origin(), throwsA(isA<CaptureStoreUnavailable>()));
      expect(await f.personal.query('reports'), isEmpty);
      expect(server, 0);
    },
  );
}
