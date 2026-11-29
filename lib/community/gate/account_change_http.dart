part of 'community_account_client.dart';

extension CommunityAccountChangeHttp on CommunityAccountClient {
  Future<AccountChangeCheck> checkAccountChange({
    required String accessToken,
    required AccountChangeRequest request,
    required Future<bool> Function() current,
    AccountChangeSessionProof? session,
    Iterable<AccountChangeObservation> observations = const [],
    int protocol = 2,
    Duration Function() Function()? startResponseAge,
  }) async {
    final local = List<AccountChangeObservation>.of(observations);
    late Duration Function() responseAge;
    final body = await _accountChangePost(
      'account-change-check',
      request.checkBody(protocol: protocol),
      accessToken,
      current,
      onReceived: () =>
          responseAge = (startResponseAge ?? accountChangeResponseAge)(),
    );
    return AccountChangeCheck.parse(
      body,
      request: request,
      protocol: protocol,
      responseAge: responseAge,
      session: session,
      observations: local,
    );
  }

  /// Only an unexpired deletion verdict can produce the protocol 1 body.
  Future<AccountChangeReceipt> finishAccountChange({
    required String accessToken,
    required AccountChangeReady confirmation,
    required Future<bool> Function() current,
  }) async {
    final body = await _accountChangePost(
      'account-change-finish',
      confirmation.confirmedBody(),
      accessToken,
      current,
      maySubmit: () => confirmation.isFresh,
    );
    return confirmation.parseCompletion(body);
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
    Future<bool> Function() current, {
    void Function()? onReceived,
    bool Function()? maySubmit,
  }) async {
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
      current: () async => await current() && (maySubmit?.call() ?? true),
      followRedirects: false,
      extraHeaders: const {'Cache-Control': 'no-cache, no-store'},
      onSubmitted: () => submitted = true,
      onResponse: (response) {
        final age = response.headers['age'];
        if (response.statusCode == 200 && (age == null || age == '0')) {
          onReceived?.call();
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
