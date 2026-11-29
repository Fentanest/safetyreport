part of 'shared_scope_assessment.dart';

/// Revocation receipt only. It grants no personal-file, shared-write or native
/// completion authority. OWNER retains its original file locks and phase guard.
final class LocalOfficialScopeReceipt {
  LocalOfficialScopeReceipt._(
    this.changeId,
    this.targetDigest,
    this.remoteDisposition,
    this.assessment,
  );
  final String changeId, targetDigest;
  final RemoteBindingDisposition remoteDisposition;
  final SharedScopeAssessment assessment;

  /// Before a personal effect, recheck the actual guard and the committed scope.
  /// OWNER must also check its independent file/config/phase snapshot.
  Future<void> requireCurrent(AccountChangeGuard guard) async {
    await guard.check();
    final now = await assessment._reader.assess();
    if (now.scopeStamp != assessment.scopeStamp ||
        now.kind == SharedScopeKind.unavailable) {
      throw const AuthFenceWait('local_scope_changed');
    }
  }

  @override
  String toString() => 'LocalOfficialScopeReceipt(${remoteDisposition.name})';
}

/// No install, native call, remote call, session deletion or auth-row creation.
/// A stale assessment never switches the attempt's chosen execution mode.
Future<LocalOfficialScopeReceipt> prepareLocalOfficialScopeChange({
  required AccountChangeGuard guard,
  required SharedScopeAssessment expectedAssessment,
  required String targetDigest,
  required String changeId,
}) async {
  if (!identical(AccountChangeGuard.current, guard) ||
      !identical(guard.store.db, expectedAssessment._reader.store.db) ||
      AuthExecutionContext.current != null ||
      AuthTransitionCapability.current != null) {
    throw const AuthFenceWait('local_scope_admission_required');
  }
  if (changeId.isEmpty || !RegExp(r'^[0-9a-f]{64}$').hasMatch(targetDigest)) {
    throw const AuthFenceWait('local_scope_descriptor_invalid');
  }
  final reader = expectedAssessment._reader;
  await guard.check();
  final observed = await reader.assess();
  if (observed.scopeStamp != expectedAssessment.scopeStamp) {
    throw const AuthFenceWait('local_scope_changed');
  }
  final sql = observed._sql;
  final external = observed._external;
  if (sql == null ||
      external == null ||
      observed.kind == SharedScopeKind.unavailable) {
    throw const AuthFenceWait('shared_scope_unavailable');
  }
  final previous = sql.changeRecord;
  final sameChange = previous?['change_id'] == changeId;
  if (sameChange && previous!['target_digest'] != targetDigest) {
    throw const AuthFenceWait('local_scope_descriptor_changed');
  }
  // An already committed fence may be resumed only for the same personal phase.
  final matchingRecovery =
      sameChange &&
      observed.reason == 'personal_change_pending' &&
      external.local.personalChangeId == changeId &&
      external.local.personalTargetDigest == targetDigest;
  if (observed.kind == SharedScopeKind.pending && !matchingRecovery) {
    throw const AuthFenceWait('local_scope_transition_pending');
  }
  final admission = SyncOperationAdmission.transitionAdmission(guard.store);
  if (admission == null) {
    throw const AuthFenceWait('local_scope_admission_required');
  }
  final previousPending = !sameChange && previous?['remote_disposition'] == 'pending';
  final previouslyCompleted = previousPending
      ? await OfficialAccountChangeCompletion.current(guard.store) : null;
  final previouslyClosed = previousPending && previouslyCompleted == null
      ? await SameAccountResolution.readCurrent(guard.store) : null;
  late RemoteBindingDisposition disposition;
  late _SqlScope committed;
  await guard.write('local_official_scope_fence', (tx) async {
    if (!await admission.current(tx)) {
      throw const AuthFenceWait('local_scope_admission_required');
    }
    final current = await reader._readSql(tx);
    if (_scopeStamp(current.values) != _scopeStamp(sql.values)) {
      throw const AuthFenceWait('local_scope_changed');
    }
    if (sameChange) {
      if (previous!['fenced_sql_stamp'] != _fencedSqlStamp(current) ||
          previous['external_stamp'] != _revocationExternalStamp(external)) {
        throw const AuthFenceWait('local_scope_changed');
      }
      disposition = _remoteDisposition(previous['remote_disposition']);
      committed = current;
      return;
    }
    final auth = current.auth;
    if (auth?.phase == AuthPhase.transitioning || auth?.pendingOpId != null) {
      throw const AuthFenceWait('local_scope_transition_pending');
    }
    if (auth?.phase == AuthPhase.stable) {
      if (auth!.generation == authGenerationMax) {
        throw const AuthFenceWait('auth_generation_exhausted');
      }
      final count = await tx.update(
        'auth_authority',
        {'auth_generation': auth.generation + 1, 'phase': 'reauth_required'},
        where:
            "id=1 AND db_incarnation=? AND auth_generation=? AND phase='stable' AND pending_op_id IS NULL",
        whereArgs: [auth.dbUuid, auth.generation],
      );
      if (count != 1) throw const AuthFenceWait('local_scope_changed');
    }
    final completed = previouslyCompleted != null &&
        await guard.store.meta(officialAccountChangeCompletionKey, tx) == previouslyCompleted.encoded &&
        await previouslyCompleted.matchesFence(guard.store, tx);
    final scopes = <Object?>[
      if (!completed && previous?['remote_disposition'] == 'pending' &&
          (previouslyClosed == null || !await previouslyClosed.matchesOriginal(
            guard.store, tx, beforeFirstBinding: false,
          )))
        ...(previous!['remote_scopes'] as List),
    ];
    final scope = <String, Object?>{
      'owner': auth?.ownerId ?? external.session.ownerId,
      'namespace': external.session.projectNamespace,
      'context': current.context,
      'history': external.session.history.map((h) => h.values).toList(),
    };
    // Unknown remote identifiers remain an explicit recheck obligation. Never
    // invent a grant or declare a server release from local session absence.
    if (observed.kind != SharedScopeKind.provenAbsent) {
      if (_blankRecordedScope(scope) &&
          (scope['context'] == null ||
              _emptyInactiveContext(current.context!))) {
        // A binding, activity or another observation can require rechecking
        // even when there is no durable remote ID to put in this scope.
        scope['unresolved'] = true;
      }
      if (!scopes.any((s) => _scopeStamp(s) == _scopeStamp(scope))) {
        scopes.add(scope);
      }
      await guard.deactivate(tx);
      final revision = current.meta['access_denial_revision_v1'];
      if (revision != null &&
          !RegExp(r'^(0|[1-9][0-9]*)$').hasMatch(revision)) {
        throw const AuthFenceWait('access_revision_invalid');
      }
      final number = revision == null ? 0 : int.tryParse(revision);
      if (number == null || number >= authGenerationMax) {
        throw const AuthFenceWait('access_revision_exhausted');
      }
      await guard.store.setMeta(
        'access_denial_revision_v1',
        '${number + 1}',
        tx,
      );
      await guard.store.setMeta(
        'access_explicit_denial_v1',
        sharedScopeAccessReason,
        tx,
      );
    }
    disposition = scopes.isEmpty
        ? RemoteBindingDisposition.notApplicable
        : RemoteBindingDisposition.pending;
    final after = await reader._readSql(tx);
    await guard.store.setMeta(
      sharedScopeChangeRecordKey,
      jsonEncode({
        'v': 1,
        'change_id': changeId,
        'target_digest': targetDigest,
        'remote_disposition': _remoteWire(disposition),
        'remote_scopes': scopes,
        'external_stamp': _revocationExternalStamp(external),
        'fenced_sql_stamp': _fencedSqlStamp(after),
      }),
      tx,
    );
    committed = await reader._readSql(tx);
  });
  // An external-store race cannot undo the revocation. It stops the personal
  // effect while retaining the durable fence for explicit recovery.
  final afterExternal = await reader._readExternal();
  if (_scopeStamp(afterExternal.values) != _scopeStamp(external.values)) {
    throw const AuthFenceWait('local_scope_changed');
  }
  await guard.check();
  return LocalOfficialScopeReceipt._(
    changeId,
    targetDigest,
    disposition,
    reader._classify(afterExternal, committed),
  );
}

