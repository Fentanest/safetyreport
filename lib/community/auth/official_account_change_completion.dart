import 'dart:convert';
import 'dart:io';

import 'package:sqflite/sqflite.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../services/app_prefs_keys.dart';
import '../../services/community_auth_service.dart';
import '../../services/file_storage.dart';
import '../../services/local_db_service.dart';
import '../campaign/control/legacy_adoption_intake.dart';
import '../campaign/control/legacy_owner_scope.dart';
import '../creation_scope_record.dart';
import '../installation_identity_port.dart';
import '../gate/gate_state.dart' show datasetKeyForOfficialId;
import '../v3/normal_observation.dart' show normalContributor;
import 'auth_commit_fence.dart';
import 'same_account_resolution.dart';

import '../community_store.dart';
import '../gate/account_change_contract.dart';
import '../reconfirmation/reconfirmation_record.dart';
import 'pending_account_change.dart';

const officialAccountChangeCompletionKey =
    'official_account_change_completion_v1';
const _purpose = 'finish_previous_official_account_v1';

enum OfficialAccountCompletionPhase { prepared, applied, completed }

final class CompletedOfficialChangeOwnerProof {
  const CompletedOfficialChangeOwnerProof._(
    this.completion,
    this._shared,
    this._identity,
    this._login,
  );

  final OfficialAccountChangeCompletion completion;
  final String _shared, _identity;
  final LegacyOwnerLogin _login;

  Future<bool> matchesIn(DatabaseExecutor db) async {
    final database = db is Transaction ? db.database : db as Database;
    return database.path == _shared &&
        await DatabaseFiles.identity(File(_shared)) == _identity &&
        await completion.matchesAppliedSql(
          CommunityStore.attached(database),
          db,
          _login,
          beforeFirstBinding: true,
        );
  }
}

/// Local restart state for the conditional cleanup of a different official
/// dataset. The original fence and its receipts are never used as a progress
/// journal. A same-account acknowledgment cannot be parsed as this record.
final class OfficialAccountChangeCompletion {
  OfficialAccountChangeCompletion._(this.encoded, this._fields, this.phase);

  final String encoded;
  final Map<String, Object?> _fields;
  final OfficialAccountCompletionPhase phase;
  String get operationId => _fields['operation'] as String;
  String get currentDataset => _fields['dataset'] as String;
  String get pendingDigest => _fields['pending'] as String;
  String get oldLocal => _fields['local_before'] as String;
  String get newLocal => _fields['local_after'] as String;
  String get digest => (_fields['seal'] as Map)['digest'] as String;
  Map<String, Object?> get source =>
      Map.unmodifiable((_fields['source'] as Map).cast<String, Object?>());

  AccountChangeRequest get request => AccountChangeRequest(
    operationId: operationId,
    pendingDigest: pendingDigest,
    currentDataset: _fields['dataset'] as String,
    previous: (_fields['previous'] as List).map((value) {
      final row = value as Map;
      return (
        connectionId: row['connection_id'] as String,
        datasetKey: row['dataset_key'] as String,
      );
    }),
  );

  static Future<OfficialAccountChangeCompletion> sealPrepared({
    required AccountChangeRequest request,
    required String changeId,
    required String before,
    required String after,
    required Map<String, Object?> source,
    required AccountChangeCheck verdict,
  }) => _seal({
    'v': 1,
    'purpose': _purpose,
    'phase': OfficialAccountCompletionPhase.prepared.name,
    'operation': request.operationId,
    'pending': request.pendingDigest,
    'dataset': request.currentDataset,
    'previous': request.checkBody()['previous'],
    'change': changeId,
    'local_before': before,
    'local_after': after,
    'source': source,
    'decision': _decision(verdict),
  });

  static Map<String, Object?> _decision(AccountChangeCheck verdict) =>
      switch (verdict) {
        AccountChangeReady() => {
          'kind': 'confirmed_scope',
          'dataset': verdict.dataset,
          'binding_revision': verdict.bindingRevision,
          'writers': [
            for (final writer in verdict.activeWriters)
              {'connection': writer.connectionId, 'epoch': writer.epoch},
          ],
        },
        AccountChangeAlreadyCompleted() => {'kind': 'prior_cleanup'},
        _ => _invalid(),
      };

