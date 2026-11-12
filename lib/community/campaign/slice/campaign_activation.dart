// Product activation is a scoped server decision, never a global v3 switch.
library;

import '../../gate/status_read_cache.dart';

import 'dart:convert';
import 'dart:async';

import 'package:http/http.dart' as http;
import 'package:sqflite/sqflite.dart';

import '../../../services/app_storage_scope.dart' show isStagingBuild;
import '../../../services/community_auth_config.dart';
import '../../../services/community_auth_service.dart';
import '../../auth/auth_commit_fence.dart' as core;
import '../../auth/authorized_sql.dart' as auth;
import '../../community_store.dart';
import '../../upload_pause.dart';
import '../../consent_catchup.dart';
import '../../gate/community_account_client.dart';
import '../../v3/capability.dart';
import '../../v3/client.dart';
import '../campaign_coordinator.dart';
import '../run_key.dart';

/// Transport seam only. Policy and directive construction stay in this file.
abstract interface class CampaignStatusSource {
  Future<Map<String, Object?>?> read(String connectionId);
}

class ProductCampaignStatusSource implements CampaignStatusSource {
  ProductCampaignStatusSource({
    CommunityAuthConfig? config,
    Future<String?> Function()? readToken,
    http.Client Function()? openClient,
    this.timeout = const Duration(seconds: 30),
  }) : _config = config,
       _readToken = readToken,
       _openClient = openClient;
  final CommunityAuthConfig? _config;
  final Future<String?> Function()? _readToken;
  final http.Client Function()? _openClient;
  final Duration timeout;
  @override
  Future<Map<String, Object?>?> read(String connectionId) async {
    final config = _config ?? CommunityAuthConfig.fromEnvironment;
    if (!config.isConfigured) return null;
    final token = _readToken != null
        ? await _readToken()
        : (await CommunityAuthService.instance.getAccessTokenResult())
              .accessToken;
    if (token == null || token.isEmpty) return null;
    final client = _openClient?.call() ?? http.Client();
    final actualRequests = <Future<void>>[];
    try {
      return (await CommunityAccountClient(
        statusReads: StatusReadCache.shared,
        supabaseUrl: config.supabaseUrl,
        publishableKey: config.publishableKey,
        client: client,
        timeout: timeout,
        onActualRequest: (actual) => actualRequests.add(
          actual.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
        ),
      ).status(accessToken: token, connectionId: connectionId)).raw;
    } finally {
      client.close();
      await Future.wait(actualRequests);
    }
  }
}

class CampaignSelection {
  const CampaignSelection._(
    this.protocol,
    this.directive,
    this._stamp,
    this._staging,
    this.networkAllowed,
  );
  final CatchupProtocol protocol;
  final CatchupDirective? directive;
  final _Stamp _stamp;
  final bool _staging;
  final bool networkAllowed;
}

/// A read snapshot of the server request's subject, not another auth authority.
/// Canonical authority/scope parsing is delegated to the existing core reader.
class _Stamp {
  _Stamp(
    this.uuid,
    this.generation,
    this.owner,
    this.login,
    this.local,
    this.context,
  );
  final String uuid, owner, login, local;
  final int generation;
  final Map<String, Object?> context;
  Map<String, Object?> get scope => {
    'fingerprint': context['contributor_fingerprint'],
    'dataset': context['dataset_key'],
    'local': local,
    'connection': context['connection_id'],
    'epoch': context['writer_epoch'],
    'grant': context['consent_grant_id'],
  };
  String get activationKey => 'v3_activation:$owner/${context['dataset_key']}';
  bool same(_Stamp other) =>
      uuid == other.uuid &&
      generation == other.generation &&
      owner == other.owner &&
      login == other.login &&
      local == other.local &&
      jsonEncode(context) == jsonEncode(other.context);
  bool accepts(auth.AuthTicket t) =>
      uuid == t.dbUuid &&
      generation == t.authGeneration &&
      owner == t.ownerId &&
      login == t.loginInstance &&
      scope.length == t.scope.length &&
      scope.entries.every((e) => t.scope[e.key] == e.value);
}

class CampaignActivationPolicy {
  CampaignActivationPolicy({required this.reader, CampaignStatusSource? source})
    : source = source ?? ProductCampaignStatusSource();
  final auth.AuthSessionReader reader;
  final CampaignStatusSource source;
  final _selected = Expando<CampaignSelection>(
    'current campaign entry selection',
  );

