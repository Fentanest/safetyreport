import 'dart:convert';
import 'dart:async';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:safetyreport/community/auth/shared_scope_assessment.dart';
import 'package:safetyreport/community/community_store.dart'
    show projectNamespace;
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import '../community/fake_account.dart' show testAuthConfig;
import '../community/auth/auth_fence_fixture.dart';

class SourceStorage extends FlutterSecureStorage {
  bool failRead = false, failAll = false, programError = false;
  int writes = 0, reads = 0, all = 0;
  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) {
    reads++;
    if (programError) throw StateError('program_error');
    if (failRead) throw PlatformException(code: 'synthetic_read_error');
    return super.read(key: key);
  }

  @override
  Future<Map<String, String>> readAll({
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) {
    all++;
    if (failAll) {
      throw PlatformException(code: 'synthetic_read_all_error');
    }
    return super.readAll();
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
  }) {
    writes++;
    throw StateError('inspection_write_forbidden');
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
  }) {
    writes++;
    throw StateError('inspection_delete_forbidden');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SourceStorage storage;
  late CommunityAuthService auth;
  var http = 0, native = 0;
  final now = DateTime.utc(2026, 11, 14);
  final channel = AuthSessionWriterLatch.channel;
  Map<String, Object?> session() => {
    'v': 1,
    'user_id': 'A',
    'login_instance': 'A-1',
    'access_token': 'private-access',
    'refresh_token': 'private-refresh',
    'expires_at':
        now.add(const Duration(hours: 1)).millisecondsSinceEpoch ~/ 1000,
    'connected_at': '2026-10-01T00:00:00Z',
    'kakao_id': '910001',
    'state': 'active',
  };
  void seed(Map<String, Object?> value) =>
      FlutterSecureStorage.setMockInitialValues({
        CommunityAuthService.sessionKey: jsonEncode(value),
      });
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    storage = SourceStorage();
    http = 0;
    native = 0;
    auth = CommunityAuthService(
      config: testAuthConfig(),
      storage: storage,
      now: () => now,
      client: MockClient((_) async {
        http++;
        throw StateError('HTTP forbidden');
      }),
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async {
          native++;
          throw StateError('native forbidden');
        });
  });
  tearDown(() {
    expect(http, 0);
    expect(native, 0);
    expect(storage.writes, 0);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });
  test(
    'actual secure source: absent and usable are distinct; output contains no credentials',
    () async {
      expect(
        (await auth.inspectSharedSessionStrict()).kind,
        SharedSessionKind.absent,
      );
      seed(session());
      final result = await auth.inspectSharedSessionStrict();
      expect(result.kind, SharedSessionKind.usable);
      expect(result.kakaoMemberId, '910001');
      expect(result.ownerId, 'A');
      expect(
        result.projectNamespace,
        projectNamespace(testAuthConfig().supabaseUrl),
      );
      expect(storage.reads, 2);
      expect(storage.all, 2);
      expect(jsonEncode(result.values), isNot(contains('private-access')));
      expect(jsonEncode(result.values), isNot(contains('private-refresh')));
      expect(result.toString(), 'SharedSessionInspection(usable)');
    },
  );
  for (final field in ['kakao_id', 'connected_at', 'login_instance']) {
    test('actual secure legacy missing $field remains present', () async {
      seed(session()..remove(field));
      final result = await auth.inspectSharedSessionStrict();
      expect(result.kind, SharedSessionKind.legacy);
      expect(result.hasSession, isTrue);
    });
  }
  test('inactive and expired do not become absent', () async {
    seed(
      session()
        ..['state'] = 'reauth_required'
        ..['access_token'] = ''
        ..['refresh_token'] = '',
    );
    expect(
      (await auth.inspectSharedSessionStrict()).kind,
      SharedSessionKind.inactive,
    );
    seed(session()..['expires_at'] = 0);
    expect(
      (await auth.inspectSharedSessionStrict()).kind,
      SharedSessionKind.expired,
    );
  });
  test(
    'foreign issuer, malformed JSON and malformed fields are invalid',
    () async {
      final foreign =
          'e30.${base64UrlEncode(utf8.encode(jsonEncode({'iss': 'https://foreign.invalid/auth/v1'})))}.signature';
      seed(session()..['access_token'] = foreign);
      expect(
        (await auth.inspectSharedSessionStrict()).kind,
        SharedSessionKind.invalid,
      );
      FlutterSecureStorage.setMockInitialValues({
        CommunityAuthService.sessionKey: '{broken',
      });
      expect(
        (await auth.inspectSharedSessionStrict()).kind,
        SharedSessionKind.invalid,
      );
      seed(session()..['connected_at'] = 'not-a-date');
      expect(
        (await auth.inspectSharedSessionStrict()).kind,
        SharedSessionKind.invalid,
      );
    },
  );
  for (final failAll in [false, true]) {
    test(
      'actual secure ${failAll ? 'readAll' : 'read'} error is unreadable, never absent',
      () async {
        seed(session());
        storage.failRead = !failAll;
        storage.failAll = failAll;
        final result = await auth.inspectSharedSessionStrict();
        expect(result.kind, SharedSessionKind.unreadable);
        expect(result.toString(), isNot(contains('private')));
      },
    );
  }
  test(
    'program Error propagates; old safe-read consumers keep their old behavior',
    () async {
      storage.failRead = true;
      expect(await auth.readAccountChangeIdentity(), isNull);
      expect(
        (await auth.inspectSharedSessionStrict()).kind,
        SharedSessionKind.unreadable,
      );
      storage.failRead = false;
      storage.programError = true;
      await expectLater(auth.inspectSharedSessionStrict(), throwsStateError);
    },
  );
  test(
    'missing key plus actual secure read exception is still unreadable',
    () async {
      storage.failRead = true;
      expect(
        (await auth.inspectSharedSessionStrict()).kind,
        SharedSessionKind.unreadable,
      );
    },
  );
  test(
    'actual legacy source plus old stable ticket: no-reset fences late HTTP SQL',
    () async {
      final f = FenceFixture();
      await f.open();
      // The fixture's own new store writes OWNER's creation receipt, which asks native
      // inspectExistingInstallation once before FenceFixture installs its own latch handler.
      // That is fixture setup, not the inspection under test: count from here.
      native = 0;
      final ready = Completer<void>(), raw = Completer<void>();
      Future<void>? rejected;
      try {
        await f.store.setMeta('local_dataset_id', 'local');
        seed(session()..remove('connected_at'));
        final response = AuthExecutionContext.run(f.native, (execution) async {
          final ticket = await f.ticket(execution);
          ready.complete();
          await raw.future;
          await f.fence.withAuthWrite(
            ticket: ticket,
            action: (tx, _) => f.put(tx, 'late'),
          );
        });
        rejected = expectLater(response, throwsA(isA<AuthFenceWait>()));
        await ready.future;
        final reader = SharedScopeReader(
          store: f.store,
          sessions: auth,
          readLocal: () async => const SharedLocalEvidence(
            memberId: '910001',
            ownerRevision: 'r1',
            databasePath: '/personal.db',
            databaseIdentity: 'file1',
            configurationRevision: 1,
            personalChangeState: PersonalChangeState.none,
          ),
          readSelection: () async => const SharedSelectionEvidence(
            mayQueryServer: false,
            hadValidConsent: false,
          ),
          readOwnedActivity: () async => SharedOwnedActivity.ordinary,
        );
        final a = await reader.assess();
        expect(a.session!.kind, SharedSessionKind.legacy);
        expect(a.kind, SharedScopeKind.presentStable);
        await SyncOperationAdmission.runAccountChange(
          (guard) async {
            final receipt = await prepareLocalOfficialScopeChange(
              guard: guard,
              expectedAssessment: a,
              changeId: 'legacy-change',
              targetDigest: 'a' * 64,
            );
            expect(receipt.remoteDisposition, RemoteBindingDisposition.pending);
          },
          null,
          refreshScope: () async {},
          checkMemory: () {},
          openStore: () async => f.store,
        );
        expect((await f.fence.readAuthority())!.generation, 2);
        expect(await f.store.meta('local_dataset_id'), 'local');
        expect(await f.store.meta(sharedScopeChangeRecordKey), isNotNull);
      } finally {
        raw.complete();
        if (rejected != null) await rejected;
        expect(await f.keys, isEmpty);
        await f.close();
      }
    },
  );
  test(
    'history and stored binding remain obligations with session key absent',
    () async {
      FlutterSecureStorage.setMockInitialValues({
        'community_consent_history_v1:${'a' * 32}': jsonEncode({
          'grant_id': 'grant',
          'last_g1': {'member': '910001', 'dataset': 'dataset'},
        }),
        'community_v3_upload_session': jsonEncode({
          'v': 1,
          'synthetic_binding': 'old',
        }),
      });
      final result = await auth.inspectSharedSessionStrict();
      expect(result.kind, SharedSessionKind.absent);
      expect(result.history.single.grantId, 'grant');
      expect(result.bindingPresent, isTrue);
    },
  );
  test(
    'malformed remaining preparation is invalid without deleting it',
    () async {
      FlutterSecureStorage.setMockInitialValues({
        CommunityAuthService.pendingLoginKey: 'bad',
      });
      expect(
        (await auth.inspectSharedSessionStrict()).kind,
        SharedSessionKind.invalid,
      );
    },
  );
  test(
    'actual reader failure with stable authority authorizes no effect or revocation',
    () async {
      final f = FenceFixture();
      await f.open();
      // The fixture's own new store writes OWNER's creation receipt, which asks native
      // inspectExistingInstallation once before FenceFixture installs its own latch handler.
      // That is fixture setup, not the inspection under test: count from here.
      native = 0;
      try {
        seed(session());
        storage.failRead = true;
        final reader = SharedScopeReader(
          store: f.store,
          sessions: auth,
          readLocal: () async => const SharedLocalEvidence(
            memberId: '910001',
            ownerRevision: 'r1',
            databasePath: '/personal.db',
            databaseIdentity: 'file1',
            configurationRevision: 1,
            personalChangeState: PersonalChangeState.none,
          ),
          readSelection: () async => const SharedSelectionEvidence(
            mayQueryServer: false,
            hadValidConsent: false,
          ),
          readOwnedActivity: () async => SharedOwnedActivity.none,
        );
        final a = await reader.assess();
        expect(a.kind, SharedScopeKind.unavailable);
        var effects = 0;
        await expectLater(
          SyncOperationAdmission.runAccountChange(
            (guard) async {
              await prepareLocalOfficialScopeChange(
                guard: guard,
                expectedAssessment: a,
                changeId: 'change',
                targetDigest: 'a' * 64,
              );
              effects++;
            },
            null,
            refreshScope: () async {},
            checkMemory: () {},
            openStore: () async => f.store,
          ),
          throwsA(waitCode('shared_scope_unavailable')),
        );
        expect(effects, 0);
        expect((await f.fence.readAuthority())!.generation, 1);
        expect(await f.store.meta(sharedScopeChangeRecordKey), isNull);
      } finally {
        await f.close();
      }
    },
  );
}
