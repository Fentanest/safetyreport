part of 'community_account_client.dart';

extension CommunityAccountChangeHttp on CommunityAccountClient {
  Future<AccountChangeCheck> checkAccountChange({
    required String accessToken,
    required AccountChangeRequest request,
    required Future<bool> Function() current,
    AccountChangeSessionProof? session,
    Iterable<AccountChangeObservation> observations = const [],
    int protocol = 2,
    DateTime Function()? clock,
  }) async {
    final local = List<AccountChangeObservation>.of(observations);
    final body = await _accountChangePost(
      'account-change-check',
      request.checkBody(protocol: protocol),
      accessToken,
      current,
    );
    return AccountChangeCheck.parse(
      body,
      request: request,
      protocol: protocol,
      now: (clock ?? DateTime.now)(),
      session: session,
      observations: local,
    );
  }

  /// Only an unexpired deletion verdict can produce the protocol 1 body.
  Future<AccountChangeReceipt> finishAccountChange({
    required String accessToken,
    required AccountChangeReady confirmation,
    required Future<bool> Function() current,
    DateTime Function()? clock,
  }) async {
    final now = clock ?? DateTime.now;
    final body = await _accountChangePost(
      'account-change-finish',
      confirmation.confirmedBody(now()),
      accessToken,
      () async {
        if (!await current()) return false;
        final at = now();
        return !at.isBefore(confirmation.checkedAt) &&
            at.isBefore(confirmation.expiresAt);
      },
    );
    return confirmation.parseCompletion(body, now());
  }

  Future<String> inquireAccountChange({
    required String accessToken,
    required AccountChangeRequest request,
    required AccountChangeInquiryReason reason,
    required Future<bool> Function() current,
  }) async => parseAccountChangeInquiry(
    await _accountChangePost(
      'account-change-inquiry',
      request.inquiryBody(reason),
      accessToken,
      current,
    ),
  );

  Future<Map<String, Object?>> _accountChangePost(
    String action,
    Map<String, Object?> body,
    String accessToken,
    Future<bool> Function() current,
  ) async {
    const invalid = CommunityAccountError(
      code: 'invalid_response',
      message: '서버의 확인 내용을 읽지 못했어요. 다시 시도해 주세요.',
    );
    final origin = Uri.tryParse(supabaseUrl);
    if (origin == null ||
        origin.scheme != 'https' ||
        origin.host.isEmpty ||
        origin.userInfo.isNotEmpty ||
        origin.hasQuery ||
        origin.hasFragment) {
      throw invalid;
    }
    var submitted = false;
    var fresh = false;
    final result = await _post(
      action,
      body,
      accessToken,
      current: current,
      followRedirects: false,
      extraHeaders: const {'Cache-Control': 'no-cache, no-store'},
      onSubmitted: () => submitted = true,
      onResponse: (response) {
        final age = response.headers['age'];
        if (response.statusCode == 200 && (age == null || age == '0')) {
          try {
            utf8.decode(response.bodyBytes);
            fresh = true;
          } on FormatException {
            throw invalid;
          }
        }
      },
    );
    if (!submitted || !fresh) throw invalid;
    if (!await current()) {
      throw const CommunityAccountError(
        code: 'account_change_stale',
        message: '확인할 정보가 바뀌었어요. 다시 확인해 주세요.',
      );
    }
    return result;
  }
}
