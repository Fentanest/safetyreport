import '../community/campaign/slice/auth_product_adapters.dart'
    show registerM1fAuthProduct;
import 'worker_finish.dart';
import '../community/gate/access_evidence.dart';
import '../community/gate/gate_state.dart';
import '../community/sharing/sharing_assembly.dart';
import '../community/auth/auth_commit_fence.dart' show AuthFenceWait;
import '../community/diagnostics/runtime_diagnostics.dart';
import '../community/notify/user_action_notifier.dart';
import '../community/upload/community_schedule.dart'
    show reserveCommunityUploadWake;
import 'notification_access.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'app_version.dart';
import '../community/community_store.dart';
import '../community/upload/upload_background.dart';
import 'app_prefs_keys.dart';
import 'background_login_check.dart';
import 'bundled_sqlite.dart';
import 'community_auth_service.dart';
import 'local_db_service.dart';
import 'secure_storage_migration.dart';
import 'standalone_auth_service.dart';
import 'standalone_auto_sync_service.dart';
import 'sync_engine.dart';

const _channel = MethodChannel('com.fentanest.mysafetyreport/permissions');

/// A separate FlutterEngine owns this entry point; there is no Activity/Provider.
Future<void> runNotificationBackground() async {
  WidgetsFlutterBinding.ensureInitialized();
  // This is an independent root isolate: foreground main never installs its
  // providers here. Wiring opens no DB and grants no work by itself.
  registerM1fAuthProduct(openStore: openCommunityStoreForBackground);
  RuntimeDiagnostics.backgroundCheck('started');
  await AppVersion.load();
  var success = false;
  var outcome = 'bootstrap_failed';
  final startedAt = DateTime.now();
  int? pendingBefore, pendingAfter;
  SharingStatusService? installedSharing;
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    if (!await SecureStorageMigration.isDone(prefs)) return;
    await BundledSqlite.initialize();
    var initialScope = await _channel.invokeMethod<String>(
      'notificationWorkScope',
    );
    Future<void> checkNativeScope() async {
      if (initialScope == null ||
          await _channel.invokeMethod<String>('notificationWorkScope') !=
              initialScope) {
        throw StateError('notification_scope_changed');
      }
    }

    Future<void> publishIdentity(String value) async {
      await checkNativeScope();
      initialScope = await _channel.invokeMethod<String>(
        'notificationWorkCommitIdentity',
        {'identity': value},
      );
      if (initialScope == null) throw StateError('notification_scope_changed');
    }

    Future<void> publishCache(String value) => _channel.invokeMethod<void>(
      'notificationWorkCommitGateCache',
      {'cache': value},
    );

    final standalone = prefs.getString(AppPrefsKeys.appMode) == 'standalone';
    if (standalone &&
        (prefs.getBool(AppPrefsKeys.standaloneDemoMode) ?? false)) {
      return;
    }
    final store = await openCommunityStoreAtBackgroundStartup(
      openStore: CommunityStore.open,
    );
    if (store == null) return;
    if (standalone) {
      // 공유 상태 조립(백그라운드 단일 입구). 미연동이면 설치 없이 끝난다(206 요청 0).
      // 판정 실패·서버 장애는 비활성으로 추정하지 않는다 — 개인 수집은 아래에서
      // 무관하게 돌고, 공유 확인은 그 뒤 별도 단계가 다시 본다.
      final sharingOutcome = await installSharingScopeForBackground(
        store: store,
        requireFreshSharing: () =>
            _headlessSharingState(store, prefs, checkNativeScope),
        dbOwner: LocalDbService.dbOwner,
        sessionFingerprint: () =>
            CommunityAuthService.instance.strictSessionFingerprint(),
      );
      if (sharingOutcome == HeadlessSharingOutcome.installedActive ||
          sharingOutcome == HeadlessSharingOutcome.installedInactive) {
        installedSharing = SharingScope.service;
      }
      // 개인 알림은 개인 접근으로 본다(공식 계정·로컬 주인·DB 범위, 206 요청 0).
      // 서버 동의·세션·철회는 공유만 막고 같은 공식 계정 확인은 계속한다.
      final personal = await checkPersonalAccess(
        officialAccountId: () async {
          final name = prefs.getString(AppPrefsKeys.standaloneUsername);
          return name == null || name.isEmpty ? null : name;
        },
      );
      if (!personal.allowed) {
        if (personal.status == PersonalAccessStatus.locked) {
          await UserActionNotifier.setAccessAction(
            UserActionNotifier.reasonUpdateRequired,
          );
          outcome = 'update_required';
        } else {
          outcome = 'needs_foreground';
        }
        return;
      }
      // 개인 알림은 항상 개인 경로로 먼저 돈다. 공유를 선택했는지는 관계없다.
      // 공유 확인(verifyNotificationAccess)은 그 뒤에 별도로 하되, 실패해도
      // 개인 수집 결과는 바꾸지 않는다(요구 5·B: 철회·세션 끊김·서버 장애 때도
      // 개인 알림은 돈다).
      Future<void> checkPersonalScope() async {
        await checkNativeScope();
        await LocalDbService.requireAccountChangeComplete();
      }

      Future<bool> runPersonalNotifications() async {
        SyncEngine.rebuildBlocks = () => headlessRebuildRequired(store, prefs);
        final rebuildDecision = await headlessRebuildDecision(store, prefs);
        if (rebuildDecision == HeadlessRebuildDecision.pending) {
          // 다른 일꾼과의 일시 경합이다. 안내를 남기지 않고 다음 기회에 다시 판정한다.
          outcome = 'retry';
          return false;
        }
        if (rebuildDecision == HeadlessRebuildDecision.blocked) {
          outcome = 'needs_foreground';
          await UserActionNotifier.setAccessAction(
            UserActionNotifier.reasonCommunityBlocked,
          );
          return false;
        }
        SyncEngine.localAccessAllowed = () async {
          await checkPersonalScope();
          return true;
        };
        pendingBefore = await _channel.invokeMethod<int>(
          'notificationWorkPendingCount',
        );
        final actionScope = await UserActionNotifier.processingScope();
        await StandaloneAuthService.reloadStatus();
        await StandaloneAutoSyncService.drainIfPending(
          backgroundWorker: true,
          validateScope: checkPersonalScope,
          // 수집 판정: 이 isolate에 설치된 공유 판정 서비스, 없으면 로컬 전용 판정.
          // 서버 요청 0 — 연동한 폰의 알림 수집도 원 grant의 공유 관측(보내지 않음)을 만든다.
          sharing: await collectionCaptureJudge(openStore: () async => store),
        );
        await checkPersonalScope();
        await StandaloneAuthService.reloadStatus();
        await checkPersonalScope();
        final official = StandaloneAuthService.status.value;
        if (official != null && !official.at.isBefore(startedAt)) {
          await UserActionNotifier.setOfficialLoginRequired(
            official.needsManualLogin,
            expectedScope: actionScope,
          );
          if (official.needsManualLogin) outcome = 'official_login_required';
        }
        return true;
      }

      if (!await runPersonalNotifications()) return;
      // 공유 판정(로컬 선택 기록)을 읽지 못하면 개인 결과를 바꾸지 않고 이번 공유 확인만
      // 다음 기회로 미룬다(모름은 비활성이 아니다). 원 오류는 진단에 남긴다.
      bool sharingSelected;
      try {
        sharingSelected = await SharingScope.mayQueryServer();
      } catch (error) {
        RuntimeDiagnostics.sharingStatusFailure(
          error,
          SharingStatusCheck.notificationWork,
        );
        sharingSelected = false;
      }
      if (sharingSelected) {
        // 공유를 선택한 폰: 개인 수집 뒤에 공유 확인을 별도로 한다.
        // 206 요청은 여기서만 난다. 실패해도 개인 결과는 바꾸지 않고 tail로 간다.
        String? bindingFailure;
        Future<AccessBinding?> readBinding() async {
          bindingFailure = null;
          try {
            return await AccessBinding.current(
              store,
              prefs,
              onBlocked: (reason) => bindingFailure = reason,
            );
          } on AuthFenceWait catch (error) {
            RuntimeDiagnostics.sharingStatusFailure(
              error,
              SharingStatusCheck.notificationWork,
            );
            return null;
          }
        }

        final beforeBinding = await readBinding();
        final decision = await verifyNotificationAccess(
          store: store,
          prefs: prefs,
          readBinding: readBinding,
          bindingFailure: () => bindingFailure,
          publishIdentity: publishIdentity,
          refresh: (observe) => refreshGateHeadless(
            store,
            prefs: prefs,
            sharing:
                SharingScope.service ?? backgroundPrecheckSharing(store: store),
            expectedOwner: beforeBinding?.owner,
            validateScope: checkNativeScope,
            persistIdentity: publishIdentity,
            persistVerifiedCache: publishCache,
            observe: observe,
          ),
        );
        // 공유 확인 결과는 개인 outcome에 덮어쓰지 않는다. 개인 수집은 위에서
        // 끝났고, 아래 tail에서 개인 drain 결과로 판정한다.
        final binding = await readBinding();
        // 공유 확인이 안 돼도(거부·세션 끊김·서버 장애) 개인 수집 결과는
        // 그대로 둔다. 아래 tail에서 개인 drain 결과로 판정한다.
        if (decision.allowed && binding != null) {
          Future<void> checkDrainScope() async {
            await checkNativeScope();
            final current = await readBinding();
            if (current?.identity != binding.identity ||
                current == null ||
                !contextFields.every(
                  (key) => current.context[key] == binding.context[key],
                ) ||
                await AccessEvidence(
                      store,
                      prefs,
                    ).valid(binding, DateTime.now()) ==
                    null) {
              throw StateError('notification_access_changed');
            }
          }

          await checkDrainScope();
          if (decision.journalOnly) {
            await prepareNotificationJournal(store, prefs, binding);
          }
          SyncEngine.rebuildBlocks = () =>
              headlessRebuildRequired(store, prefs);
          final rebuildDecision = await headlessRebuildDecision(store, prefs);
          if (rebuildDecision == HeadlessRebuildDecision.pending) {
            // 다른 일꾼과의 일시 경합이다. 안내를 남기지 않고 다음 기회에 다시 판정한다.
            outcome = 'retry';
            return;
          }
          if (rebuildDecision == HeadlessRebuildDecision.blocked) {
            outcome = 'needs_foreground';
            await UserActionNotifier.setAccessAction(
              UserActionNotifier.reasonCommunityBlocked,
            );
            return;
          }
          SyncEngine.localAccessAllowed = () async {
            await checkDrainScope();
            return true;
          };
          pendingBefore = await _channel.invokeMethod<int>(
            'notificationWorkPendingCount',
          );
          final actionScope = await UserActionNotifier.processingScope();
          await StandaloneAuthService.reloadStatus();
          await StandaloneAutoSyncService.drainIfPending(
            backgroundWorker: true,
            validateScope: checkDrainScope,
            // 수집 판정: 이 isolate에 설치된 공유 판정 서비스, 없으면 로컬 전용 판정.
            // 서버 요청 0 — 연동한 폰의 알림 수집도 원 grant의 공유 관측(보내지 않음)을 만든다.
            sharing: await collectionCaptureJudge(openStore: () async => store),
          );
          await checkDrainScope();
          await StandaloneAuthService.reloadStatus();
          await checkDrainScope();
          final official = StandaloneAuthService.status.value;
          if (official != null && !official.at.isBefore(startedAt)) {
            await UserActionNotifier.setOfficialLoginRequired(
              official.needsManualLogin,
              expectedScope: actionScope,
            );
            if (official.needsManualLogin) outcome = 'official_login_required';
          }
          // Collection is not an upload permit. The separate worker rechecks the
          // independent 24h/scope/ownership/server requirements when it runs.
          try {
            await reserveCommunityUploadWake();
          } catch (_) {
            /* Pending reports and journals remain durable. */
          }
        } // if (decision.allowed && binding != null) — 아니면 tail로.
      } // 공유 확인 블록(if mayQuery). 개인 수집은 위에서 끝났다.
    }
    if (!standalone) return;
    await checkNativeScope();
    pendingAfter = await _channel.invokeMethod<int>(
      'notificationWorkPendingCount',
    );
    success =
        await _channel.invokeMethod<bool>('notificationWorkPending') == false;
    if (standalone &&
        (await _channel.invokeMethod<int>('notificationWorkUnverifiedCount') ??
                0) >
            0) {
      success = false;
      outcome = 'needs_foreground';
      await UserActionNotifier.setAccessAction(
        UserActionNotifier.reasonCommunityBlocked,
      );
    }
    if (outcome != 'official_login_required' && outcome != 'needs_foreground') {
      outcome = success ? 'drained' : 'retry';
    }
  } catch (error) {
    outcome =
        error is StateError &&
            const {
              'notification_scope_changed',
              'notification_access_changed',
              'headless_scope_changed',
              'sync_context_changed',
              'sync_access_denied',
            }.contains(error.message)
        ? 'scope_changed'
        : 'retry';
  } finally {
    RuntimeDiagnostics.backgroundCheck(
      outcome,
      pendingBefore: pendingBefore,
      pendingAfter: pendingAfter,
    );
    if (installedSharing != null) SharingScope.release(installedSharing);
    await finishWorkerAfterDbClose(
      () => _channel.invokeMethod<void>('notificationWorkFinish', {
        'success': success,
        'reason': outcome,
      }),
    );
  }
}

/// 백그라운드 공유 확인을 gate 판정 모양으로 바꾼다. `installSharingScope`의
/// `requireFreshSharing`으로 쓴다 — 서버를 물어도 될 때만 부른다.
Future<GateState> _headlessSharingState(
  CommunityStore store,
  SharedPreferences prefs,
  Future<void> Function() validateScope,
) async {
  // installer 2단계(서버 판정)에서 부른다 — 설치 전이므로 설치된 서비스가
  // 없을 수 있다. 사전 확인은 로컬 전용 임시 서비스로 한다(서버 판정은 본문이 한다).
  final headless = await refreshGateHeadless(
    store,
    prefs: prefs,
    sharing: SharingScope.service ?? backgroundPrecheckSharing(store: store),
    validateScope: validateScope,
  );
  return switch (headless) {
    HeadlessGate.ok => const GateState(state: 'ok', canEnter: true),
    HeadlessGate.blocked => const GateState(
      state: 'consent_required',
      canEnter: false,
    ),
    HeadlessGate.needsForeground => const GateState(
      state: 'verification_required',
      canEnter: false,
    ),
    HeadlessGate.transient => const GateState(
      state: 'cloud_unavailable',
      canEnter: false,
    ),
  };
}