  bool matchesConfirmation(AccountChangeReady verdict) =>
      verdict.isFor(request) &&
      reconfirmationDigest(
            'official_change_confirmation',
            _fields['decision'],
          ) ==
          reconfirmationDigest(
            'official_change_confirmation',
            _decision(verdict),
          );

  Future<OfficialAccountChangeCompletion> applied(
    AccountChangeReceipt receipt,
  ) {
    if (phase != OfficialAccountCompletionPhase.prepared ||
        !receipt.isFor(request)) {
      _invalid();
    }
    return _seal(
      {
        ..._fields,
        'phase': OfficialAccountCompletionPhase.applied.name,
        'server': {
          'digest': receipt.digest,
          'kind': receipt.kind,
          'completed_at': receipt.completedAt.toIso8601String(),
          'deletions': [
            for (final deletion in receipt.deletions)
              {
                'dataset_key': deletion.dataset,
                'deletion_id': deletion.deletionId,
                'deleted_at': deletion.at.toIso8601String(),
              },
          ],
        },
      }..remove('seal'),
    );
  }

  Future<OfficialAccountChangeCompletion> completed() {
    if (phase != OfficialAccountCompletionPhase.applied) _invalid();
    return _seal(
      {..._fields, 'phase': OfficialAccountCompletionPhase.completed.name}
        ..remove('seal'),
    );
  }

  static Future<OfficialAccountChangeCompletion> _seal(
    Map<String, Object?> value,
  ) async {
    final digest = reconfirmationDigest(_purpose, value);
    final mac = await reconfirmationChannel.invokeMethod<String>(
      'sealOfficialAccountReconfirmation',
      {'digest': digest},
    );
    return parse(
      jsonEncode({
        ...value,
        'seal': {'digest': digest, 'mac': mac},
      }),
    );
  }

  Future<bool> verify() async =>
      await reconfirmationChannel.invokeMethod<bool>(
        'verifyOfficialAccountReconfirmation',
        Map<String, Object?>.from(_fields['seal'] as Map),
      ) ==
      true;

