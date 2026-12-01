import 'package:shared_preferences/shared_preferences.dart';

import '../../services/community_auth_service.dart';
import '../../services/file_storage.dart';
import '../community_store.dart';
import '../creation_identity_reader.dart';
import '../gate/access_evidence.dart';
import '../gate/gate_state.dart';
import '../gate/status_verification.dart';
import '../sharing/sharing_assembly.dart';
import 'auth_commit_fence.dart';
import 'auth_control_adapters.dart';
import 'auth_control_sharing.dart';
import 'bootstrap_first_bind.dart';
import 'shared_scope_assessment.dart';

/// The observed age plus monotonic elapsed time bounds a proof even if the
/// device clock moves backwards.
final class HeadlessStatusAge {
  HeadlessStatusAge(
    this.verifiedAt,
    DateTime observedAt, {
    Duration Function()? elapsed,
  }) : initialAge = observedAt.difference(
         DateTime.fromMillisecondsSinceEpoch(verifiedAt),
       ) {
    final watch = Stopwatch()..start();
    _elapsed = elapsed ?? () => watch.elapsed;
  }
  final int verifiedAt;
  final Duration initialAge;
  late final Duration Function() _elapsed;

  bool isFresh(DateTime now, Duration maxAge) =>
      initialAge >= Duration.zero &&
      initialAge + _elapsed() <= maxAge &&
      withinSuccessfulCheck(verifiedAt, now, maxAge);
}

Object _attemptScope(AccessAttempt attempt) => (
  attempt.denial,
  attempt.nativeRevision,
  attempt.work,
  attempt.local,
  attempt.database,
  attempt.configuration,
  attempt.username,
);

/// A coherent, committed upload proof and its non-status scope. This reader
/// accepts a new successful publication without changing the write-side CAS.
final class BackgroundUploadStatus {
  BackgroundUploadStatus._(
    this.generation,
    this.raw,
    this.proof,
    this.attempt,
    this.writerDigest,
    this.auth,
    this.identityRevision,
    this.age,
  );

  final String generation, raw, writerDigest;
  final Map<String, Object?> proof;
  final AccessAttempt attempt;
  final CommunityAuthService auth;
  final int identityRevision;
  final HeadlessStatusAge age;

  static Future<BackgroundUploadStatus?> read(
    AccessEvidence evidence,
    DateTime now,
  ) async {
    final elapsed = Stopwatch()..start();
    final auth = CommunityAuthService.instance;
    final revision = auth.accountIdentityRevision;
    final publication = await evidence.readUploadStatus(now);
    if (publication == null) return null;
    final proof = AccessEvidence.decode(publication.proof)!;
    final attempt = await evidence.begin();
    final writer = await auth.readBackgroundWriter();
    final context = proof['context'] as Map;
    if (attempt.statusGeneration != publication.generation ||
        attempt.identityAtStart != publication.proof ||
        proof['status_denial_revision'] != attempt.denial ||
        proof['status_work_generation'] != attempt.work ||
        proof['access_revision'] != attempt.nativeRevision ||
        proof['local'] != attempt.local ||
        proof['database'] != attempt.database ||
        proof['native_generation'] != attempt.configuration ||
        writer == null ||
        writer.connection != context['connection_id'] ||
        writer.dataset != context['dataset_key'] ||
        writer.epoch != context['writer_epoch'] ||
        !await evidence.attemptCurrent(attempt) ||
        evidence.prefs.getString(processingIdentityKey) != publication.proof ||
        await evidence.store.meta('access_explicit_denial_v1') != null ||
        // attemptCurrent also permits probe-wait for writers. Sending does not.
        await evidence.store.meta(statusVerificationKey) !=
            publication.generation ||
        auth.accountIdentityRevision != revision ||
        !identical(CommunityAuthService.instance, auth)) {
      return null;
    }
    return BackgroundUploadStatus._(
      publication.generation,
      publication.proof,
      proof,
      attempt,
      writer.digest,
      auth,
      revision,
      HeadlessStatusAge(
        publication.verifiedAt,
        now,
        elapsed: () => elapsed.elapsed,
      ),
    );
  }

  bool sameScope(BackgroundUploadStatus previous) =>
      identical(auth, previous.auth) &&
      identityRevision == previous.identityRevision &&
      writerDigest == previous.writerDigest &&
      _attemptScope(attempt) == _attemptScope(previous.attempt) &&
      proof['identity'] == previous.proof['identity'] &&
      proof['status_auth_generation'] ==
          previous.proof['status_auth_generation'] &&
      matchesContext(previous.proof['context'] as Map);

  bool matchesContext(Map context) {
    final current = proof['context'] as Map;
    return contextFields.every((key) => current[key] == context[key]);
  }

  bool samePublication(BackgroundUploadStatus previous) =>
      generation == previous.generation && raw == previous.raw;

  bool advances(BackgroundUploadStatus previous) =>
      generation != previous.generation &&
      age.verifiedAt >= previous.age.verifiedAt;
}

