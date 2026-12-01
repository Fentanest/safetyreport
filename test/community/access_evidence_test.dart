import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:safetyreport/community/consent_history.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/access_evidence.dart';
import 'package:safetyreport/community/gate/status_verification.dart';
import 'sharing_fixture.dart' show seedBoundWriterAuthority;
import 'uploader_test.dart' as u;
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/shared_scope_assessment.dart';
import 'package:safetyreport/community/gate/gate_state.dart';
import 'package:safetyreport/community/reconfirmation/reconfirmation_record.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'fake_account.dart';
import 'package:safetyreport/community/upload/community_schedule.dart';
import 'package:safetyreport/community/upload/upload_background.dart';
import 'package:safetyreport/community/notify/user_action_notifier.dart';
import 'package:safetyreport/services/notification_access.dart';

class BindingAuth extends StubAuthService {
  int reads = 0;
  bool changeLogin = false;

  /// Server account fingerprint of the signed-in session (a new account id
  /// gives a new fingerprint).
  String fingerprint = 'fp-32hex';
  @override
  Future<String?> sessionFingerprint() async =>
      state.value.phase == CommunityAccountPhase.disconnected
      ? null
      : fingerprint;
  @override
  Future<ExternalAuthSession?> externalAuthSession() async =>
      ExternalAuthSession(
        ownerId: 'synthetic-account',
        loginInstance: changeLogin && ++reads > 1 ? 'new-login' : 'login-1',
        usable: true,
      );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late CommunityStore store;
  late SharedPreferences prefs;
  late AccessEvidence evidence;
  late AccessBinding binding;
  final checkedAt = DateTime.utc(2026, 11, 8);

