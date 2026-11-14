import 'dart:async';
import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/v3/normal_writer.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/source_queue.dart';
import 'upload_test.dart' as payload;
import 'package:safetyreport/services/sync_operation_admission.dart';
import '../auth/auth_fence_fixture.dart';

class _Units implements AuthBusinessUnitProvider {
  _Units(this.port);
  final WritePort port;
  int calls = 0;
  final ended = Completer<void>();
  @override
  Future<T> withUnit<T>(
    String dbUuid,
    Future<T> Function(AuthExecutionContext) body,
  ) async {
    calls++;
    expect(SyncOperationAdmission.ownsCurrentSync, isFalse);
    try {
      return await AuthExecutionContext.run(port, body);
    } finally {
      if (!ended.isCompleted) ended.complete();
    }
  }
}

class _DrainingProtection extends ProtectionPort {
  _DrainingProtection(this.unitEnded);
  final Future<void> unitEnded;
  final waiting = Completer<void>();
  @override
  Future<AuthProtectedGrant> enterProtection(
    String dbUuid,
    AuthProtectionKind kind,
    String requestId,
  ) async {
    waiting.complete();
    await unitEnded;
    return super.enterProtection(dbUuid, kind, requestId);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture fixture;
  late SharingStatusService sharing;
  late _Units units;
  setUp(() async {
    SharedPreferences.setMockInitialValues({'sharing_selected_v1': true});
    FlutterSecureStorage.setMockInitialValues({});
    fixture = FenceFixture();
    await fixture.open();
    await fixture.store.setMeta('local_dataset_id', 'local');
    await fixture.store.setContext({
      'dataset_key': 'dataset',
      'consent_grant_id': 'grant',
      'connection_id': 'connection',
      'writer_epoch': 1,
      'contributor_fingerprint': sha256
          .convert(utf8.encode('sr-community-account|v1|A'))
          .toString()
          .substring(0, 32),
    });
    units = _Units(fixture.native);
    AuthCommitFenceBindings.businessUnits = units;
    sharing = SharingStatusService(
      serverCheck: () async => SharingServerDecision.allowed,
    );
  });
  tearDown(() async {
    AuthCommitFenceBindings.businessUnits = null;
    await fixture.close();
  });
  Future<T> run<T>(Future<T> Function(NormalV3Writer) body) =>
      NormalV3Writer.run(
        store: fixture.store,
        sharing: sharing,
        owner: 'A',
        readSession: fixture.readSession,
        body: body,
      );

  Future<void> suspendedHttp(
    Completer<void> entered,
    Completer<void> release,
  ) async {
    final client = MockClient((_) async {
      entered.complete();
      await release.future;
      return http.Response('{}', 200);
    });
    try {
      await client.post(Uri.parse('https://example.invalid/held-http'));
    } finally {
      client.close();
    }
  }

  test(
    'one original writer: lease only during SQL, personal work during HTTP wait',
    () async {
      final atHttp = Completer<void>(), response = Completer<void>();
      final upload = run((writer) async {
        await writer.atomic((tx) async {
          expect(SyncOperationAdmission.ownsCurrentSync, isTrue);
          expect(await fixture.store.leaseRow('personal_sync', tx), isNotNull);
          await fixture.put(tx, 'before');
        });
        expect(await fixture.store.leaseRow('personal_sync'), isNull);
        expect(fixture.native.open, 0);
        await suspendedHttp(atHttp, response);
        await writer.atomic((tx) => fixture.put(tx, 'after'));
      });
      await atHttp.future;
      final privateWork = await SyncOperationAdmission.run(
        () async {
          await fixture.store.db.insert('probe', {'k': 'private', 'v': '1'});
          return true;
        },
        false,
        openStore: () async => fixture.store,
      );
      expect(privateWork, isTrue);
      response.complete();
      await upload;
      expect(await fixture.keys, containsAll(['before', 'private', 'after']));
      expect(units.calls, 1);
      expect(fixture.native.begin, 2);
      expect(fixture.native.end, 2);
    },
  );
  test(
    'binding change during HTTP denies late write without blocking private work',
    () async {
      final atHttp = Completer<void>(), response = Completer<void>();
      final upload = run((writer) async {
        await writer.atomic((tx) => fixture.put(tx, 'before'));
        await suspendedHttp(atHttp, response);
        await expectLater(
          writer.atomic((tx) => fixture.put(tx, 'late')),
          throwsA(isA<AuthFenceWait>()),
        );
      });
      await atHttp.future;
      await SyncOperationAdmission.run(
        () async {
          await fixture.store.db.update('context', {
            'writer_epoch': 2,
          }, where: 'id=1');
          await fixture.store.db.insert('probe', {'k': 'private', 'v': '1'});
        },
        null,
        openStore: () async => fixture.store,
      );
      response.complete();
      await upload;
      expect(await fixture.keys, containsAll(['before', 'private']));
      expect(await fixture.keys, isNot(contains('late')));
    },
  );
  test(
    'account transition during HTTP rejects the old response writer',
    () async {
      final atHttp = Completer<void>(), response = Completer<void>();
      final upload = run((writer) async {
        await writer.atomic((tx) => fixture.put(tx, 'before'));
        await suspendedHttp(atHttp, response);
        await expectLater(
          writer.atomic((tx) => fixture.put(tx, 'late-owner')),
          throwsA(isA<AuthFenceWait>()),
        );
      });
      await atHttp.future;
      await fixture.change(AuthTransitionTarget.login('B', 'B-1'));
      response.complete();
      await upload;
      expect(await fixture.keys, ['before']);
      expect(fixture.native.open, 0);
    },
  );

  for (final interrupted in ['cancelAll', 'access_denial_revision_v1']) {
    test(
      'fixed original $interrupted rejects late SQL after a fresh admission',
      () async {
        final atHttp = Completer<void>(), response = Completer<void>();
        final upload = run((writer) async {
          await writer.atomic((tx) => fixture.put(tx, 'before'));
          await suspendedHttp(atHttp, response);
          await expectLater(
            writer.atomic((tx) => fixture.put(tx, 'late-interruption')),
            throwsA(isA<AuthFenceWait>()),
          );
        });
        await atHttp.future;
        if (interrupted == 'cancelAll') {
          await SyncOperationAdmission.cancelAll(fixture.store);
        } else {
          // Even if the explicit denial flag was cleared in the meantime, the
          // pre-HTTP revision must not be replaced by a new admission's value.
          await fixture.store.setMeta('access_denial_revision_v1', '1');
        }
        response.complete();
        await upload;
        expect(await fixture.keys, ['before']);
        expect(fixture.native.begin, 1);
        expect(fixture.native.open, 0);
      },
    );
  }
  test(
    'account change holding personal_sync can drain the HTTP unit without deadlock',
    () async {
      final atHttp = Completer<void>(), response = Completer<void>();
      final upload = run((writer) async {
        await writer.atomic((tx) => fixture.put(tx, 'before'));
        await suspendedHttp(atHttp, response);
        await writer.atomic((tx) => fixture.put(tx, 'late-deadlock'));
      });
      // Register the expected failure before completing the held HTTP response.
      final uploadDenied = expectLater(
        upload,
        throwsA(
          isA<V3Failure>().having(
            (e) => e.code,
            'code',
            'normal_admission_busy',
          ),
        ),
      );
      await atHttp.future;
      final protection = _DrainingProtection(units.ended.future);
      fixture.controller = AuthTransitionController(
        fence: fixture.fence,
        protection: protection,
      );
      final request = await fixture.controller.prepare(
        AuthTransitionTarget.login('B', 'B-1'),
      );
      final changed =
          SyncOperationAdmission.runAccountChange<AuthTransitionResult?>(
            (guard) => fixture.controller.runWithAccountChangeGuard(
              guard,
              request,
              effect: (_) async {
                fixture.session = const ExternalAuthSession(
                  ownerId: 'B',
                  loginInstance: 'B-1',
                  usable: true,
                );
              },
              readSession: fixture.readSession,
            ),
            null,
            refreshScope: () async {},
            checkMemory: () {},
            openStore: () async => fixture.store,
          );
      await protection.waiting.future;
      response.complete();
      await uploadDenied.timeout(const Duration(seconds: 5));
      expect(await changed.timeout(const Duration(seconds: 5)), isNotNull);
      expect(await fixture.keys, ['before']);
      expect(protection.open, 0);
      expect(await fixture.store.leaseRow('personal_sync'), isNull);
    },
  );

  test(
    'DB incarnation change during HTTP rejects the original writer',
    () async {
      final atHttp = Completer<void>(), response = Completer<void>();
      final upload = run((writer) async {
        await writer.atomic((tx) => fixture.put(tx, 'before'));
        await suspendedHttp(atHttp, response);
        await expectLater(
          writer.atomic((tx) => fixture.put(tx, 'late-db')),
          throwsA(isA<AuthFenceWait>()),
        );
      });
      await atHttp.future;
      await fixture.store.setMeta('db_incarnation', 'db-replaced');
      response.complete();
      await upload;
      expect(await fixture.keys, ['before']);
    },
  );
  test(
    'queue/link share the original executor and after-guard failure rolls them all back',
    () async {
      await run((writer) async {
        final queue = V3SourceQueue(
          fixture.store.db,
          'scope',
          current: writer.currentInTx,
          writeExecutor: writer.atomic,
        );
        await writer.atomic((tx) async {
          await queue.initialize(executor: tx);
          await writer.stateIn(tx, 'scope').initialize();
        });
        await expectLater(
          writer.atomic((tx) async {
            final state = writer.stateIn(tx, 'scope');
            expect(identical(state.executor, tx), isTrue);
            final row = await queue.enqueueIn(
              tx,
              V3SourceItem('source', 'ready', payload.input('source')),
              priority: 1,
            );
            await state.write('capture_link:probe', {'item_id': row.itemId});
            await fixture.put(tx, 'not-committed');
            await fixture.store.setMeta('work_generation', '1', tx);
          }),
          throwsA(
            anyOf(
              isA<StateError>().having(
                (e) => e.message,
                'reason',
                'sync_generation_changed',
              ),
              isA<AuthFenceWait>().having(
                (e) => e.code,
                'reason',
                'work_generation_changed',
              ),
            ),
          ),
        );
        expect(await fixture.store.db.query('v3_source_queue'), isEmpty);
        expect(await writer.state('scope').read('capture_link:probe'), isNull);
        expect(await fixture.store.meta('work_generation'), isNull);
        expect(await fixture.keys, isEmpty);
      });
      expect(fixture.native.open, 0);
    },
  );

  test('unselected has no native unit, SQL effect or server check', () async {
    SharedPreferences.setMockInitialValues({});
    var serverChecks = 0;
    sharing = SharingStatusService(
      serverCheck: () async {
        serverChecks++;
        return SharingServerDecision.allowed;
      },
    );
    await expectLater(
      run((writer) => writer.atomic((tx) => fixture.put(tx, 'bad'))),
      throwsA(anything),
    );
    expect(units.calls, 0);
    expect(fixture.native.begin, 0);
    expect(serverChecks, 0);
    expect(await fixture.keys, isEmpty);
  });
}
