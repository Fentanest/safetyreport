import 'dart:convert';

import 'package:sqflite/sqflite.dart' show DatabaseExecutor;

import '../auth/auth_commit_fence.dart' show AuthFenceWait;
import '../community_store.dart';
import '../upload/share_upload_service.dart';
import '../v3/normal_observation.dart';
import 'sharing_assembly.dart'
    show CaptureConsentAttempt, readStoredRevocationRevision;

const firstShareConfirmationKey = 'sharing_first_job_confirmation_v1';
final _scopeHash = RegExp(r'^[0-9a-f]{64}$');

/// Local intent recorded by the final sharing button. It grants no permission
/// to register a writer, replace another phone, or upload.
final class FirstShareConfirmation {
  FirstShareConfirmation._(this._value);

  final Map<String, Object?> _value;

  String get id => _value['id'] as String;
  String get login => _value['login'] as String;
  String get database => _value['database'] as String;
  int get revocation => _value['revocation'] as int;
  bool get newConsent => _value['new_consent'] == true;
  bool get hasWriter => _value['connection'] != null;

  static Future<FirstShareConfirmation?> read(
    CommunityStore store, [
    DatabaseExecutor? executor,
  ]) async {
    final raw = await store.meta(firstShareConfirmationKey, executor);
    return raw == null ? null : parse(raw);
  }

  static FirstShareConfirmation parse(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, Object?> ||
        [
          'id',
          'scope',
          'database',
          'login',
        ].any((k) => decoded[k] is! String || (decoded[k] as String).isEmpty) ||
        !_scopeHash.hasMatch(decoded['scope'] as String) ||
        decoded['revocation'] is! int ||
        (decoded['revocation'] as int) < 0 ||
        decoded['new_consent'] is! bool ||
        (decoded.containsKey('connection')
            ? decoded.length != 8 ||
                decoded['connection'] is! String ||
                (decoded['connection'] as String).isEmpty ||
                decoded['epoch'] is! int ||
                (decoded['epoch'] as int) <= 0
            : decoded.length != 6)) {
      throw const FormatException('invalid_first_share_confirmation');
    }
    return FirstShareConfirmation._(decoded);
  }

  static Future<FirstShareConfirmation> remember(
    CommunityStore store,
    ShareUploadScope scope, {
    required String login,
    required bool Function() current,
    CaptureConsentAttempt? consent,
    ({String connection, int epoch})? writer,
  }) => store.transaction((tx) async {
    final database = await store.meta('db_incarnation', tx);
    final revocation = await readStoredRevocationRevision(tx);
    final context = writer == null ? null : await store.activeContext(tx);
    if (database == null ||
        database.isEmpty ||
        login.isEmpty ||
        await store.localDatasetId(tx) != scope.localDatasetId ||
        await store.meta('revoke_pending', tx) != null ||
        (writer != null &&
            (context?['connection_id'] != writer.connection ||
                context?['writer_epoch'] != writer.epoch)) ||
        (consent != null &&
            (consent.database != database ||
                consent.local != scope.localDatasetId ||
                consent.session.owner != scope.ownerId ||
                consent.session.loginInstance != login ||
                consent.revision != revocation)) ||
        !current()) {
      throw const AuthFenceWait('sharing_scope_changed');
    }
    final saved = FirstShareConfirmation._({
      'id': newUuidV4(),
      'scope': normalObligationScope(scope),
      'database': database,
      'login': login,
      'revocation': revocation,
      'new_consent': consent != null,
      if (writer != null) 'connection': writer.connection,
      if (writer != null) 'epoch': writer.epoch,
    });
    await store.setMeta(
      firstShareConfirmationKey,
      jsonEncode(saved._value),
      tx,
    );
    return saved;
  });

  bool matches(ShareUploadScope scope, String login, String database) =>
      _value['scope'] == normalObligationScope(scope) &&
      this.login == login &&
      this.database == database;

  bool confirmsWriter(Map<String, Object?> context) =>
      _value['connection'] != null &&
      _value['connection'] == context['connection_id'] &&
      _value['epoch'] == context['writer_epoch'];

  Future<bool> bindWriter(
    CommunityStore store,
    DatabaseExecutor tx,
    Map<String, Object?> context,
  ) async {
    final previous = _value['connection'];
    if (previous != null) return confirmsWriter(context);
    final connection = context['connection_id'];
    final epoch = context['writer_epoch'];
    if (connection is! String ||
        connection.isEmpty ||
        epoch is! int ||
        epoch <= 0) {
      return false;
    }
    await store.setMeta(
      firstShareConfirmationKey,
      jsonEncode({..._value, 'connection': connection, 'epoch': epoch}),
      tx,
    );
    return true;
  }

  static Future<bool> mayCreateJob(
    CommunityStore store,
    DatabaseExecutor tx,
    ShareUploadScope scope,
  ) async {
    final pending = await read(store, tx);
    final context = await store.activeContext(tx);
    return pending != null &&
        context != null &&
        pending._value['scope'] == normalObligationScope(scope) &&
        pending.database == await store.meta('db_incarnation', tx) &&
        pending.revocation == await readStoredRevocationRevision(tx) &&
        await store.localDatasetId(tx) == scope.localDatasetId &&
        await store.meta('access_explicit_denial_v1', tx) == null &&
        await store.meta('revoke_pending', tx) == null &&
        context['consent_grant_id'] == scope.consentGrantId &&
        context['dataset_key'] == scope.datasetKey &&
        context['contributor_fingerprint'] ==
            normalContributor(scope.ownerId) &&
        pending.confirmsWriter(context);
  }

  Future<void> forget(CommunityStore store) => store.transaction((tx) async {
    if ((await read(store, tx))?.id == id) {
      await tx.delete(
        'meta',
        where: 'key=?',
        whereArgs: [firstShareConfirmationKey],
      );
    }
  });
}
