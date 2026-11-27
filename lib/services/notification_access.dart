import '../community/auth/shared_scope_assessment.dart' show SharingWorkAdmission;
// The notification worker may collect within seven days of a real successful
// check. This is not an upload permit and never starts reconnect/reissue.
import 'package:shared_preferences/shared_preferences.dart';
import '../community/community_store.dart';
import '../community/consent_history.dart';
import '../community/diagnostics/runtime_diagnostics.dart';
import '../community/gate/access_evidence.dart';
import '../community/notify/user_action_notifier.dart';
import '../community/upload/upload_background.dart';
import '../community/update_requirement.dart';
import '../community/client_notice.dart';
import 'dart:convert';
import 'package:crypto/crypto.dart';

class NotificationAccessDecision {
  const NotificationAccessDecision(this.allowed, this.journalOnly, this.reason);
  final bool allowed, journalOnly;
  final String reason;
}

Future<NotificationAccessDecision> verifyNotificationAccess({
  required CommunityStore store,
  required SharedPreferences prefs,
  required Future<HeadlessGate> Function(void Function(HeadlessObservation))
  refresh,
  required Future<AccessBinding?> Function() readBinding,
  String? Function()? bindingFailure,
  DateTime Function()? now,
  Future<void> Function(String)? publishIdentity,
  Future<void> Function(String?)? action,
}) async {
  final clock = now ?? DateTime.now;
  final notify = action ?? UserActionNotifier.setAccessAction;
  final evidence = AccessEvidence(store, prefs);
  // Upgrade binding uses only an actual, dated G1 for this member/dataset. It
  // preserves that date. A changed existing DB/login binding is never adopted.
  final admission = await SharingWorkAdmission.read(store);
  var binding = admission == null ? null : await readBinding();
  if (binding != null && prefs.getString(processingIdentityKey) == null) {
    final history = await ConsentHistory(store).latest(binding.owner);
    final last = history?['last_g1'];
    final member = last is Map ? last['member'] : null;
    if (member is String &&
        ConsentHistory.graceValid(history, member, binding.dataset, clock()) &&
        !await evidence.historyMatchesLocalDataset(history)) {
      await evidence.reject('needs_foreground');
    }
    if (member is String &&
        sha256.convert(utf8.encode(jsonEncode(member))).toString() ==
            binding.memberKey &&
        ConsentHistory.graceValid(history, member, binding.dataset, clock()) &&
        await evidence.historyMatchesLocalDataset(history)) {
      final at = history?['last_success_at'] ?? (last as Map)['at'];
      if (at is num) {
        await evidence.confirm(
          binding,
          await evidence.begin(),
          DateTime.fromMillisecondsSinceEpoch(at.toInt()),
          current: () async => true,
          migration: true,
          adoptLegacyQueue: await evidence.canAdoptLegacyQueue(
            binding,
            history,
            clock(),
          ),
          publishIdentity: publishIdentity,
        );
      }
    }
  }
  HeadlessObservation? observation;
  final gate = admission == null
      ? HeadlessGate.blocked
      : await refresh((value) => observation = value);
  final current = admission != null && await admission.current(store.db);
  binding = current ? await readBinding() : null;
  final proof = binding == null ? null : await evidence.valid(binding, clock());
  final localFailure = bindingFailure?.call();
  if (current && localFailure != null && explicitAccessDenial(localFailure)) {
    await evidence.reject(localFailure);
  }
  final rejection = await evidence.rejection();
  if (!current || gate == HeadlessGate.blocked ||
      gate == HeadlessGate.needsForeground ||
      rejection != null) {
    final cached = AccessEvidence.decode(
      prefs.getString('community_gate_cache_v1'),
    );
    final state =
        rejection ?? cached?['state']?.toString() ?? 'needs_foreground';
    final reason =
        (await UpdateRequirement.load(prefs)).locked ||
            state.contains('upgrade') ||
            state == 'update_required'
        ? UserActionNotifier.reasonUpdateRequired
        : state.contains('kakao') || state.contains('reauth')
        ? UserActionNotifier.reasonCommunityLogin
        : state.contains('consent') || state.contains('revoke')
        ? UserActionNotifier.reasonCommunityConsent
        : state.contains('superseded')
        ? UserActionNotifier.reasonWriterSuperseded
        : UserActionNotifier.reasonCommunityBlocked;
    await notify(reason);
    RuntimeDiagnostics.backgroundCheck(
      gate == HeadlessGate.needsForeground ? 'needs_foreground' : 'blocked',
      actualHttp: observation?.actualHttp,
      httpStatus: observation?.httpStatus,
    );
    return const NotificationAccessDecision(false, false, 'blocked');
  }
  if (ClientNotice.current.value?['level'] == 'required' ||
      (await UpdateRequirement.load(prefs)).locked) {
    await notify(UserActionNotifier.reasonUpdateRequired);
    return const NotificationAccessDecision(false, false, 'update_required');
  }
  if (gate == HeadlessGate.ok && (proof == null || binding == null)) {
    await notify(UserActionNotifier.reasonCommunityBlocked);
    return const NotificationAccessDecision(false, false, 'needs_foreground');
  }
  if (proof == null || binding == null) {
    final saved = AccessEvidence.decode(prefs.getString(processingIdentityKey));
    // A currently unverifiable/changed scope is not an expired server check.
    if (saved?['last_success_at'] is int &&
        withinSuccessfulCheck(
          saved!['last_success_at'] as int,
          clock(),
          localAccessLifetime,
        )) {
      RuntimeDiagnostics.backgroundCheck(
        'scope_changed',
        actualHttp: observation?.actualHttp,
        httpStatus: observation?.httpStatus,
      );
      return const NotificationAccessDecision(false, false, 'scope_changed');
    }
    // A shared server wait or an occupied probe lease is not a failed HTTP
    // verification. Retry quietly rather than manufacturing an expiry alert.
    if (observation?.actualHttp == true) {
      await notify(UserActionNotifier.reasonCommunityCheck);
    }
    RuntimeDiagnostics.backgroundCheck(
      'grace_expired',
      actualHttp: observation?.actualHttp,
      httpStatus: observation?.httpStatus,
    );
    return const NotificationAccessDecision(false, false, 'grace_expired');
  }
  await notify(null);
  final ctx = await store.context();
  final manifest = await store.meta('manifest_scope');
  final journalOnly =
      gate == HeadlessGate.transient ||
      ctx?['state'] != 'active' ||
      manifest != '${ctx?['dataset_key']}:${ctx?['writer_epoch']}';
  RuntimeDiagnostics.backgroundCheck(
    gate == HeadlessGate.ok ? 'normal' : 'grace_allowed',
    actualHttp: observation?.actualHttp,
    httpStatus: observation?.httpStatus,
    lastSuccessAgeSeconds:
        (clock().millisecondsSinceEpoch - (proof['last_success_at'] as int)) ~/
        1000,
  );
  return NotificationAccessDecision(
    true,
    journalOnly,
    gate == HeadlessGate.ok ? 'normal' : 'grace_allowed',
  );
}

/// Preserve a same-scope capture snapshot, then use the existing offline journal
/// path. A missing shared manifest cannot prevent the personal report save.
Future<void> prepareNotificationJournal(
  CommunityStore store,
  SharedPreferences prefs,
  AccessBinding binding, {
  DateTime? now,
}) async {
  final evidence = AccessEvidence(store, prefs);
  if (await evidence.valid(binding, now ?? DateTime.now()) == null) {
    throw StateError('notification_access_expired');
  }
  final attempt = await evidence.begin();
  await ConsentHistory(store).pauseCapture(binding.owner, binding.dataset);
  await store.transaction((tx) async {
    if ((await store.meta('access_denial_revision_v1', tx) ?? '0') !=
            attempt.denial ||
        (await store.meta('work_generation', tx) ?? '0') != attempt.work ||
        await store.meta('local_dataset_id', tx) != binding.local ||
        await store.meta('revoke_pending', tx) != null) {
      throw StateError('notification_scope_changed');
    }
    final ctx = await store.context(tx);
    if (ctx == null ||
        !contextFields.every((key) => ctx[key] == binding.context[key])) {
      throw StateError('notification_scope_changed');
    }
    await store.deactivateContext('cloud_unavailable', executor: tx);
  });
}