  static OfficialAccountChangeCompletion parse(String encoded) {
    final fields = jsonDecode(encoded);
    if (fields is! Map || jsonEncode(fields) != encoded) _invalid();
    final phase = switch (fields['phase']) {
      'prepared' => OfficialAccountCompletionPhase.prepared,
      'applied' => OfficialAccountCompletionPhase.applied,
      'completed' => OfficialAccountCompletionPhase.completed,
      _ => _invalid(),
    };
    final hasServer = phase != OfficialAccountCompletionPhase.prepared;
    if (!reconfirmationKeys(fields, {
          'v',
          'purpose',
          'phase',
          'operation',
          'pending',
          'dataset',
          'previous',
          'change',
          'local_before',
          'local_after',
          'source',
          'decision',
          'seal',
          if (hasServer) 'server',
        }) ||
        fields['v'] is! int ||
        fields['v'] != 1 ||
        fields['purpose'] != _purpose ||
        !['operation', 'change', 'local_before', 'local_after'].every(
          (key) => reconfirmationMatch(reconfirmationUuid, fields[key]),
        ) ||
        fields['local_before'] == fields['local_after'] ||
        !reconfirmationMatch(reconfirmationHash, fields['pending']) ||
        !reconfirmationMatch(reconfirmationHash, fields['dataset']) ||
        fields['previous'] is! List) {
      _invalid();
    }
    for (final pair in fields['previous'] as List) {
      if (!reconfirmationKeys(pair, {'connection_id', 'dataset_key'}) ||
          pair is! Map ||
          !reconfirmationMatch(reconfirmationUuid, pair['connection_id']) ||
          !reconfirmationMatch(reconfirmationHash, pair['dataset_key'])) {
        _invalid();
      }
    }
    final source = fields['source'];
    if (!reconfirmationKeys(source, {
          'target',
          'session',
          'files',
          'installation',
          'pin',
          'database',
          'configuration',
          'official_epoch',
          'login_generation',
          'work',
          'source',
          'denial',
          'prefs_denial',
          'denial_reason',
          'capture',
          'capture_revision',
          'secret',
          'journal',
          'context',
        }) ||
        source is! Map ||
        ![
          'target',
          'session',
          'files',
          'pin',
          'official_epoch',
          'journal',
          'context',
        ].every(
          (key) => reconfirmationMatch(reconfirmationHash, source[key]),
        ) ||
        !reconfirmationMatch(reconfirmationUuid, source['installation']) ||
        (source['database'] != null &&
            !reconfirmationMatch(reconfirmationUuid, source['database'])) ||
        (source['configuration'] != null &&
            (source['configuration'] is! int ||
                (source['configuration'] as int) < 0)) ||
        ![
          'work',
          'source',
          'denial',
          'prefs_denial',
        ].every((key) => reconfirmationGeneration(source[key])) ||
        (source['login_generation'] != null &&
            (source['login_generation'] is! int ||
                (source['login_generation'] as int) < 1)) ||
        source['denial'] == null ||
        source['denial'] == '0' ||
        !{
          'reauth_required',
          'writer_superseded',
        }.contains(source['denial_reason']) ||
        source['capture_revision'] is! int ||
        (source['capture_revision'] as int) < 0 ||
        (source['capture_revision'] as int) >= authGenerationMax ||
        !['capture', 'secret'].every(
          (key) =>
              source[key] == null ||
              reconfirmationMatch(reconfirmationHash, source[key]),
        )) {
      _invalid();
    }

    final result = OfficialAccountChangeCompletion._(
      encoded,
      Map.unmodifiable(fields.cast<String, Object?>()),
      phase,
    );
    if (!result.request.allPrevious ||
        result.request.previous.length != (fields['previous'] as List).length) {
      _invalid();
    }
    final decision = fields['decision'];
    if (decision is! Map) _invalid();
    switch (decision['kind']) {
      case 'confirmed_scope':
        if (!reconfirmationKeys(decision, {
              'kind',
              'dataset',
              'binding_revision',
              'writers',
            }) ||
            !reconfirmationMatch(reconfirmationHash, decision['dataset']) ||
            !reconfirmationMatch(
              reconfirmationUuid,
              decision['binding_revision'],
            ) ||
            decision['writers'] is! List ||
            result.request.previous.any(
              (scope) => scope.datasetKey != decision['dataset'],
            )) {
          _invalid();
        }
        final seen = <String>{};
        for (final writer in decision['writers'] as List) {
          if (!reconfirmationKeys(writer, {'connection', 'epoch'}) ||
              writer is! Map ||
              !reconfirmationMatch(reconfirmationUuid, writer['connection']) ||
              writer['epoch'] is! int ||
              (writer['epoch'] as int) < 1 ||
              !seen.add(writer['connection'] as String)) {
            _invalid();
          }
        }
      case 'prior_cleanup':
        if (decision.length != 1) _invalid();
      default:
        _invalid();
    }
    if (hasServer) {
      final server = fields['server'];
      if (!reconfirmationKeys(server, {
            'digest',
            'kind',
            'completed_at',
            'deletions',
          }) ||
          server is! Map ||
          !{'operation', 'prior_deletion'}.contains(server['kind']) ||
          !reconfirmationMatch(reconfirmationHash, server['digest']) ||
          !reconfirmationUtc(server['completed_at']) ||
          server['deletions'] is! List) {
        _invalid();
      }
      final pending = result.request.previous
          .map((scope) => scope.datasetKey)
          .toSet();
      final completed = DateTime.parse(server['completed_at'] as String);
      var last = false;
      for (final deletion in server['deletions'] as List) {
        if (!reconfirmationKeys(deletion, {
              'dataset_key',
              'deletion_id',
              'deleted_at',
            }) ||
            deletion is! Map ||
            !pending.remove(deletion['dataset_key']) ||
            !reconfirmationMatch(reconfirmationUuid, deletion['deletion_id']) ||
            !reconfirmationUtc(deletion['deleted_at'])) {
          _invalid();
        }
        final at = DateTime.parse(deletion['deleted_at'] as String);
        if (at.isAfter(completed)) _invalid();
        last |= at == completed;
      }
      if (pending.isNotEmpty || !last) _invalid();
    }
    final seal = fields['seal'];
    final unsigned = Map<String, Object?>.from(fields)..remove('seal');
    if (!reconfirmationKeys(seal, {'digest', 'mac'}) ||
        seal is! Map ||
        seal['digest'] != reconfirmationDigest(_purpose, unsigned) ||
        !reconfirmationMatch(reconfirmationHash, seal['mac'])) {
      _invalid();
    }
    return result;
  }