/// One upload dispatch and its own root. Status-only work never enters here.
/// The stored writer and the just-published admission must agree before a
/// native unit is allocated, and again before the unit can do business.
final class BackgroundUploadAuthority {
  BackgroundUploadAuthority({
    required this.store,
    required this.prefs,
    required this.sharing,
    this.clock = DateTime.now,
    this.prepareUnits = prepareBoundWorkerUnits,
  }) : auth = CommunityAuthService.instance;

  final CommunityStore store;
  final SharedPreferences prefs;
  final SharingStatusService sharing;
  final DateTime Function() clock;
  final Future<AuthBusinessUnitProvider> Function({
    required CommunityStore store,
    required String dbUuid,
    required Future<void> Function() verifyCurrent,
  })
  prepareUnits;
  final CommunityAuthService auth;
  Future<AuthBusinessUnitProvider>? _installing;

  Future<T> run<T>(Future<T> Function() body) =>
      AuthControlSharing.withWorkerSharing(
        service: sharing,
        mayQueryServer: sharing.mayQueryServer,
        isSharingActive: sharing.isSharingActive,
        body: () async {
          final units = await (_installing ??= _prepare());
          return AuthCommitFenceBindings.withWorkerUnits(units, body);
        },
      );

  Future<AuthBusinessUnitProvider> _prepare() async {
    final initial = await _read();
    var pinned = initial.status;
    Future<void> verifyCurrent() async {
      final current = await _read();
      if (current.scope != initial.scope ||
          !current.status.sameScope(pinned) ||
          !await initial.admission.current(store.db)) {
        throw const AuthFenceWait('scope_changed');
      }
      final now = clock();
      if (!pinned.age.isFresh(now, communityGateFreshMaxAge) ||
          !current.status.age.isFresh(now, communityGateFreshMaxAge)) {
        throw const AuthFreshSharingRequired();
      }
      if (current.status.samePublication(pinned)) return;
      if (!current.status.advances(pinned)) {
        throw const AuthFreshSharingRequired();
      }
      pinned = current.status;
    }

    return prepareUnits(
      store: store,
      dbUuid: initial.database,
      verifyCurrent: verifyCurrent,
    );
  }

  Future<
    ({
      String database,
      Object scope,
      BackgroundUploadStatus status,
      SharingWorkAdmission admission,
    })
  >
  _read() async {
    if (!identical(SharingScope.service, sharing) ||
        !identical(CommunityAuthService.instance, auth)) {
      throw const AuthFenceWait('sharing_scope_changed');
    }
    final identityRevision = auth.accountIdentityRevision;
    final evidence = AccessEvidence(store, prefs);
    final attempt = await evidence.begin();
    if (statusVerificationPending(attempt.statusGeneration)) {
      throw const AuthFreshSharingRequired();
    }
    final admission = await SharingWorkAdmission.read(store);
    final binding = await AccessBinding.current(
      store,
      prefs,
      auth: auth,
      namespace: projectNamespace(auth.config.supabaseUrl),
    );
    final writer = await auth.readBackgroundWriter();
    if (admission == null ||
        binding == null ||
        writer == null ||
        binding.context['state'] != 'active' ||
        writer.connection != binding.context['connection_id'] ||
        writer.dataset != binding.dataset ||
        writer.epoch != binding.context['writer_epoch']) {
      throw const AuthFenceWait('scope_changed');
    }
    final authority = await AuthCommitFence(
      store: store,
      dbUuid: binding.database,
    ).readAuthority();
    if (authority?.phase != AuthPhase.stable ||
        authority?.dbUuid != binding.database ||
        authority?.ownerId != binding.sessionOwnerId ||
        authority?.loginInstance != binding.login) {
      throw const AuthFenceWait('auth_authority_unavailable');
    }
    final target = await DatabaseStorage.resolve(store.path);
    final journal = await PublicationJournal.read(
      PublishPaths.journalFor(target.path),
    );
    if (target.path != store.path ||
        (journal != null && journal.phase != PublicationPhase.published)) {
      throw const AuthFenceWait('db_unverified');
    }
    final creation = await FileCreationIdentityReader(
      logicalStore: target.path,
      scopeRoot: store.creationScopeRoot,
    ).readCurrent();
    if (creation is! CreationIdentityPresent ||
        creation.dbUuid != binding.database) {
      throw const AuthFenceWait('db_unverified');
    }
    final status = await BackgroundUploadStatus.read(evidence, clock());
    if (status == null ||
        !status.age.isFresh(clock(), communityGateFreshMaxAge)) {
      throw const AuthFreshSharingRequired();
    }
    if (_attemptScope(status.attempt) != _attemptScope(attempt) ||
        status.proof['identity'] != binding.identity ||
        status.proof['status_auth_generation'] != authority!.generation ||
        !status.matchesContext(binding.context) ||
        status.writerDigest != writer.digest ||
        !await admission.current(store.db) ||
        auth.accountIdentityRevision != identityRevision ||
        !identical(SharingScope.service, sharing)) {
      throw const AuthFenceWait('scope_changed');
    }
    return (
      database: binding.database,
      admission: admission,
      scope: (
        creation.creationOperationId,
        target.family,
        binding.identity,
        writer.digest,
        authority.generation,
        identityRevision,
        attempt.denial,
        attempt.nativeRevision,
        attempt.work,
      ),
      status: status,
    );
  }
}