  AccessBinding copy({
    String? owner,
    String? member,
    String? dataset,
    String? local,
    String? database,
    String? login,
    int? configuration,
    String? namespace,
  }) => AccessBinding(
    namespace: namespace ?? binding.namespace,
    owner: owner ?? binding.owner,
    memberKey: member ?? binding.memberKey,
    dataset: dataset ?? binding.dataset,
    local: local ?? binding.local,
    database: database ?? binding.database,
    login: login ?? binding.login,
    configuration: configuration ?? binding.configuration,
    context: binding.context,
  );
  Future<bool> confirm({AccessAttempt? attempt, DateTime? at}) async =>
      evidence.confirm(
        binding,
        attempt ?? await evidence.begin(),
        at ?? checkedAt,
        current: () async => true,
        uploadVerified: true,
        liveStatus: true,
        adoptLegacyQueue: true,
      );

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    store = await u.openStore();
    await store.setMeta('db_incarnation', 'synthetic-db');
    await seedBoundWriterAuthority(store, login: 'synthetic-login-1');
    prefs = await SharedPreferences.getInstance();
    evidence = AccessEvidence(store, prefs);
    binding = AccessBinding(
      namespace: u.kNs,
      owner: 'fp1',
      memberKey: 'synthetic-member',
      dataset: 'ds1',
      local: await store.localDatasetId(),
      database: 'synthetic-db',
      login: 'synthetic-login-1',
      configuration: 0,
      context: (await store.context())!,
    );
  });
  tearDown(() => u.closeStore(store));

  test('unknown keeps local proof but blocks cache sending across engines', () async {
    expect(await confirm(), isTrue);
    final proof = prefs.getString(processingIdentityKey);
    final context = await store.context();
    final attempt = await evidence.begin();
    expect(await evidence.markStatusUnknown(attempt), isNotNull);
    final other = AccessEvidence(CommunityStore.attached(store.db), prefs);
    expect(await other.valid(binding, checkedAt), isNotNull);
    expect(await other.valid(binding, checkedAt, upload: true), isNull);
    final cache = CacheGateCheck(
      store: store, background: true, now: () => checkedAt,
      readBinding: () async => binding,
    );
    expect(await cache.requireFresh(), isFalse);
    expect(await cache.allowStatusFailure(), isFalse);
    expect(await store.context(), context);
    expect(prefs.getString(processingIdentityKey), proof);
    expect(await store.meta('access_denial_revision_v1'), isNull);
    expect(await store.meta('access_explicit_denial_v1'), isNull);
    expect(await confirm(attempt: attempt), isFalse);
    final pending = await store.meta(statusVerificationKey);
    expect(await evidence.confirm(
      binding, await evidence.begin(), checkedAt, current: () async => true,
      uploadVerified: true,
    ), isFalse);
    expect(await store.meta(statusVerificationKey), pending);
    expect(await confirm(), isTrue);
    expect(await other.valid(binding, checkedAt, upload: true), isNotNull);
  });

  test('D422 live publication records a generation and settles an existing hold', () async {
    Future<bool> approveWithStatus() async => evidence.confirm(
      binding, await evidence.begin(), checkedAt,
      current: () async => true,
      uploadVerified: true,
      liveStatus: true,
      reconfirmationId: '11111111-1111-4111-8111-111111111111',
    );
    expect(await approveWithStatus(), isTrue);
    expect(await store.meta(statusVerificationKey), startsWith('confirmed:'));
    expect(await evidence.markStatusUnknown(await evidence.begin()), isNotNull);
    expect(await approveWithStatus(), isTrue);
    expect(await store.meta(statusVerificationKey), startsWith('confirmed:'));
  });

  for (final missing in [
    'upload verification', 'live status', 'authority', 'migration',
    'cloud restoration', 'approval ID', 'progress', 'old proof',
    'SQL witness', 'pending status',
  ]) {
    test('official-save publication rejects $missing without exposing a proof', () async {
      expect(await confirm(), isTrue);
      final old = prefs.getString(processingIdentityKey)!;
      if (missing != 'pending status') {
        expect(await evidence.markStatusUnknown(await evidence.begin()), isNotNull);
      }
      if (missing != 'progress') {
        await store.setMeta(reapprovalProgressKey, 'fixture-progress');
      }
      if (missing == 'authority') await store.db.delete('auth_authority');
      final attempt = await evidence.begin();
      expect(await evidence.confirm(
        binding, attempt, checkedAt,
        current: () async => true,
        uploadVerified: missing != 'upload verification',
        liveStatus: missing != 'live status',
        migration: missing == 'migration',
        restoreCloudContext: missing == 'cloud restoration',
        reconfirmationId: missing == 'approval ID' ? null : 'approval',
        reapprovalProgress: missing == 'progress' ? null : 'fixture-progress',
        expectedMaintenanceIdentity: old,
        verifiedPreviousIdentity: missing == 'old proof' ? null : old,
        verifySql: missing == 'SQL witness' ? null : (_) async {},
        officialSaveId: 'save',
      ), isFalse);
      expect(prefs.getString(processingIdentityKey), old);
      expect(await store.meta(statusVerificationKey), attempt.statusGeneration);
    });
  }

  test('a late unknown cannot replace a newer 200, even with equal clocks', () async {
    expect(await confirm(), isTrue);
    final losing = await evidence.begin();
    final winning = await evidence.begin();
    expect(await evidence.confirm(
      binding, winning, checkedAt, current: () async => true,
      uploadVerified: true, liveStatus: true,
    ), isTrue);
    final accepted = await store.meta(statusVerificationKey);
    expect(accepted, startsWith('confirmed:'));
    expect(await evidence.markStatusUnknown(losing), isNull);
    expect(await store.meta(statusVerificationKey), accepted);
    expect(await evidence.valid(binding, checkedAt, upload: true), isNotNull);
  });

  test('unknown cannot add post-binding metadata before writer establishment', () async {
    await store.db.delete('meta', where: 'key=?', whereArgs: ['db_incarnation']);
    final attempt = await evidence.begin();
    expect(await evidence.markStatusUnknown(attempt), same(attempt));
    expect(await store.meta(statusVerificationKey), isNull);
  });

  test('legacy success without bound authority does not create a status generation', () async {
    await store.db.delete('auth_authority');
    expect(await confirm(), isTrue);
    expect(await store.meta(statusVerificationKey), isNull);
  });

  for (final (state, row) in [
    ('different database', {'db_incarnation': 'another-db'}),
    ('logged out', {
      'phase': 'logged_out', 'owner_id': null, 'login_instance': null,
    }),
  ]) {
    test('$state authority cannot publish a status generation', () async {
      await store.db.update('auth_authority', row);
      final attempt = await evidence.begin();
      expect(await evidence.markStatusUnknown(attempt), same(attempt));
      expect(await store.meta(statusVerificationKey), isNull);
      expect(await confirm(), isTrue);
      expect(await store.meta(statusVerificationKey), isNull);
    });
  }

  test('a probe loser closes cached sending without fencing the live winner', () async {
    expect(await confirm(), isTrue);
    final winner = await evidence.begin();
    final loser = await evidence.begin();
    expect(await evidence.markStatusUnknown(loser, probeWait: true), isNotNull);
    expect(await evidence.valid(binding, checkedAt, upload: true), isNull);
    expect(await evidence.confirm(
      binding, winner, checkedAt, current: () async => true,
      uploadVerified: true, liveStatus: true,
    ), isTrue);
    expect(await evidence.markStatusUnknown(loser, probeWait: true), isNull);
    expect(await evidence.valid(binding, checkedAt, upload: true), isNotNull);
  });

  test('a newer denial survives stale status and failed status', () async {
    expect(await confirm(), isTrue);
    final stale = await evidence.begin();
    await evidence.reject('consent_revoked');
    expect(await confirm(attempt: stale), isFalse);
    expect(await evidence.markStatusUnknown(stale), isNull);
    expect(await store.meta('access_explicit_denial_v1'), 'consent_revoked');
    expect(await store.activeContext(), isNull);
  });

  test('notification journal keeps the last writer context on unknown', () async {
    expect(await confirm(), isTrue);
    final context = await store.context();
    final pending = await evidence.markStatusUnknown(await evidence.begin());
    expect(pending, isNotNull);
    await prepareNotificationJournal(store, prefs, binding, now: checkedAt);
    expect(await store.context(), context);
    expect(await store.meta('offline_capture'), isNotNull);
    expect(await evidence.valid(binding, checkedAt, upload: true), isNull);
    expect(await evidence.valid(binding, checkedAt), isNotNull);
  });

  test('partial reapproval blocks existing and new work despite fresh prefs', () async {
    expect(await confirm(), isTrue);
    final previous = prefs.getString(processingIdentityKey);
    final admitted = (await SharingWorkAdmission.read(store))!;
    expect(await evidence.valid(binding, checkedAt, upload: true), isNotNull);

    await store.setMeta(reapprovalProgressKey, '{"v":2}');
    expect(await evidence.valid(binding, checkedAt, upload: true), isNull);
    expect(await SharingWorkAdmission.read(store), isNull);
    expect(await admitted.current(store.db), isFalse);
    expect(await confirm(), isFalse);
    expect(prefs.getString(processingIdentityKey), previous);

    await store.db.delete('meta', where: 'key=?', whereArgs: [reapprovalProgressKey]);
    expect(await evidence.valid(binding, checkedAt, upload: true), isNotNull);
    expect(await SharingWorkAdmission.read(store), isNotNull);
  });

  test(
    'seven days of local access never becomes seven days of upload access',
    () async {
      expect(await confirm(), true);
      for (final age in [
        Duration.zero,
        const Duration(hours: 24),
        const Duration(days: 7),
      ]) {
        final now = checkedAt.add(age);
        expect(await evidence.valid(binding, now), isNotNull);
        expect(
          await evidence.valid(binding, now, upload: true),
          age <= const Duration(hours: 24) ? isNotNull : isNull,
        );
      }
      expect(
        await evidence.valid(
          binding,
          checkedAt.subtract(const Duration(milliseconds: 1)),
        ),
        isNull,
      );
      expect(
        await evidence.valid(
          binding,
          checkedAt.add(const Duration(days: 7, milliseconds: 1)),
        ),
        isNull,
      );
      expect(
        await evidence.valid(
          binding,
          checkedAt.add(const Duration(hours: 24, milliseconds: 1)),
          upload: true,
        ),
        isNull,
      );
    },
  );

  test(
    'failure/current attempt time cannot replace actual last_success_at',
    () async {
      await confirm();
      final before = prefs.getString(processingIdentityKey);
      await prefs.setString(
        'community_gate_cache_v1',
        jsonEncode({
          'state': 'cloud_unavailable',
          'owner': null,
          'verified_at': checkedAt
              .add(const Duration(days: 100))
              .millisecondsSinceEpoch,
        }),
      );
      for (var i = 0; i < 3; i++) {
        expect(
          await evidence.valid(binding, checkedAt.add(const Duration(days: 6))),
          isNotNull,
        );
        expect(await evidence.lastSuccess(), checkedAt.millisecondsSinceEpoch);
      }
      expect(prefs.getString(processingIdentityKey), before);
    },
  );

  for (final reason in [
    'consent_revoked',
    'suspended',
    'kakao_reauth_required',
    'db_owner_mismatch',
    'writer_superseded',
    'update_required',
    'needs_foreground',
  ]) {
    test(
      'known $reason and a later denial beat an in-flight successful response',
      () async {
        await confirm();
        final started = await evidence.begin();
        final original = prefs.getString(processingIdentityKey);
        await evidence.reject(reason);
        expect(
          await evidence.valid(
            binding,
            checkedAt.add(const Duration(hours: 1)),
          ),
          isNull,
        );
        expect(
          await confirm(
            attempt: started,
            at: checkedAt.add(const Duration(hours: 1)),
          ),
          false,
        );
        expect(prefs.getString(processingIdentityKey), original);
        expect((await store.context())!['state'], 'inactive');
      },
    );
  }

  for (final key in [
    'owner',
    'member',
    'dataset',
    'local',
    'database',
    'login',
    'configuration',
    'namespace',
  ]) {
    test('evidence is bound to the exact $key', () async {
      await confirm();
      final different = switch (key) {
        'owner' => copy(owner: 'other'),
        'member' => copy(member: 'other'),
        'dataset' => copy(dataset: 'other'),
        'local' => copy(local: 'other'),
        'database' => copy(database: 'other'),
        'login' => copy(login: 'other'),
        'configuration' => copy(configuration: 1),
        _ => copy(namespace: 'other'),
      };
      expect(await evidence.valid(different, checkedAt), isNull);
    });
  }

  test(
    'queue identity survives a failed gate cache and fresh checks without changing account/DB/login',
    () async {
      await confirm();
      final first = AccessEvidence.decode(
        prefs.getString(processingIdentityKey),
      )!;
      expect(first['queue_owner'], 'fp1');
      await prefs.setString(
        'community_gate_cache_v1',
        '{"state":"cloud_unavailable","owner":null}',
      );
      await confirm(at: checkedAt.add(const Duration(hours: 1)));
      final second = AccessEvidence.decode(
        prefs.getString(processingIdentityKey),
      )!;
      expect(second['queue_owner'], first['queue_owner']);
      expect(
        second['last_success_at'],
        checkedAt.add(const Duration(hours: 1)).millisecondsSinceEpoch,
      );
    },
  );

  test(
    'fresh same-member same-data login retains obligations while changing execution identity',
    () async {
      await confirm();
      final first = AccessEvidence.decode(
        prefs.getString(processingIdentityKey),
      )!;
      binding = copy(login: 'new-login');
      expect(await confirm(), true);
      final next = AccessEvidence.decode(
        prefs.getString(processingIdentityKey),
      )!;
      expect(next['queue_owner'], first['queue_owner']);
      expect(next['identity'], isNot(first['identity']));
    },
  );

  test(
    'legacy timestamp migration does not clear a refusal or replace an existing proof',
    () async {
      final attempt = await evidence.begin();
      await evidence.reject('consent_revoked');
      expect(
        await evidence.confirm(
          binding,
          attempt,
          checkedAt,
          migration: true,
          current: () async => true,
        ),
        false,
      );
      expect(prefs.getString(processingIdentityKey), isNull);
    },
  );

  test(
    'logout/restore work generation fences late success even with unchanged account fields',
    () async {
      final attempt = await evidence.begin();
      await store.setMeta('work_generation', '1');
      expect(await confirm(attempt: attempt), false);
      expect(prefs.getString(processingIdentityKey), isNull);
    },
  );
  test(
    'background 24h cache is distinct from the foreground ten-minute cache',
    () async {
      await confirm();
      await prefs.setString(
        'community_gate_cache_v1',
        jsonEncode({
          'state': 'cloud_unavailable',
          'owner': null,
          'verified_at': checkedAt
              .add(const Duration(days: 20))
              .millisecondsSinceEpoch,
        }),
      );
      final background = CacheGateCheck(
        store: store,
        background: true,
        now: () => checkedAt.add(const Duration(hours: 24)),
        readBinding: () async => binding,
      );
      final foreground = CacheGateCheck(
        store: store,
        now: () => checkedAt.add(const Duration(hours: 24)),
      );
      expect(await background.requireFresh(), true);
      expect(await foreground.requireFresh(), false);
      expect(
        await background.permitsV3(),
        false,
        reason: '24h fallback is not a v3/campaign fresh check',
      );
      expect(
        await CacheGateCheck(
          store: store,
          background: true,
          now: () => checkedAt.add(const Duration(hours: 24, milliseconds: 1)),
          readBinding: () async => binding,
        ).requireFresh(),
        false,
      );
    },
  );

  for (final reason in ['consent_revoked', 'contributor_suspended']) {
    test(
      'ingest 403 $reason invalidates all later cached upload and local use',
      () async {
        await confirm();
        final gate = CacheGateCheck(
          store: store,
          background: true,
          now: () => checkedAt,
          readBinding: () async => binding,
        );
        expect(await gate.requireFresh(), true);
        gate.invalidate(reason);
        await gate.flush();
        expect(await gate.requireFresh(), false);
        expect(await evidence.valid(binding, checkedAt), isNull);
        expect(await evidence.lastSuccess(), checkedAt.millisecondsSinceEpoch);
      },
    );
  }

  for (final kind in [HeadlessGate.blocked, HeadlessGate.needsForeground]) {
    test(
      'notification collection never flattens $kind into temporary failure',
      () async {
        await confirm();
        final actions = <String?>[];
        final decision = await verifyNotificationAccess(
          store: store,
          prefs: prefs,
          now: () => checkedAt.add(const Duration(hours: 1)),
          readBinding: () async => binding,
          refresh: (observe) async {
            observe(HeadlessObservation(kind, 'blocked', true, 403));
            return kind;
          },
          action: (reason) async => actions.add(reason),
        );
        expect(decision.allowed, false);
        expect(actions, isNotEmpty);
      },
    );
  }

  for (final age in [const Duration(hours: 25), const Duration(days: 7)]) {
    test(
      'temporary failures at $age remain quiet and do not renew success',
      () async {
        await confirm();
        for (var attempt = 0; attempt < 3; attempt++) {
          final actions = <String?>[];
          final decision = await verifyNotificationAccess(
            store: store,
            prefs: prefs,
            now: () => checkedAt.add(age),
            readBinding: () async => binding,
            refresh: (observe) async {
              observe(
                const HeadlessObservation(
                  HeadlessGate.transient,
                  'http_error',
                  true,
                  500,
                ),
              );
              return HeadlessGate.transient;
            },
            action: (reason) async => actions.add(reason),
          );
          expect(decision.allowed, true);
          expect(actions, [null]);
          expect(
            await evidence.lastSuccess(),
            checkedAt.millisecondsSinceEpoch,
          );
        }
      },
    );
  }

  for (final wire in [false, true]) {
    test(
      'expired grace requires a real failed check before an action: actual HTTP=$wire',
      () async {
        await confirm();
        final actions = <String?>[];
        var refreshes = 0;
        final decision = await verifyNotificationAccess(
          store: store,
          prefs: prefs,
          now: () => checkedAt.add(const Duration(days: 7, milliseconds: 1)),
          readBinding: () async => binding,
          refresh: (observe) async {
            refreshes++;
            observe(
              HeadlessObservation(
                HeadlessGate.transient,
                wire ? 'http_error' : 'server_wait',
                wire,
                wire ? 500 : 503,
              ),
            );
            return HeadlessGate.transient;
          },
          action: (reason) async => actions.add(reason),
        );
        expect(refreshes, 1);
        expect(decision.allowed, false);
        expect(
          actions,
          wire ? [UserActionNotifier.reasonCommunityCheck] : isEmpty,
        );
      },
    );
  }

  test(
    'known denial that arrives during discovery cannot be bypassed by old seven-day proof',
    () async {
      await confirm();
      final decision = await verifyNotificationAccess(
        store: store,
        prefs: prefs,
        now: () => checkedAt.add(const Duration(hours: 1)),
        readBinding: () async => binding,
        refresh: (observe) async {
          await evidence.reject('consent_revoked');
          observe(
            const HeadlessObservation(
              HeadlessGate.transient,
              'http_error',
              true,
              500,
            ),
          );
          return HeadlessGate.transient;
        },
        action: (_) async {},
      );
      expect(decision.allowed, false);
    },
  );
  test(
    'personal DB ownership is Kakao member, not the official login ID',
    () async {
      await prefs.setString(AppPrefsKeys.appMode, 'standalone');
      await prefs.setString(AppPrefsKeys.standaloneUsername, 'official');
      final ctx = (await store.context())!;
      await store.setContext({
        for (final key in contextFields) key: ctx[key],
        'contributor_fingerprint': 'fp-32hex',
        'dataset_key': datasetKeyForOfficialId('official'),
      });
      final auth = BindingAuth()..setPhase(CommunityAccountPhase.connected);
      expect(
        await AccessBinding.current(
          store,
          prefs,
          auth: auth,
          namespace: u.kNs,
          dbOwner: () async => '910001',
        ),
        isNotNull,
      );
      String? denial;
      expect(
        await AccessBinding.current(
          store,
          prefs,
          auth: auth,
          namespace: u.kNs,
          dbOwner: () async => 'official',
          onBlocked: (reason) => denial = reason,
        ),
        isNull,
      );
      expect(denial, 'db_owner_mismatch');
    },
  );

  // D282-1: Kakao unlink deletes the server account. The same Kakao member
  // signing in again gets a NEW account id; the old (inactive) context still
  // carries the deleted account's fingerprint. Synthetic values only.
  group('same Kakao member back with a new server account', () {
    const member = '910001';
    Future<BindingAuth> seedOldContext({required bool active}) async {
      await prefs.setString(AppPrefsKeys.appMode, 'standalone');
      await prefs.setString(AppPrefsKeys.standaloneUsername, 'official');
      final ctx = (await store.context())!;
      await store.setContext({
        for (final key in contextFields) key: ctx[key],
        'contributor_fingerprint': 'fp-deleted-account',
        'dataset_key': datasetKeyForOfficialId('official'),
      });
      if (!active) {
        await store.deactivateContext('gate:kakao_reauth_required');
      }
      return BindingAuth()
        ..fingerprint = 'fp-new-account'
        ..kakaoId = member
        ..setPhase(CommunityAccountPhase.connected);
    }

    Future<(AccessBinding?, String?)> read(
      BindingAuth auth, {
      String owner = member,
    }) async {
      String? denial;
      final binding = await AccessBinding.current(
        store,
        prefs,
        auth: auth,
        namespace: u.kNs,
        dbOwner: () async => owner,
        onBlocked: (reason) => denial = reason,
      );
      return (binding, denial);
    }

    test('inactive old context: no scope and no owner denial', () async {
      final (binding, denial) = await read(await seedOldContext(active: false));
      expect(binding, isNull, reason: 'the new account must consent again');
      expect(denial, isNull);
    });

    test('active context of another account still blocks', () async {
      final (binding, denial) = await read(await seedOldContext(active: true));
      expect(binding, isNull);
      expect(denial, 'db_owner_mismatch');
    });

    test('a different Kakao member still blocks', () async {
      final (binding, denial) = await read(
        await seedOldContext(active: false),
        owner: '910002',
      );
      expect(binding, isNull);
      expect(denial, 'db_owner_mismatch');
    });

    test(
      'placeholder inactive row (finished withdrawal): no denial at all',
      () async {
        await prefs.setString(AppPrefsKeys.appMode, 'standalone');
        await prefs.setString(AppPrefsKeys.standaloneUsername, 'official');
        await store.transaction((tx) => tx.delete('context'));
        await store.deactivateContext('gate:consent_required');
        final ctx = (await store.context())!;
        expect(ctx['contributor_fingerprint'], isNull);
        expect(ctx['dataset_key'], isNull);
        final (binding, denial) = await read(
          BindingAuth()
            ..fingerprint = 'fp-new-account'
            ..kakaoId = member
            ..setPhase(CommunityAccountPhase.connected),
        );
        expect(binding, isNull);
        expect(denial, isNull);
      },
    );

    test(
      'inactive row recording another official account still blocks',
      () async {
        final auth = await seedOldContext(active: false);
        await prefs.setString(
          AppPrefsKeys.standaloneUsername,
          'other-official',
        );
        final (binding, denial) = await read(auth);
        expect(binding, isNull);
        expect(denial, 'official_account_mismatch');
      },
    );

    for (final active in [false, true]) {
      test(
        'notification background check stores '
        '${active ? 'the owner denial for an active context' : 'no denial for the inactive context'}',
        () async {
          final auth = await seedOldContext(active: active);
          String? failure;
          final decision = await verifyNotificationAccess(
            store: store,
            prefs: prefs,
            readBinding: () async {
              failure = null;
              return AccessBinding.current(
                store,
                prefs,
                auth: auth,
                namespace: u.kNs,
                dbOwner: () async => member,
                onBlocked: (reason) => failure = reason,
              );
            },
            bindingFailure: () => failure,
            refresh: (_) async => HeadlessGate.needsForeground,
            action: (_) async {},
          );
          expect(decision.allowed, false);
          expect(
            await evidence.rejection(),
            active ? 'db_owner_mismatch' : isNull,
          );
        },
      );
    }
  });

  test(
    'login identity changing while reading personal ownership never creates a scope',
    () async {
      await prefs.setString(AppPrefsKeys.appMode, 'standalone');
      await prefs.setString(AppPrefsKeys.standaloneUsername, 'official');
      final ctx = (await store.context())!;
      await store.setContext({
        for (final key in contextFields) key: ctx[key],
        'contributor_fingerprint': 'fp-32hex',
        'dataset_key': datasetKeyForOfficialId('official'),
      });
      final auth = BindingAuth()..setPhase(CommunityAccountPhase.connected);
      auth.changeLogin = true;
      expect(
        await AccessBinding.current(
          store,
          prefs,
          auth: auth,
          namespace: u.kNs,
          dbOwner: () async => '910001',
        ),
        isNull,
      );
    },
  );

  test(
    'old upload denial cannot invalidate a newer database/work generation',
    () async {
      await confirm();
      final gate = CacheGateCheck(
        store: store,
        background: true,
        now: () => checkedAt,
        readBinding: () async => binding,
      );
      expect(await gate.requireFresh(), true);
      await store.setMeta('work_generation', 'new-generation');
      gate.invalidate('consent_revoked');
      await gate.flush();
      expect(await evidence.rejection(), isNull);
      expect((await store.context())!['state'], 'active');
    },
  );

  test(
    'an unverified current binding inside a dated grace is retried quietly, not called expired',
    () async {
      await confirm();
      final actions = <String?>[];
      final result = await verifyNotificationAccess(
        store: store,
        prefs: prefs,
        now: () => checkedAt.add(const Duration(days: 2)),
        readBinding: () async => null,
        refresh: (observe) async {
          observe(
            const HeadlessObservation(
              HeadlessGate.transient,
              'http_error',
              true,
              500,
            ),
          );
          return HeadlessGate.transient;
        },
        action: (reason) async => actions.add(reason),
      );
      expect(result.allowed, false);
      expect(result.reason, 'scope_changed');
      expect(actions, isEmpty);
    },
  );
  for (final rotated in [false, true]) {
    test(
      'legacy queue adoption needs actual member/dataset/login and no DB rotation: rotated=$rotated',
      () async {
        binding = AccessBinding(
          namespace: u.kNs,
          owner: 'fp1',
          memberKey: sha256
              .convert(utf8.encode(jsonEncode('member')))
              .toString(),
          dataset: binding.dataset,
          local: binding.local,
          database: binding.database,
          login: binding.login,
          confirmedSession: 'same-session',
          configuration: 0,
          context: binding.context,
        );
        final history = {
          'result': 'ok',
          'consent_state': 'active',
          'last_success_at': checkedAt.millisecondsSinceEpoch,
          'last_g1': {
            'at': checkedAt.millisecondsSinceEpoch,
            'member': 'member',
            'dataset': 'ds1',
            'session': 'same-session',
          },
        };
        await ConsentHistory(store).storage.write(
          key: ConsentHistory.key('fp1'),
          value: jsonEncode(history),
        );
        if (rotated) {
          await store.setMeta(
            'dataset_history',
            jsonEncode([
              {
                'dataset_id': 'old',
                'rotated_at': checkedAt
                    .add(const Duration(hours: 1))
                    .toIso8601String(),
                'reason': 'synthetic-restore',
              },
            ]),
          );
        }
        final captured = await capture(
          u.adapter('수용'),
          scope: await UploadScope.read(projectNamespace: u.kNs, store: store),
          sourceReportId: 'synthetic-old',
          trigger: 'realtime',
          store: store,
        );
        await markPersonalSave(captured.eventId!, true, store: store);
        await store.db.update('source_journal', {
          'project_namespace': 'unconfigured',
          'connection_id': 'old',
        });
        await store.db.update('outbox', {
          'state': 'blocked',
          'last_error_code': 'context_mismatch',
        });
        final rows = await store.db.query('source_journal');
        final actions = <String?>[];
        final decision = await verifyNotificationAccess(
          store: store,
          prefs: prefs,
          now: () => checkedAt.add(const Duration(days: 2)),
          readBinding: () async => binding,
          refresh: (observe) async {
            observe(
              const HeadlessObservation(
                HeadlessGate.transient,
                'http_error',
                true,
                500,
              ),
            );
            return HeadlessGate.transient;
          },
          action: (reason) async => actions.add(reason),
        );
        expect(decision.allowed, !rotated);
        expect(
          await store.db.query('source_journal'),
          rows,
          reason: 'seven-day grace never invokes 851 reissue',
        );
        expect((await store.db.query('outbox')).single['state'], 'blocked');
        final proof = AccessEvidence.decode(
          prefs.getString(processingIdentityKey),
        );
        if (!rotated) {
          expect(proof!['queue_owner'], 'fp1');
          expect(proof['last_success_at'], checkedAt.millisecondsSinceEpoch);
          expect(proof['upload_verified'], false);
          expect(actions, [null]);
        } else {
          expect(proof, isNull);
          expect(actions, isNotEmpty);
        }
      },
    );
  }
}
