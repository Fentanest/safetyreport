part of 'official_account_reconfirmation.dart';

final class OfficialAccountChangeInquiry {
  const OfficialAccountChangeInquiry._(
    this.code,
    this.currentUsername,
    this.previousUsername,
    this.isCurrent,
  );
  final String code, currentUsername;
  final String? previousUsername;
  final bool Function() isCurrent;
}

extension OfficialAccountChangeInquiryFlow on OfficialAccountReconfirmation {
  Future<String?> previousUsernameFor(
    PendingOfficialChangeReview review,
  ) async {
    final previous = await OfficialAccountChangeDisplay.readPrevious(
      review.source.source.changeId,
    );
    if (previous == null) return null;
    final key = datasetKeyForOfficialId(previous);
    return review.source.source.observations.any(
          (item) => item.pair.datasetKey == key,
        )
        ? previous
        : null;
  }

  /// Inquiries identify the current authenticated caller. If the original
  /// range is unproven, no previous connection or personal data is sent.
  Future<OfficialAccountChangeInquiry?> inquireOfficialChange({
    PendingOfficialChangeReview? review,
    required bool Function() viewCurrent,
    required Future<KakaoLoginMethod?> Function(bool) chooseMethod,
  }) async {
    final auth = CommunityAuthService.configuredProvider;
    if (auth == null || !_isAndroid || !_standalone) {
      throw const AuthFenceWait('account_change_session_changed');
    }
    if (!viewCurrent() || OfficialAccountReconfirmation._confirming != null) {
      return null;
    }
    final done = Completer<void>();
    OfficialAccountReconfirmation._confirming = done.future;
    try {
      final username = provider.standaloneUsername;
      final epoch = provider.accountConfigEpoch;
      final credentials = StandaloneAuthService.credentialGeneration;
      final revision = auth.accountIdentityRevision;
      final official = await StandaloneAuthService.nativeCredentials();
      final login = await auth.readExistingAccountChangeLogin();
      if (official == null ||
          official.username != username ||
          login == null ||
          login.sessionId == null) {
        throw const AuthFenceWait('account_change_session_changed');
      }
      bool live() =>
          viewCurrent() &&
          _standalone &&
          provider.standaloneUsername == username &&
          provider.accountConfigEpoch == epoch &&
          StandaloneAuthService.credentialGeneration == credentials &&
          auth.accountIdentityRevision == revision &&
          identical(CommunityAuthService.configuredProvider, auth);
      await StandaloneApiService.verifyCurrentOfficialAccount(official);
      if (!live()) return null;
      final personal = await CreationScopeRecord.canonicalizeOwnerDb(
        _reader.personalDbPath ?? await LocalDbService.getDbPath(),
      );
      final shared = await CreationScopeRecord.canonicalizeOwnerDb(
        p.join(await getDatabasesPath(), communityStoreFileName),
      );
      final sharedIdentity = await DatabaseFiles.identity(File(shared));
      final direct = await _directOwner.authenticateCandidate(
        chooseMethod: chooseMethod,
        current: live,
        databaseScope: () => DatabaseFiles.identity(File(personal)),
      );
      if (direct == null) return null;
      if (direct.credential.memberId != login.member || !live()) {
        throw const AuthFenceWait('account_change_session_changed');
      }

      final dataset = datasetKeyForOfficialId(username);
      AccountChangeRequest? request;
      String? previous;
      var reason = AccountChangeInquiryReason.historyUnavailable;
      final checked = review?._candidate;
      if (checked != null) {
        try {
          final latest = await _pendingOfficialCandidate();
          if (latest != null && checked.matches(latest)) {
            request = latest.intake.source.request(
              review!.operationId,
              dataset,
            );
            previous = await previousUsernameFor(review);
            reason = request.allCurrent
                ? AccountChangeInquiryReason.sameDataset
                : AccountChangeInquiryReason.unidentified;
          }
        } on PendingAccountChangeRejected {
          reason = AccountChangeInquiryReason.conditionsChanged;
        }
      }
      if (request == null) {
        final db = await openAppDatabase(
          shared,
          readOnly: true,
          singleInstance: false,
        );
        final String original;
        try {
          final store = CommunityStore.attached(db);
          final fence = await store.meta(reconfirmationFenceKey);
          if (fence == null ||
              await store.meta(reconfirmationKey) != null ||
              await store.meta(reapprovalProgressKey) != null) {
            throw const AuthFenceWait('account_change_stale');
          }
          original = fence;
          try {
            final recorded = jsonDecode(fence);
            if (recorded is Map &&
                recorded['target_digest'] ==
                    officialChangeTargetDigest(username) &&
                recorded['remote_scopes'] is List &&
                (recorded['remote_scopes'] as List).every(
                  (row) => row is Map && row['owner'] == login.owner,
                ) &&
                await _reader.readReconfirmationMember(personal) ==
                    login.member) {
              previous = await OfficialAccountChangeDisplay.readPrevious(
                recorded['change_id'] is String
                    ? recorded['change_id'] as String
                    : null,
              );
            }
          } on FormatException {
            // Display can be unavailable while the owner still submits an
            // inquiry with no previous account or connection information.
          }
        } finally {
          await db.close();
        }
        request = AccountChangeRequest(
          operationId: newUuidV4(),
          pendingDigest: reconfirmationDigest(
            'account_change_inquiry',
            original,
          ),
          currentDataset: dataset,
          previous: const [],
        );
      }

      final code = await auth.submitOfficialChangeInquiry(
        login: login,
        request: request,
        reason: reason,
        direct: direct,
        current: () async {
          if (!live() ||
              await DatabaseFiles.identity(File(shared)) != sharedIdentity) {
            return false;
          }
          await StandaloneAuthService.checkNativeScope(official);
          return live();
        },
      );
      if (!live()) return null;
      return OfficialAccountChangeInquiry._(code, username, previous, live);
    } finally {
      OfficialAccountReconfirmation._confirming = null;
      done.complete();
    }
  }
}
