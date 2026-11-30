import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:safetyreport/community/capture/capture_retry_store.dart';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/capture/local_capture_draft.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/gate/access_evidence.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'v3/normal_source_fixture.dart';
import '../support/capture_judge.dart';

/// 로컬 선택 기록 읽기가 실패하는 판정.
class _UnreadableSelection extends SharingStatusService {
  @override
  Future<bool> mayQueryServer() async => throw StateError('prefs broken');
}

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
  // UPLOAD 검수 P3-1: 개인 저장 뒤 공유 관측의 '개인 저장됨' 표시가 실패하면 삼키지 않고
  // 원래 오류 종류를 진단에 남기며, 공유 대기(sharingPending)로 돌려주고 재시도 의도를 둔다.
  test(
    'known final grant: a failed personal-save mark is recorded and leaves sharing pending',
    () async {
      await f.store.setMeta(localCaptureOriginMetaKey, jsonEncode(recorded));
      final fixed = await origin();
      expect(fixed.hasKnownGrant, isTrue);
      await f.store.db.execute(
        "CREATE TRIGGER fail_mark BEFORE UPDATE OF personal_save_state ON source_journal "
        "WHEN NEW.personal_save_state='saved' BEGIN SELECT RAISE(ABORT, 'disk full'); END",
      );
      final lines = <String>[];
      final previousSink = RuntimeDiagnostics.sink;
      RuntimeDiagnostics.sink = lines.add;
      addTearDown(() => RuntimeDiagnostics.sink = previousSink);
      final saved = await save(fixed);
      expect(saved.capture!.eventId, isNotNull);
      expect(saved.sharingPending, isTrue, reason: '공유는 다시 해야 한다');
      expect(await f.personal.query('reports'), hasLength(1), reason: '개인 저장은 끝났다');
      final row = (await f.store.db.query('source_journal')).single;
      expect(row['personal_save_state'], isNot('saved'));
      final failed = lines
          .where((l) => l.contains('"stage":"error"'))
          .toList();
      expect(failed, hasLength(1), reason: '원래 오류를 진단에 한 번 남긴다');
      expect(failed.single, contains('"error":"sqlite"'));
      expect(failed.single, contains('"code":"personal_save_mark_failed"'));
      expect(
        await CaptureRetryStore.captureRetryIds(
          File('${f.dir.path}/retry.json'),
        ),
        contains('draft-report'),
        reason: '공유 재시도 의도는 지우지 않는다',
      );
    },
  );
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

  // D235: 공유 쪽이 정해졌는가에 따라 재시도 의도를 지우거나 남긴다.
  group('D235 sharing settled vs undetermined', () {
    File retryFile() => File('${f.dir.path}/retry.json');
    Future<Set<String>> intents() =>
        CaptureRetryStore.captureRetryIds(retryFile());

    test('연동 안 함(원 결정 none): 개인 저장 뒤 의도를 지운다', () async {
      SharedPreferences.setMockInitialValues({});
      final draft = await origin();
      expect(draft.hasKnownGrant, isFalse);
      expect(draft.sharingSettled, isTrue);
      await save(draft);
      expect(await f.personal.query('reports'), hasLength(1));
      expect(await intents(), isEmpty);
      expect(await f.store.db.query('source_journal'), isEmpty);
    });

    test('판정 서비스 없음(개인만 돈 실행): 개인 저장은 하고 의도를 남긴다 → 다음 수집이 소비해 공유 관측을 만든다', () async {
      await f.store.setMeta(localCaptureOriginMetaKey, jsonEncode(recorded));
      final personalOnly = await LocalCaptureDraft.beforeFetch(
        sharing: personalOnlyInTest,
        store: f.store,
        projectNamespace: f.scope.projectNamespace,
      );
      expect(personalOnly.sharingSettled, isFalse);
      await save(personalOnly);
      expect(await f.personal.query('reports'), hasLength(1));
      expect(await f.store.db.query('source_journal'), isEmpty);
      expect(await intents(), contains('draft-report'),
          reason: '연동한 폰의 공유 관측을 다시 만들 길은 이 의도뿐이다');
      // 다음 수집(같은 원 grant로 가져오기 전에 고정, 새 응답으로 저장)이 의도를 소비한다.
      final next = await origin();
      expect(next.hasKnownGrant, isTrue);
      final saved = await save(next);
      expect(saved.capture?.eventId, isNotNull);
      final row = (await f.store.db.query('source_journal')).single;
      expect(row['consent_grant_id'], recorded['grant_id']);
      expect(await intents(), isEmpty);
      expect(await f.store.db.query('outbox'), isEmpty);
      expect(server, 0);
    });

    test('로컬 선택 기록을 읽지 못함: 연동 안 함으로 보지 않고 의도를 남긴다', () async {
      final unreadable = _UnreadableSelection();
      final draft = await LocalCaptureDraft.beforeFetch(
        sharing: unreadable,
        store: f.store,
        projectNamespace: f.scope.projectNamespace,
      );
      expect(draft.hasKnownGrant, isFalse);
      expect(draft.sharingSettled, isFalse);
      await save(draft);
      expect(await f.personal.query('reports'), hasLength(1));
      expect(await intents(), contains('draft-report'));
    });

    test('저장 중 철회(원 결정): 공유 쪽이 정해져 의도를 지운다', () async {
      await f.store.setMeta(localCaptureOriginMetaKey, jsonEncode(recorded));
      final fixed = await origin();
      await f.store.setMeta(
        localCaptureOriginMetaKey,
        jsonEncode({'revocation_revision': 1}),
      );
      final result = await save(fixed);
      expect(result.capture, isNull);
      expect(await intents(), isEmpty);
    });

    test('남은 연결값 모순(비활성 context): 공유만 보류, 개인 저장 진행, 의도는 남긴다', () async {
      await f.store.setMeta(localCaptureOriginMetaKey, jsonEncode(recorded));
      await f.store.setContext({...f.context, 'dataset_key': 'foreign-dataset'});
      await f.store.deactivateContext('gate:needs_foreground');
      final draft = await origin();
      expect(draft.hasKnownGrant, isFalse);
      expect(draft.sharingStopReason, 'context_mismatch');
      expect(draft.sharingSettled, isFalse, reason: '보류는 원 결정이 아니다');
      await save(draft);
      expect(await f.personal.query('reports'), hasLength(1));
      expect(await f.store.db.query('source_journal'), isEmpty);
      expect(await intents(), contains('draft-report'));
    });

    test('저장 중 남은 연결값 모순이 생겨도(발급 tx) 원 결정이 아니라 의도를 남긴다', () async {
      await f.store.setMeta(localCaptureOriginMetaKey, jsonEncode(recorded));
      final fixed = await origin();
      expect(fixed.hasKnownGrant, isTrue);
      await f.store.setContext({...f.context, 'dataset_key': 'foreign-dataset'});
      await f.store.deactivateContext('gate:needs_foreground');
      final result = await save(fixed);
      expect(result.capture, isNull);
      expect(await f.personal.query('reports'), hasLength(1));
      expect(await intents(), contains('draft-report'));
    });

    test('서비스 없는 isolate의 좁은 판정: SharingStatusService가 아니고 로컬만 읽는다', () async {
      final judge = backgroundCaptureJudge(store: f.store);
      expect(judge, isNot(isA<SharingStatusService>()),
          reason: '전송·업로드 경로에 넘길 수 없다');
      // 고르지 않은 폰: 공유 흔적 0, 의도 지움.
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      final none = await LocalCaptureDraft.beforeFetch(
        sharing: judge,
        store: f.store,
        projectNamespace: f.scope.projectNamespace,
      );
      expect(none.hasKnownGrant, isFalse);
      expect(none.sharingSettled, isTrue);
      await save(none);
      expect(await f.store.db.query('source_journal'), isEmpty);
      expect(await intents(), isEmpty);
      // 고른 폰(서버 판정 없이): 원 grant의 로컬 관측만(보내지 않음).
      SharedPreferences.setMockInitialValues({'sharing_selected_v1': true});
      await f.store.setMeta(localCaptureOriginMetaKey, jsonEncode(recorded));
      final known = await LocalCaptureDraft.beforeFetch(
        sharing: judge,
        store: f.store,
        projectNamespace: f.scope.projectNamespace,
      );
      expect(known.hasKnownGrant, isTrue);
      await save(known);
      final row = (await f.store.db.query('source_journal')).single;
      expect(row['consent_grant_id'], recorded['grant_id']);
      expect(await f.store.db.query('outbox'), isEmpty);
      expect(server, 0);
    });

    // 검수 P2-2: 판정을 얻지 못하면 null이 아니라 이유를 가진 개인 전용 값이다. 그 값의
    // 수집은 공유 쪽을 정하지 않는다(연동 안 함으로 추정하지 않음, 재시도 의도 보존).
    test('collectionCaptureJudge: 설치된 서비스 우선, 없으면 좁은 판정, 저장소를 못 열면 이유를 가진 개인 전용 값', () async {
      SharingScope.resetForTest();
      addTearDown(SharingScope.resetForTest);
      SharingScope.install(sharing);
      expect(identical(await collectionCaptureJudge(), sharing), isTrue);
      SharingScope.resetForTest();
      final narrow = await collectionCaptureJudge(
        openStore: () async => f.store,
      );
      expect(narrow, isNotNull);
      expect(narrow, isNot(isA<SharingStatusService>()));
      final lines = <String>[];
      final previousSink = RuntimeDiagnostics.sink;
      RuntimeDiagnostics.sink = lines.add;
      addTearDown(() => RuntimeDiagnostics.sink = previousSink);
      final broken = await collectionCaptureJudge(
        openStore: () async => throw StateError('store broken'),
      );
      expect(
        broken,
        isA<PersonalOnlyCapture>().having(
          (j) => j.reason,
          'reason',
          PersonalOnlyReason.storeUnavailable,
        ),
      );
      expect(
        lines.where((l) => l.contains('"code":"community_db_open_failed"')),
        hasLength(1),
        reason: '원래 오류를 진단에 남긴다',
      );
      final draft = await LocalCaptureDraft.beforeFetch(
        sharing: broken,
        store: f.store,
        projectNamespace: f.scope.projectNamespace,
      );
      expect(draft.hasKnownGrant, isFalse);
      expect(draft.sharingSettled, isFalse, reason: '연동 안 함으로 정하지 않는다');
      expect(draft.sharingStopReason, 'community_db_open_failed');
    });
  });

  // 총괄 결정(D225·D235, ③): `needs_foreground`는 "백그라운드에서 확인하지 못함"이라
  // 서버 거부가 아니다. 보내기는 막힌 채로 두되(outbox·전송 0), 수집 판정은 원 grant의
  // 로컬 관측을 남긴다. 진짜 거부(철회·로그아웃·계정 불일치 등)는 그대로 journal 0이다.
  group('unconfirmed background check vs confirmed denial', () {
    for (final boundary in ['before-fetch', 'during-response']) {
      test(
        'needs_foreground $boundary keeps the original grant draft: journal 1, outbox 0, server 0',
        () async {
          await f.store.setMeta(localCaptureOriginMetaKey, jsonEncode(recorded));
          final evidence = AccessEvidence(
            f.store,
            await SharedPreferences.getInstance(),
          );
          if (boundary == 'before-fetch') {
            await evidence.reject('needs_foreground');
          }
          final fixed = await origin();
          expect(fixed.hasKnownGrant, isTrue);
          if (boundary == 'during-response') {
            await evidence.reject('needs_foreground');
          }
          expect(
            await f.store.meta('access_explicit_denial_v1'),
            'needs_foreground',
          );
          final result = await save(fixed);
          expect(result.rawReady, true);
          expect(await f.personal.query('reports'), hasLength(1));
          final journal = await f.store.db.query('source_journal');
          expect(journal, hasLength(1));
          expect(journal.single['consent_grant_id'], recorded['grant_id']);
          expect(await f.store.db.query('outbox'), isEmpty);
          expect(server, 0);
        },
      );
    }
    for (final reason in [
      'consent_revoked',
      'logout',
      'db_owner_mismatch',
      'official_account_mismatch',
      'reauth_required',
      'suspended',
    ]) {
      test('confirmed $reason still stops the draft: journal 0', () async {
        await f.store.setMeta(localCaptureOriginMetaKey, jsonEncode(recorded));
        final evidence = AccessEvidence(
          f.store,
          await SharedPreferences.getInstance(),
        );
        await evidence.reject(reason);
        final fixed = await origin();
        expect(fixed.hasKnownGrant, isFalse);
        final result = await save(fixed);
        expect(result.rawReady, true);
        expect(await f.personal.query('reports'), hasLength(1));
        expect(await f.store.db.query('source_journal'), isEmpty);
        expect(await f.store.db.query('outbox'), isEmpty);
        expect(server, 0);
      });
    }
    test('named judgments: unknown is a subset of the send-side denial union', () {
      for (final stored in ['needs_foreground', 'gate:needs_foreground']) {
        expect(unconfirmedAccessDenial(stored), isTrue, reason: stored);
        expect(confirmedAccessDenial(stored), isFalse, reason: stored);
        // Sending stays fail-closed: the union used by every send-side gate
        // still contains the unknown reason.
        expect(explicitAccessDenial(stored), isTrue, reason: stored);
      }
      for (final stored in [
        'consent_revoked',
        'gate:logout',
        'db_owner_mismatch',
        'ownership_blocked',
      ]) {
        expect(unconfirmedAccessDenial(stored), isFalse, reason: stored);
        expect(confirmedAccessDenial(stored), isTrue, reason: stored);
      }
      // A stored value outside the known vocabulary is never "unknown":
      // it stays a stop for the draft (fail-closed).
      expect(unconfirmedAccessDenial('something_new'), isFalse);
    });
  });
}
