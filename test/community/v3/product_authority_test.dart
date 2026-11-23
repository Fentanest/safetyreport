import '../sharing_fixture.dart';
import 'dart:async';
import 'package:safetyreport/community/auth/authorized_sql.dart' as sql;
import 'dart:convert';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/v3/app_runtime.dart';
import 'package:safetyreport/community/v3/product_authority.dart';
import 'package:safetyreport/community/v3/legacy_outbox.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/run_identity.dart';
import 'package:safetyreport/community/v3/source_queue.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/capture/raw_capture_source.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../auth/auth_fence_fixture.dart';
import 'upload_test.dart' as fixture;

class _Units implements AuthBusinessUnitProvider {
  _Units(this.port);
  final WritePort port;
  int entered = 0, ended = 0;
  bool expectIndependent = false;
  @override
  Future<T> withUnit<T>(
    String dbUuid,
    Future<T> Function(AuthExecutionContext) body,
  ) async {
    expect(SyncOperationAdmission.ownsCurrentSync, !expectIndependent);
    entered++;
    try {
      return await AuthExecutionContext.run(port, body);
    } finally {
      ended++;
    }
  }
}

class _Storage extends FlutterSecureStorage {
  final values = <String, String>{};
  int reads = 0, writes = 0;
  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    AuthCommitFence.requireOutsideSql();
    reads++;
    return values[key];
  }

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    AuthCommitFence.requireOutsideSql();
    writes++;
    if (value == null) {
      values.remove(key);
    } else {
      values[key] = value;
    }
  }

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    AuthCommitFence.requireOutsideSql();
    writes++;
    values.remove(key);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const owner = '33333333-3333-4333-8333-333333333333';
  final dataset = 'a' * 64;
  final fingerprint = sha256
      .convert(utf8.encode('sr-community-account|v1|$owner'))
      .toString()
      .substring(0, 32);
  final binding = <String, Object?>{
    'connection_id': '55555555-5555-4555-8555-555555555555',
    'consent_grant_id': '66666666-6666-4666-8666-666666666666',
    'writer_epoch': 1,
  };
  late FenceFixture f;
  late _Storage storage;
  late CommunityAuthService auth;
  late UploadRunSnapshot snapshot;
  late ({String owner, String loginEpoch}) identity;
  late LegacyScope scope;
  late _Units units;
  final snapshots = <String, Map<String, Object?>>{};
  int httpCalls = 0;
  Future<T> run<T>(Future<T> Function(LegacyProductAuthority) body) =>
      LegacyProductAuthority.run(
        store: f.store,
        auth: auth,
        snapshot: snapshot,
        identity: identity,
        body: body,
      );
  Map<String, Object?> raw(String source) {
    final input = fixture.input(source);
    input['supplement_sha256'] = v3Hash(input['supplement']);
    return input;
  }

  Future<Map<String, Object?>?> verify(
    DatabaseExecutor tx,
    Map<String, Object?> row,
  ) async {
    final input = jsonDecode(row['raw_event_json'] as String) as Map;
    return {
      'owner': owner,
      'dataset_key': dataset,
      'local_dataset_id': 'local',
      'contributor_fingerprint': fingerprint,
      ...binding,
      'journal_event_id': row['event_id'],
      'journal_revision': row['source_revision'],
      'source_report_id': row['source_report_id'],
      'raw_sha256': (input['raw'] as Map)['sha256'],
      'supplement_sha256': input['supplement_sha256'],
      'witness_ref': 'explicit-historical-proof',
    };
  }

  LegacyOutbox consumer(
    LegacyProductAuthority authority, {
    bool historical = false,
  }) => LegacyOutbox(
    db: f.store.db,
    scope: scope,
    writeExecutor: authority.atomic,
    sqlState: authority.sqlState,
    current: authority.current,
    verifyOrigin: historical ? verify : null,
    load: (id) async => RawSnapshotLoad(RawSnapshotState.ready, snapshots[id]),
  );
  Future<int> seed(int n) async {
    final source = 'source$n', input = raw('source$n');
    snapshots[source] = input;
    await f.store.db.insert('source_journal', {
      'event_id': 'legacy$n',
      'project_namespace': 'synthetic',
      'local_dataset_id': 'local',
      'dataset_key': dataset,
      'source_report_id': source,
      'source_revision': n,
      'event_type': 'completed_observation',
      'captured_at': '2026-10-01T00:00:00Z',
      'capture_trigger': 'test',
      'schema_version': 1,
      'parser_version': 'test',
      'payload_json': '{}',
      'payload_sha256': 'synthetic',
      'raw_event_json': jsonEncode(input),
      'eligible': 1,
      'personal_save_state': 'saved',
      'contributor_fingerprint': fingerprint,
      ...binding,
    });
    return f.store.db.insert('outbox', {
      'event_id': 'legacy$n',
      'state': 'pending',
      'enqueued_trigger': 'test',
      'enqueued_at': '2026-10-01T00:00:00Z',
    });
  }

  setUp(() async {
    f = FenceFixture();
    await f.open();
    await f.seedAuthority(owner: owner, login: 'A-1');
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(f.dir.path);
    SharedPreferences.setMockInitialValues({'app_mode': 'standalone'});
    snapshots.clear();
    httpCalls = 0;
    storage = _Storage();
    storage.values[CommunityAuthService.sessionKey] = jsonEncode({
      'v': 1,
      'user_id': owner,
      'login_instance': 'A-1',
      'access_token': 'synthetic',
      'refresh_token': 'synthetic-refresh',
      'expires_at': 4102444800,
      'state': 'active',
      'connected_at': '2026-10-01T00:00:00Z',
      'kakao_id': '910001',
    });
    auth = CommunityAuthService(
      storage: storage,
      config: CommunityAuthConfig.validate(
        url: 'https://proj.supabase.test',
        key: 'sb_publishable_test',
      ),
      sessionTransitions: ControllerSessionTransitions(f.controller),
      client: MockClient((_) async {
        httpCalls++;
        throw StateError('HTTP forbidden');
      }),
    );
    await f.store.setMeta('local_dataset_id', 'local');
    await f.store.setContext({
      'dataset_key': dataset,
      'contributor_fingerprint': fingerprint,
      ...binding,
      'policy_version': 'policy',
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
    });
    await f.store.setMeta(
      'v3_activation:$owner/$dataset',
      jsonEncode({'contributor_fingerprint': fingerprint}),
    );
    identity = (await auth.workLogIdentity())!;
    snapshot = await resolveUploadRunSnapshot(
      store: f.store,
      context: (await f.store.activeContext())!,
      owner: owner,
    );
    scope = LegacyScope(
      owner: owner,
      dataset: dataset,
      local: 'local',
      fingerprint: fingerprint,
      binding: binding,
    );
    units = _Units(f.native);
    AuthCommitFenceBindings.businessUnits = units;
  });
  // 원래 순서(아래 정리 → fixture 검증·DB 닫기 → 폴더 삭제)를 지키고, 아래 정리가
  // 던져도 fixture를 닫고 폴더를 지운다.
  tearDown(
    () => closeFenceAfter(() => f, () async {
      AuthCommitFenceBindings.businessUnits = null;
      await LocalDbService.closeDb();
    }),
  );
  test(
    'product authority issues no naked/external callback grant; real tx shares one permit',
    () async {
      await run((a) async {
        expect(await a.current(f.store.db), isFalse);
        final reads = storage.reads;
        final begins = f.native.begin;
        await a.atomic((tx) async {
          expect(await a.current(tx), isTrue);
          await f.store.setMeta('committed', '1', tx);
          expect(await a.current(tx), isTrue);
        });
        expect(f.native.begin, begins + 1);
        expect(storage.reads, reads);
        expect(httpCalls, 0);
      });
      expect(await f.store.meta('committed'), '1');
      expect(units.entered, 1);
      expect(units.ended, 1);
    },
  );
  test(
    'ticketless SQL state is rejected inside the actual legacy core writer',
    () async {
      await run((a) async {
        final before = await f.store.db.query('v3_client_state');
        await expectLater(
          a.atomic((tx) async {
            await f.store.setMeta('ticketless_probe', 'must_rollback', tx);
            await SqlV3State(tx, scope.stateScope).initialize();
          }),
          throwsA(
            isA<sql.AuthStale>().having(
              (e) => e.reason,
              'reason',
              'auth_ticket_required',
            ),
          ),
        );
        expect(await f.store.meta('ticketless_probe'), isNull);
        expect(await f.store.db.query('v3_client_state'), before);
      });
      expect(f.native.open, 0);
      expect(units.entered, units.ended);
    },
  );
  test(
    'retained guarded SQL child cannot write after actual transaction settles',
    () async {
      await run((a) async {
        await a.atomic((tx) => a.sqlState(tx, scope.stateScope).initialize());
        final child = await a.atomic(
          (tx) async => SqlV3State(
            tx,
            scope.stateScope,
            authTicket: a.ticket,
            authContext: AuthWriteContext.current,
          ),
        );
        await expectLater(
          child.write('late', {'invalid': true}),
          throwsA(waitCode('write_context_required')),
        );
        expect(
          await SqlV3State(f.store.db, scope.stateScope).read('late'),
          isNull,
        );
      });
    },
  );
  test(
    'A18 disposition writer first commits all before transition; callback expires',
    () async {
      final rid = await seed(1);
      final held = Completer<void>(), release = Completer<void>();
      final writer = run((a) async {
        final legacy = consumer(a);
        await legacy.initialize();
        await legacy.process(rid);
        held.complete();
        await release.future;
        return a;
      });
      await held.future;
      await expectLater(
        auth.clearForModeChange(),
        throwsA(isA<AuthTransitionRequired>()),
      );
      release.complete();
      final old = await writer;
      await auth.clearForModeChange();
      expect(await old.current(f.store.db), isFalse);
      expect(
        (await f.store.db.query(
          'legacy_outbox_disposition',
        )).single['decision'],
        'sealed',
      );
      expect((await f.fence.readAuthority())!.phase, AuthPhase.loggedOut);
      expect(httpCalls, 1); // mode clear retains best-effort local logout
    },
  );
  test(
    'A18 T_begin first blocks initialization, H/Q/disposition/cursor changes zero',
    () async {
      final rid = await seed(1);
      await run((a) async {
        await consumer(a).initialize();
      });
      final ready = Completer<void>(), release = Completer<void>();
      final request = await f.controller.prepare(AuthTransitionTarget.logout());
      final transition = f.controller.run(
        request,
        effect: (_) async {
          ready.complete();
          await release.future;
          storage.values.remove(CommunityAuthService.sessionKey);
        },
        readSession: auth.externalAuthSession,
      );
      await ready.future;
      await expectLater(
        run((a) => consumer(a).process(rid)),
        throwsA(isA<V3Failure>()),
      );
      for (final table in [
        'legacy_outbox_handoff',
        'legacy_outbox_disposition',
        'legacy_outbox_scan',
        'v3_source_queue',
      ]) {
        expect(await f.store.db.query(table), isEmpty);
      }
      release.complete();
      await transition;
    },
  );
  test(
    'same sync zone reused; unit cannot acquire new admission; other account zone blocked',
    () async {
      await SyncOperationAdmission.run(
        () async {
          await run((a) => a.atomic((tx) => f.put(tx, 'same-zone')));
        },
        false,
        openStore: () async => f.store,
      );
      await AuthExecutionContext.run(f.native, (e) async {
        await expectLater(run((_) async {}), throwsA(isA<V3Failure>()));
      });
      await SyncOperationAdmission.runAccountChange(
        (g) async {
          await expectLater(run((_) async {}), throwsA(isA<V3Failure>()));
          return true;
        },
        false,
        refreshScope: () async {},
        checkMemory: () {},
        openStore: () async => f.store,
      );
      expect(await f.keys, ['same-zone']);
    },
  );
  test('authority missing native/unit provider never falls back', () async {
    AuthCommitFenceBindings.businessUnits = null;
    await expectLater(run((_) async {}), throwsA(isA<V3Failure>()));
    expect(units.entered, 0);
    AuthCommitFenceBindings.businessUnits = units;
    await f.store.db.delete('auth_authority');
    await expectLater(run((_) async {}), throwsA(isA<V3Failure>()));
    expect(f.native.begin, 0);
  });
  test(
    'old login tag or copied DB cannot be adopted; no g0/meta fallback',
    () async {
      final original =
          jsonDecode(storage.values[CommunityAuthService.sessionKey]!) as Map;
      storage.values[CommunityAuthService.sessionKey] = jsonEncode({
        ...original,
        'login_instance': 'A-2',
      });
      await expectLater(run((_) async {}), throwsA(isA<V3Failure>()));
      storage.values[CommunityAuthService.sessionKey] = jsonEncode(original);
      await f.store.setMeta('db_incarnation', 'copy');
      await expectLater(run((_) async {}), throwsA(isA<V3Failure>()));
      expect(await f.store.meta('community_auth_generation'), isNull);
    },
  );
  test(
    'A19 final canonical fence rollback removes actual H/Q/disposition/checkpoint and indexes',
    () async {
      final rid = await seed(1);
      await run((a) async {
        final legacy = consumer(a, historical: true);
        await legacy.initialize();
        await f.store.db.execute(
          "CREATE TRIGGER stale_auth_after_h AFTER INSERT ON legacy_outbox_handoff BEGIN UPDATE auth_authority SET auth_generation=auth_generation+1 WHERE id=1; END",
        );
        await expectLater(legacy.reserve(rid), throwsA(isA<V3Failure>()));
        for (final table in [
          'legacy_outbox_handoff',
          'legacy_outbox_handoff_items',
          'legacy_outbox_disposition',
          'legacy_outbox_history',
          'v3_source_queue',
        ]) {
          expect(await f.store.db.query(table), isEmpty);
        }
        expect((await f.fence.readAuthority())!.generation, 1);
        expect(await f.store.db.query('outbox'), hasLength(1));
      });
    },
  );
  test(
    'A19 nth SQL error preserves original evidence and rolls back scan checkpoint',
    () async {
      final rid = await seed(1);
      await run((a) async {
        final legacy = consumer(a, historical: true);
        await legacy.initialize();
        await f.store.db.execute(
          "CREATE TRIGGER fail_disposition BEFORE INSERT ON legacy_outbox_disposition BEGIN SELECT RAISE(ABORT,'sql-n'); END",
        );
        await expectLater(legacy.scan(), throwsA(isA<V3Failure>()));
        expect(await f.store.db.query('legacy_outbox_disposition'), isEmpty);
        expect(await f.store.db.query('legacy_outbox_handoff'), isEmpty);
        final cursor = await f.store.db.query('legacy_outbox_scan');
        expect(cursor.single['cursor'], 0);
        expect(
          await f.store.db.query('outbox', where: 'rowid=?', whereArgs: [rid]),
          hasLength(1),
        );
      });
    },
  );
  test(
    'guarded initialize migrates DDL atomically and rejects lazy write after auth changed',
    () async {
      await run((a) async {
        await expectLater(
          a.atomic<void>((tx) async {
            await tx.update('auth_authority', {'auth_generation': 2});
            throw const AuthFenceWait('rollback');
          }),
          throwsA(waitCode('rollback')),
        );
        final legacy = consumer(a);
        await legacy.initialize();
        final before = f.native.begin;
        await legacy.beginSweep();
        expect(f.native.begin, before + 1);
      });
      expect((await f.fence.readAuthority())!.generation, 1);
    },
  );
  test(
    'M1c selection joins common tx with ticket/context; failure rolls all event links back',
    () async {
      final rid = await seed(1);
      await run((a) async {
        final legacy = consumer(a, historical: true);
        await legacy.initialize();
        expect(await legacy.reserve(rid), 'transferred');
        final queue = V3SourceQueue(
          f.store.db,
          scope.queueScope,
          current: a.current,
          writeExecutor: a.atomic,
        );
        final item = (await queue.pending()).single;
        final state = SqlV3State(
          f.store.db,
          scope.stateScope,
          writeExecutor: a.atomic,
          authTicket: a.ticket,
          transactionCurrent: a.current,
        );
        final api = fixture.Api();
        final uploader = V3Upload(
          api: api,
          state: state,
          session: () async =>
              fixture.issued(overrides: {'account_id': owner, ...binding}),
          sequence: (_) async => 1,
          runId: () async => '11111111-1111-4111-8111-111111111111',
          sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
          current: () async => true,
          legacyCurrent: a.current,
          journalEvidence: (_) async => {
            'journal_event_id': 'legacy1',
            'journal_revision': 1,
            'raw_sha256': (snapshots['source1']!['raw'] as Map)['sha256'],
            'supplement_sha256': snapshots['source1']!['supplement_sha256'],
          },
        );
        final result = await uploader.run(
          inputs: [raw('source1')],
          version: 'test',
          trigger: 'realtime',
          datasetKey: dataset,
          binding: binding,
          observations: [
            V3QueueObservation(
              scope: scope.queueScope,
              itemId: item['item_id'] as String,
              sourceId: 'source1',
              state: 'ready',
              identity: item['identity'] as String,
            ),
          ],
        );
        expect(result['acked'], 1);
        expect(api.sent, hasLength(1));
        final event = (api.sent.single['events'] as List).single as Map;
        final h =
            jsonDecode(
                  (await f.store.db.query(
                        'legacy_outbox_handoff',
                      )).single['value']
                      as String,
                )
                as Map;
        expect(h['stage'], 'event_bound');
        expect(h['event_id'], event['event_id']);
      });
    },
  );
  for (final missingIndex in [false, true]) {
    test(
      'legacy-only selection retries after ordinary read tx; unrelated source proceeds, missingIndex=$missingIndex',
      () async {
        final rid = await seed(1);
        await run((a) async {
          final legacy = consumer(a, historical: true);
          await legacy.initialize();
          expect(await legacy.reserve(rid), 'transferred');
        });
        final before = (await f.store.db.query('legacy_outbox_handoff')).single;
        final legacyItem = (await f.store.db.query('v3_source_queue')).single;
        if (missingIndex) {
          await f.store.db.execute('DROP TABLE legacy_outbox_handoff_items');
        }
        final normal = raw('source2');
        await f.store.db.insert('v3_source_queue', {
          'scope': scope.queueScope,
          'item_id': 'normal-item',
          'source_id': 'source2',
          'identity': v3SourceIdentity(
            sourceId: 'source2',
            state: 'ready',
            rawSha256: (normal['raw'] as Map)['sha256'],
            supplementSha256: normal['supplement_sha256'],
          ),
          'source_state': 'ready',
        });
        final queue = V3SourceQueue(
          f.store.db,
          scope.queueScope,
          current: (_) async => true,
        );
        final items = (await queue.pending())
            .map(
              (q) => V3QueueObservation(
                scope: scope.queueScope,
                itemId: q['item_id'] as String,
                sourceId: q['source_id'] as String,
                state: 'ready',
                identity: q['identity'] as String,
              ),
            )
            .toList();
        final api = fixture.Api();
        final selection = LegacySelectionExecutor(
          store: f.store,
          auth: auth,
          snapshot: snapshot,
          identity: identity,
          scope: scope.stateScope,
          queueFence: (_) async => true,
        );
        V3Upload uploader() => V3Upload(
          api: api,
          state: SqlV3State(f.store.db, scope.stateScope),
          legacySelection: selection,
          current: () async => true,
          runId: () async => '11111111-1111-4111-8111-111111111111',
          session: () async =>
              fixture.issued(overrides: {'account_id': owner, ...binding}),
          sequence: (_) async => 1,
          sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
          journalEvidence: (input) async =>
              input['source_report_id'] == 'source1'
              ? {
                  'journal_event_id': 'legacy1',
                  'journal_revision': 1,
                  'raw_sha256': (raw('source1')['raw'] as Map)['sha256'],
                  'supplement_sha256': raw('source1')['supplement_sha256'],
                }
              : null,
        );
        AuthCommitFenceBindings.businessUnits = null;
        final begins = f.native.begin, enters = units.entered;
        final partial = await uploader().run(
          inputs: [raw('source1'), normal],
          version: 'test',
          trigger: 'realtime',
          datasetKey: dataset,
          binding: binding,
          observations: items,
        );
        expect(partial['acked'], 1);
        expect(
          partial['waiting'],
          2,
        ); // Legacy Q2 wait plus the ordinary parse_pending receipt.
        expect(partial.settlements.map((s) => s.itemId), ['normal-item']);
        expect(api.sent, hasLength(1));
        expect(
          (api.sent.single['events'] as List).single['source_report_id'],
          'source2',
        );
        expect(
          (await f.store.db.query('legacy_outbox_handoff')).single,
          before,
        );
        expect(f.native.begin, begins);
        expect(units.entered, enters);
        if (missingIndex) {
          expect(
            await f.store.db.rawQuery(
              "SELECT 1 FROM sqlite_master WHERE name='legacy_outbox_handoff_items'",
            ),
            isEmpty,
          );
        }
        AuthCommitFenceBindings.businessUnits = units;
        final selected = await uploader().run(
          inputs: [raw('source1')],
          version: 'test',
          trigger: 'realtime',
          datasetKey: dataset,
          binding: binding,
          observations: items
              .where((i) => i.itemId == legacyItem['item_id'])
              .toList(),
        );
        expect(selected['acked'], 1);
        expect(f.native.begin, begins + 1);
        expect(units.entered, enters + 1);
        final h =
            jsonDecode(
                  (await f.store.db.query(
                        'legacy_outbox_handoff',
                      )).single['value']
                      as String,
                )
                as Map;
        expect(h['stage'], 'event_bound');
        expect(
          await f.store.db.query('legacy_outbox_handoff_items'),
          hasLength(1),
        );
      },
    );
  }
  test(
    'normal runtime uses one independent common unit and keeps Q1 unknown sealed, HTTP zero',
    () async {
      await seed(1);
      await f.store.acquireLease(
        'upload',
        'upload-run',
        const Duration(minutes: 5),
      );
      final original = await f.store.db.query('outbox');
      final client = MockClient((_) async {
        httpCalls++;
        throw StateError('HTTP forbidden');
      });
      final api = V3Http(
        origin: 'https://proj.supabase.test',
        publicKey: 'sb_publishable_test',
        client: client,
        token: ({rejected}) async => 'synthetic',
        current: () async => true,
      );
      units.expectIndependent = true;
      final runtime = V3AppRuntime.forTesting(
        auth: auth,
        identity: identity,
        client: client,
        api: api,
        store: f.store,
        sharing:AllowedSharing(),
      );
      final result = await runtime.uploadWithProductAuthority(
        (await f.store.activeContext())!,
        'test',
        'realtime',
        ownsLease: () async => true,
        leaseOwner: 'upload-run',
        fixedRunScope: snapshot,
        fixedRunId: snapshot.runId,
      );
      expect(result['acked'], 0);
      expect(httpCalls, 0);
      expect(
        (await f.store.db.query(
          'legacy_outbox_disposition',
        )).single['decision'],
        'sealed',
      );
      expect(await f.store.db.query('outbox'), original);
      // D124: ONE bounded legacy scan. The second look (after the lane settled something) is skipped when
      // nothing was settled and the scan is complete; ordinary lane owns no Q2 unit.
      expect(units.entered, 1);
      client.close();
    },
  );
  test(
    'crash/reopen pending stays closed; explicit recovery cannot be reset by old op',
    () async {
      await run((a) async {
        await consumer(a).initialize();
      });
      final request = await f.controller.prepare(AuthTransitionTarget.logout());
      await expectLater(
        f.controller.run(
          request,
          effect: (_) async {
            storage.values.remove(CommunityAuthService.sessionKey);
            throw StateError('crash');
          },
          readSession: auth.externalAuthSession,
        ),
        throwsStateError,
      );
      final old = (await f.fence.readAuthority())!;
      final path = f.store.path;
      await CommunityStore.closeForTest(path);
      f.store = await CommunityStore.open(scopeRoot: '$path.scope', 
        path: path,
        factory: databaseFactoryFfi,
      );
      f.fence = AuthCommitFence(store: f.store, dbUuid: 'db-1');
      f.controller = AuthTransitionController(
        fence: f.fence,
        protection: f.protection,
      );
      expect((await f.fence.readAuthority())!.stamp, old.stamp);
      await expectLater(run((_) async {}), throwsA(isA<V3Failure>()));
      final recovery = await f.controller.prepare(
        AuthTransitionTarget.logout(),
        recoverPending: old,
      );
      await f.controller.run(
        recovery,
        effect: (_) async {},
        readSession: auth.externalAuthSession,
      );
      await expectLater(
        f.controller.finishObservedPending(
          request,
          readSession: auth.externalAuthSession,
          verifyPreparation: (_) async {},
        ),
        throwsA(isA<AuthFenceWait>()),
      );
      expect((await f.fence.readAuthority())!.generation, old.generation + 1);
    },
  );
}