String _fencedSqlStamp(_SqlScope sql) {
  final values = Map<String, Object?>.of(sql.values);
  final meta = Map<String, String?>.of(sql.meta)
    ..remove(sharedScopeChangeRecordKey);
  values['meta'] = meta;
  return _scopeStamp(values);
}

String _revocationExternalStamp(_ExternalScope external) {
  // Only the same OWNER phase may advance across a crash. Its owner, file and
  // configuration revision remain pinned; phase matching is checked separately.
  final values = Map<String, Object?>.of(external.values);
  final local = Map<String, Object?>.of(external.local.values)
    ..remove('personal_state')
    ..remove('personal_change')
    ..remove('personal_target');
  values['local'] = local;
  return _scopeStamp(values);
}

RemoteBindingDisposition _remoteDisposition(Object? value) => switch (value) {
  'not_applicable' => RemoteBindingDisposition.notApplicable,
  'pending' => RemoteBindingDisposition.pending,
  'confirmed' => RemoteBindingDisposition.confirmed,
  _ => throw const AuthFenceWait('shared_change_record_invalid'),
};
String _remoteWire(RemoteBindingDisposition value) => switch (value) {
  RemoteBindingDisposition.notApplicable => 'not_applicable',
  RemoteBindingDisposition.pending => 'pending',
  RemoteBindingDisposition.confirmed => 'confirmed',
};