  Future<_Stamp> _stamp(CommunityStore store) async {
    final identity = await reader.readIdentity(); // no SQL/permit held
    if (identity == null || !identity.usable) {
      throw const auth.AuthUnavailable('auth_session_mismatch');
    }
    return store.db.transaction((tx) async {
      final uuid = await store.meta('db_incarnation', tx);
      if (uuid == null || uuid.isEmpty) {
        throw const auth.AuthUnavailable('db_incarnation_unavailable');
      }
      final row = await core.AuthCommitFence(
        store: store,
        dbUuid: uuid,
      ).readAuthority(tx);
      final scope = await core.AuthScopeSnapshot.read(tx);
      final context = scope.context;
      if (row == null ||
          row.phase != core.AuthPhase.stable ||
          row.dbUuid != uuid ||
          row.ownerId != identity.owner ||
          row.loginInstance != identity.loginInstance ||
          context == null ||
          context['state'] != 'active') {
        throw const auth.AuthUnavailable('stale_auth');
      }
      for (final key in [
        'dataset_key',
        'contributor_fingerprint',
        'connection_id',
        'consent_grant_id',
      ]) {
        if (context[key] is! String || (context[key] as String).isEmpty) {
          throw const auth.AuthUnavailable('scope_unavailable');
        }
      }
      if (context['writer_epoch'] is! int ||
          (context['writer_epoch'] as int) < 1) {
        throw const auth.AuthUnavailable('scope_unavailable');
      }
      return _Stamp(
        uuid,
        row.generation,
        row.ownerId!,
        row.loginInstance!,
        scope.localDataset,
        context,
      );
    });
  }

  /// Called only in the Running slice driver, or the tracked standalone read
  /// entry below. Status HTTP and all actual reads end before unit preparation.
  Future<CampaignSelection> select(CommunityStore store) async {
    _selected[store.db] = null;
    final before = await _stamp(store);
    final active = await store.meta(before.activationKey) != null;
    Map<String, Object?>? status;
    try {
      status = await source.read(before.scope['connection'] as String);
    } on CommunityAccountError {
      status = null;
    } on http.ClientException {
      status = null;
    } on TimeoutException {
      status = null;
    } on FormatException {
      status = null;
    }
    if (!before.same(await _stamp(store))) {
      throw const auth.AuthUnavailable('stale_auth');
    }
    final ingest = status?['ingest'];
    final contracts = ingest is Map ? ingest['contracts'] : null;
    final capability = status?['capability'];
    final unavailable =
        capability is Map && capability['state'] == 'capability_unavailable';
    final valid =
        !unavailable && contracts is List && contracts.every((c) => c is int);
    CatchupProtocol protocol;
    if (isStagingBuild) {
      protocol =
          CatchupProtocol.v3; // D24 affects routing, not campaign authority
    } else if (valid && contracts.contains(3)) {
      protocol = CatchupProtocol.v3;
    } else if (active) {
      if (!valid || (contracts.length == 1 && contracts.first == 1)) {
        throw const V3Failure('capability_unavailable', retryable: true);
      }
      throw const V3Failure('ingest_stopped', retryable: true);
    } else {
      protocol =
          resolveV3Activation(
                isStagingBuild: false,
                liveStatus: unavailable ? null : status,
                bundledAdvertiseV3: kBundledAdvertiseV3,
              ) ==
              V3Activation.v3
          ? CatchupProtocol.v3
          : CatchupProtocol.v2;
    }
    if (protocol == CatchupProtocol.v3 && status != null) {
      final consent = status['consent'], account = status['account'];
      final connection = status['connection'],
          official = status['official_account'];
      if (consent is! Map ||
          consent['grant_id'] != before.scope['grant'] ||
          account is! Map ||
          account['fingerprint'] != before.scope['fingerprint'] ||
          connection is! Map ||
          connection['status'] != 'active' ||
          connection['writer_epoch'] is! int ||
          connection['writer_epoch'] != before.scope['epoch'] ||
          connection['bound_to_current_session'] != true ||
          (status.containsKey('official_account') &&
              (official is! Map ||
                  official['dataset_key'] != before.scope['dataset']))) {
        throw const auth.AuthUnavailable('stale_auth');
      }
    }
    final operations = status?['upload_allowed'];
    final issue = operations is Map
        ? operations['can_issue_upload_session']
        : null;
    final allowed =
        issue is Map && issue['allowed'] == true && issue['code'] == 'allowed';
    final decision = CampaignSelection._(
      protocol,
      protocol == CatchupProtocol.v3 ? _directive(status, before) : null,
      before,
      isStagingBuild,
      allowed &&
          !(ingest is Map && ingest['paused'] == true) &&
          !await UploadPause.isPaused(store),
    );
    _selected[store.db] = decision;
    return decision;
  }

