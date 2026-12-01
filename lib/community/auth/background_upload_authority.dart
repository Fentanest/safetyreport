import 'package:shared_preferences/shared_preferences.dart';

import '../../services/community_auth_service.dart';
import '../../services/file_storage.dart';
import '../community_store.dart';
import '../creation_identity_reader.dart';
import '../gate/access_evidence.dart';
import '../gate/gate_state.dart';
import '../sharing/sharing_assembly.dart';
import 'auth_commit_fence.dart';
import 'auth_control_adapters.dart';
import 'auth_control_sharing.dart';
import 'bootstrap_first_bind.dart';
import 'shared_scope_assessment.dart';

/// One upload dispatch and its own root. Status-only work never enters here.
/// The stored writer and the just-published admission must agree before a
/// native unit is allocated, and again before the unit can do business.
final class BackgroundUploadAuthority {
  BackgroundUploadAuthority({
    required this.store,
    required this.prefs,
    required this.sharing,
  }) : auth = CommunityAuthService.instance;

  final CommunityStore store;
  final SharedPreferences prefs;
  final SharingStatusService sharing;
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
    Future<void> verifyCurrent() async {
      final current = await _read();
      if (current.scope != initial.scope ||
          !await initial.admission.current(store.db)) {
        throw const AuthFenceWait('scope_changed');
      }
      if (current.status != initial.status) {
        throw const AuthFreshSharingRequired();
      }
    }

    return prepareBoundWorkerUnits(
      store: store,
      dbUuid: initial.database,
      verifyCurrent: verifyCurrent,
    );
  }

  Future<
    ({
      String database,
      Object scope,
      Object status,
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
    final now = DateTime.now();
    final proof = await evidence.valid(binding, now, upload: true);
    final checked = proof?['last_success_at'];
    if (checked is! int ||
        !withinSuccessfulCheck(checked, now, communityGateFreshMaxAge)) {
      throw const AuthFreshSharingRequired();
    }
    if (!await evidence.attemptCurrent(attempt) ||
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
        authority!.generation,
        identityRevision,
        attempt.denial,
        attempt.nativeRevision,
        attempt.work,
      ),
      status: (attempt.statusGeneration, attempt.identityAtStart),
    );
  }
}