  static Future<OfficialAccountChangeCompletion?> current(
    CommunityStore store,
  ) async {
    final raw = await store.meta(officialAccountChangeCompletionKey);
    if (raw == null) return null;
    final completion = parse(raw);
    if (completion.phase != OfficialAccountCompletionPhase.completed) {
      return null;
    }
    final auth = CommunityAuthService.configuredProvider;
    final login = await auth?.readExistingAccountChangeLogin();
    final uuid = await store.meta('db_incarnation');
    if (login == null || login.tag == null || uuid == null) return null;
    final row = await AuthCommitFence(
      store: store,
      dbUuid: uuid,
    ).readAuthority();
    if (row?.phase != AuthPhase.stable ||
        row?.loginInstance != login.tag ||
        row?.ownerId != login.owner) {
      return null;
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final username = prefs.getString(AppPrefsKeys.standaloneUsername);
    if (username == null || username.trim().isEmpty) return null;
    final personal = await CreationScopeRecord.canonicalizeOwnerDb(
      await LocalDbService.getDbPath(),
    );
    final shared = await CreationScopeRecord.canonicalizeOwnerDb(store.path);
    final binding = await completion.checkBeforeBinding(
      login: login,
      dataset: datasetKeyForOfficialId(username),
      personal: personal,
      shared: shared,
      personalIdentity: await DatabaseFiles.identity(File(personal)),
      sharedIdentity: await DatabaseFiles.identity(File(shared)),
    );
    if (binding == null ||
        await const OwnerLegacyIntakeReader().readReconfirmationMember(
              personal,
            ) !=
            login.member ||
        !await completion.matchesAppliedSql(
          store,
          store.db,
          login,
          beforeFirstBinding: false,
        )) {
      return null;
    }
    return completion;
  }

  Future<CompletedOfficialChangeOwnerProof?> checkBeforeBinding({
    required LegacyOwnerLogin login,
    required String dataset,
    required String personal,
    required String shared,
    required String personalIdentity,
    required String sharedIdentity,
  }) async {
    final claim = source;
    if (phase != OfficialAccountCompletionPhase.completed ||
        dataset != currentDataset ||
        SameAccountResolution.loginDigest(login) != claim['session']) {
      return null;
    }
    final install = await InstallationIdentityPort.inspectExisting();
    if (install is! InstallationIdentityPresent ||
        install.installId != claim['installation'] ||
        reconfirmationFilesDigest(
              install.installId,
              personal,
              personalIdentity,
              shared,
              sharedIdentity,
            ) !=
            claim['files']) {
      return null;
    }
    final pin = claim['database'] == null
        ? await reconfirmationChannel.invokeMethod<String>(
            'readReconfirmationOriginPin',
          )
        : reconfirmationDigest('account_change_bound_store', [
            install.installId,
            claim['database'],
            shared,
            sharedIdentity,
          ]);
    if (pin != claim['pin'] || !await verify()) return null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    if (prefs.get('native_config_generation') != claim['configuration'] ||
        reconfirmationDigest(
              'same_account_official_epoch',
              prefs.get(AppPrefsKeys.officialSessionEpoch),
            ) !=
            claim['official_epoch']) {
      return null;
    }
    return CompletedOfficialChangeOwnerProof._(
      this,
      shared,
      sharedIdentity,
      login,
    );
  }

  Future<bool> matchesAppliedSql(
    CommunityStore store,
    DatabaseExecutor db,
    LegacyOwnerLogin login, {
    required bool beforeFirstBinding,
  }) async {
    if (phase == OfficialAccountCompletionPhase.prepared ||
        await store.meta(officialAccountChangeCompletionKey, db) != encoded ||
        await store.meta('local_dataset_id', db) != newLocal ||
        await store.meta('work_generation', db) != source['work'] ||
        await store.meta('source_generation', db) != source['source'] ||
        await store.meta('revoke_pending', db) != null ||
        (await db.query(
          'meta',
          where: "key GLOB 'deletion_pending:*'",
          limit: 1,
        )).isNotEmpty ||
        !await matchesFence(store, db)) {
      return false;
    }
    final datasets = request.previous.map((scope) => scope.datasetKey).toSet();
    final ownership = await db.rawQuery(
      'SELECT rowid AS source_rowid, project_namespace, contributor_fingerprint, '
      'dataset_key, connection_id, writer_epoch, consent_grant_id, event_id, '
      'source_revision, blocked_reason FROM source_journal '
      'WHERE local_dataset_id=? ORDER BY rowid',
      [oldLocal],
    );
    final pending = <Map<String, Object?>>[];
    for (final row in ownership) {
      if (row['project_namespace'] != login.project ||
          row['contributor_fingerprint'] != normalContributor(login.owner) ||
          !datasets.contains(row['dataset_key']) ||
          row['blocked_reason'] != 'deleted_by_user') {
        return false;
      }
      pending.add(Map.of(row)..remove('blocked_reason'));
    }
    final history = jsonDecode(
      await store.meta('dataset_history', db) ?? 'null',
    );
    if (pending.isEmpty ||
        reconfirmationDigest('official_change_old_journal', pending) !=
            source['journal'] ||
        history is! List ||
        history
                .where(
                  (row) =>
                      row is Map &&
                      row['dataset_id'] == oldLocal &&
                      row['reason'] == 'official_account_change',
                )
                .length !=
            1) {
      return false;
    }
    if (!beforeFirstBinding) return true;
    final capture = await store.meta('sharing_capture_origin_v1', db);
    if (source['capture'] == null) {
      if (capture != null) return false;
    } else {
      final retired = jsonDecode(capture ?? 'null');
      if (!reconfirmationKeys(retired, {'revocation_revision', 'revoked_at'}) ||
          retired is! Map ||
          retired['revocation_revision'] !=
              (source['capture_revision'] as int) + 1 ||
          !reconfirmationUtc(retired['revoked_at'])) {
        return false;
      }
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    return await store.meta('access_explicit_denial_v1', db) == null &&
        await store.meta('access_denial_revision_v1', db) ==
            '${int.parse(source['denial'] as String) + 1}' &&
        prefs.get('community_access_revision_v1') == source['prefs_denial'];
  }

  Future<bool> matchesFence(CommunityStore store, DatabaseExecutor db) async {
    final fence = await store.meta(reconfirmationFenceKey, db);
    if (fence == null ||
        await store.meta(reconfirmationKey, db) != null ||
        await store.meta(reapprovalProgressKey, db) != null) {
      return false;
    }
    final raw = jsonDecode(fence);
    return raw is Map &&
        raw['target_digest'] == source['target'] &&
        raw['change_id'] == _fields['change'] &&
        raw['remote_disposition'] == 'pending' &&
        pendingAccountChangeDigest(fence, {
              for (final row in await db.query(
                'meta',
                where: "key GLOB 'official_account_change_receipt:*'",
                columns: ['key', 'value'],
                orderBy: 'key',
              ))
                row['key'] as String: row['value'] as String,
            }) ==
            pendingDigest;
  }
}

Never _invalid() =>
    throw const FormatException('official_account_completion_invalid');