  CatchupDirective? _directive(Map<String, Object?>? status, _Stamp s) {
    final campaign = status?['campaign'];
    if (campaign == null) return null; // existing U-R/local/GC are independent
    if (campaign is! Map ||
        campaign['generation'] is! int ||
        (campaign['generation'] as int) < 1 ||
        (campaign['generation'] as int) > 9007199254740991 ||
        !const ['active', 'paused', 'completed'].contains(campaign['state']) ||
        !const ['campaign', 'recovery'].contains(campaign['purpose']) ||
        campaign['started_at'] is! String ||
        !RegExp(
          r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,6})?Z$',
        ).hasMatch(campaign['started_at'] as String) ||
        DateTime.tryParse(campaign['started_at'] as String) == null) {
      throw const V3Failure('capability_unavailable', retryable: true);
    }
    final operations = status?['upload_allowed'];
    final issue = operations is Map
        ? operations['can_issue_upload_session']
        : null;
    if (issue is! Map ||
        issue['allowed'] is! bool ||
        issue['code'] is! String ||
        ((issue['allowed'] == true) != (issue['code'] == 'allowed'))) {
      throw const V3Failure('capability_unavailable', retryable: true);
    }
    final generation = campaign['generation'] as int;
    return CatchupDirective(
      key: CampaignRunKey(
        accountId: s.owner,
        datasetKey: s.scope['dataset'] as String,
        localDatasetId: s.local,
        generation: generation,
      ),
      status: CampaignStatusInput(
        generation: generation,
        state: campaign['state'] as String,
        operation: 'can_issue_upload_session',
        uploadAllowed:
            campaign['state'] == 'active' && campaign['purpose'] == 'campaign'
            ? issue['code'] as String
            : 'campaign_not_active',
      ),
      advertisement: status,
      isStaging: isStagingBuild,
    );
  }

  Future<CatchupProtocol> protocol(CommunityStore store) async {
    if (core.AuthExecutionContext.current != null) {
      return _selected[store.db]?.protocol ?? CatchupProtocol.undetermined;
    }
    // Standalone dispatch does its status I/O in an actual native unit, too.
    final enter = ConsentCatchup.standaloneAuthEntry;
    if (enter == null) {
      throw const auth.AuthUnavailable('auth_fence_unavailable');
    }
    try {
      return await enter<CatchupProtocol>(
        store,
        (_) async => (await select(store)).protocol,
      );
    } on V3Failure {
      return CatchupProtocol.undetermined;
    } on auth.AuthUnavailable {
      return CatchupProtocol.undetermined;
    } on auth.AuthStale {
      return CatchupProtocol.undetermined;
    } on core.AuthFenceWait {
      // Standalone dispatch returns a bounded wait and never calls legacy on
      // unavailable status/admission. Owned cleanup errors are not these types:
      // the entry unwraps UnitCleanupPending and keeps its original owner.
      return CatchupProtocol.undetermined;
    }
  }

  Future<CatchupDirective?> directive(CommunityStore store) async =>
      _selected[store.db]?.directive;

  auth.AuthFencePort bind(CommunityStore store, auth.AuthFencePort inner) {
    final selection = _selected[store.db];
    return selection?.protocol == CatchupProtocol.v3
        ? _CampaignFence(store, inner, selection!)
        : inner;
  }
}

/// Original opaque tickets and all writer lifetime operations stay with the
/// product/core delegate. Only the status subject and D23 marker are composed.
class _CampaignFence implements auth.AuthFencePort {
  _CampaignFence(this.store, this.inner, this.selection);
  final CommunityStore store;
  final auth.AuthFencePort inner;
  final CampaignSelection selection;
  @override
  Future<auth.AuthTicket> captureTicket(
    auth.AuthSessionReader reader, {
    required core.AuthExecutionContext execution,
    required Map<String, Object?> scope,
  }) async {
    final ticket = await inner.captureTicket(
      reader,
      execution: execution,
      scope: scope,
    );
    if (!selection._stamp.accepts(ticket)) {
      throw const auth.AuthUnavailable('stale_auth');
    }
    return ticket;
  }

  @override
  Future<void> checkInTx(
    DatabaseExecutor tx,
    auth.AuthTicket ticket,
    core.AuthWriteContext wc,
  ) => inner.checkInTx(tx, ticket, wc);
  @override
  Future<T> withAuthWrite<T>({
    required auth.AuthTicket ticket,
    required core.AuthExecutionContext execution,
    required auth.AuthSqlAction<T> action,
  }) => inner.withAuthWrite(
    ticket: ticket,
    execution: execution,
    action: (tx, wc) async {
      await inner.checkInTx(tx, ticket, wc);
      if (!selection._staging &&
          await store.meta(selection._stamp.activationKey, tx) == null) {
        await store.setMeta(
          selection._stamp.activationKey,
          jsonEncode({
            'since': isoUtc(DateTime.now()),
            'contributor_fingerprint': selection._stamp.scope['fingerprint'],
          }),
          tx,
        );
      }
      return action(tx, wc);
    },
  );
}
