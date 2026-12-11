part of 'community_account_client.dart';

enum ReconfirmationStatusFailure { account, device, consent, unavailable }

final class ReconfirmationStatusRejected implements Exception {
  const ReconfirmationStatusRejected(this.reason, {this.confirmedDenial});
  final ReconfirmationStatusFailure reason;
  final String? confirmedDenial;
}

/// Expected binding from the protected local candidate, never from a server
/// reply or from the UI.
typedef ReconfirmationBinding = ({
  String owner,
  String dataset,
  String connection,
  String grant,
  int epoch,
  String sourceApp,
  String sourceMode,
  String policy,
  String policyHash,
});

/// Only a submitted, uncached HTTP 200 for this binding can construct this
/// result. It carries no bearer, response body or server display name.
final class ReconfirmationStatus {
  const ReconfirmationStatus._(
    this.origin,
    this.connection,
    this.digest,
    this.serverTime,
    this.receivedAt,
    this._clock,
    this._now,
    this.accountStatus,
  );

  final String origin, connection, digest;
  final DateTime serverTime, receivedAt;
  final Stopwatch _clock;

  /// Test seam only. Production readers pass `null` and the age stays on the
  /// monotonic [Stopwatch]: a wall clock that steps backwards (or forwards)
  /// must never extend or cut the lifetime of evidence that was not re-read.
  final DateTime Function()? _now;
  final CommunityAccountStatus accountStatus;

  Duration get age =>
      _now == null ? _clock.elapsed : _now().toUtc().difference(receivedAt);
}

bool reconfirmationEvidenceIsFresh({
  required Duration age,
  required DateTime expiresAt,
  required DateTime now,
}) =>
    !age.isNegative && age < communityGateFreshMaxAge && expiresAt.isAfter(now);

/// Read-control port for the confirmation flow. No account mutation surface.
final class ReconfirmationStatusReader {
  ReconfirmationStatusReader({
    required String origin,
    required String publicKey,
    http.Client? client,
    Duration timeout = const Duration(seconds: 30),
    void Function(Future<http.Response>)? onActualRequest,
    DateTime Function()? now,
  }) : _now = now,
       _client = CommunityAccountClient(
         supabaseUrl: origin,
         publishableKey: publicKey,
         client: client,
         timeout: timeout,
         onActualRequest: onActualRequest,
         statusReads: null,
       );

  final DateTime Function()? _now;
  final CommunityAccountClient _client;

  Future<ReconfirmationStatus> read({
    required String bearer,
    required ReconfirmationBinding binding,
    required Future<bool> Function() current,
  }) async {
    final origin = Uri.parse(_client.supabaseUrl);
    if (origin.scheme != 'https' ||
        origin.userInfo.isNotEmpty ||
        binding.connection.isEmpty ||
        bearer.isEmpty) {
      throw const ReconfirmationStatusRejected(
        ReconfirmationStatusFailure.unavailable,
      );
    }
    final clock = Stopwatch();
    int? code;
    String? ageHeader;
    final raw = await _client._post(
      'status',
      {'connection_id': binding.connection},
      bearer,
      onSubmitted: clock.start,
      onResponse: (response) {
        code = response.statusCode;
        ageHeader = response.headers['age'];
      },
      extraHeaders: const {'Cache-Control': 'no-cache, no-store'},
      followRedirects: false,
      current: current,
    );
    final receivedAt = (_now ?? DateTime.now)().toUtc();
    Never reject(ReconfirmationStatusFailure reason) =>
        throw ReconfirmationStatusRejected(reason);
    const unavailable = ReconfirmationStatusFailure.unavailable;
    if (!clock.isRunning ||
        code != 200 ||
        (ageHeader != null && ageHeader != '0') ||
        !await current() ||
        raw['protocol'] is! int ||
        raw['protocol'] != 1) {
      reject(unavailable);
    }
    Map map(Object? value) => value is Map ? value : reject(unavailable);
    final gate = map(raw['gate']);
    final account = map(raw['account']);
    final policy = map(raw['policy']);
    final consent = map(raw['consent']);
    if (account['fingerprint'] != normalContributor(binding.owner) ||
        gate['kakao'] != true) {
      reject(ReconfirmationStatusFailure.account);
    }
    final official = map(raw['official_account']);
    final connection = raw['connection'];
    final sameConnection =
        connection is Map &&
        official['dataset_key'] == binding.dataset &&
        (!connection.containsKey('connection_id') ||
            connection['connection_id'] == binding.connection) &&
        (!connection.containsKey('dataset_key') ||
            connection['dataset_key'] == binding.dataset) &&
        connection['writer_epoch'] == binding.epoch;
    if (sameConnection) {
      if (connection['status'] == 'superseded' ||
          connection['status'] == 'suspended') {
        throw ReconfirmationStatusRejected(
          ReconfirmationStatusFailure.device,
          confirmedDenial: connection['status'] == 'superseded'
              ? 'writer_superseded'
              : 'connection_suspended',
        );
      }
      if (map(raw['contributor'])['status'] == 'suspended') {
        throw const ReconfirmationStatusRejected(
          ReconfirmationStatusFailure.account,
          confirmedDenial: 'suspended',
        );
      }
      if (consent['state'] == 'revoked' && gate['consent'] == false) {
        throw const ReconfirmationStatusRejected(
          ReconfirmationStatusFailure.consent,
          confirmedDenial: 'consent_revoked',
        );
      }
    }
    if (consent['state'] != 'active' ||
        gate['consent'] != true ||
        consent['grant_id'] != binding.grant ||
        policy['required_version'] != binding.policy ||
        policy['consent_text_sha256'] != binding.policyHash ||
        consent['policy_version'] != binding.policy ||
        consent['consent_text_sha256'] != binding.policyHash) {
      reject(ReconfirmationStatusFailure.consent);
    }
    if (gate['can_enter'] != true ||
        map(raw['contributor'])['status'] != 'active' ||
        official['dataset_key'] != binding.dataset) {
      reject(unavailable);
    }
    if (connection is! Map ||
        (connection.containsKey('connection_id') &&
            connection['connection_id'] != binding.connection) ||
        connection['status'] != 'active' ||
        connection['bound_to_current_session'] != true ||
        (connection.containsKey('dataset_key') &&
            connection['dataset_key'] != binding.dataset) ||
        connection['writer_epoch'] is! int ||
        connection['writer_epoch'] != binding.epoch ||
        connection['source_app'] != binding.sourceApp ||
        connection['source_mode'] != binding.sourceMode) {
      reject(ReconfirmationStatusFailure.device);
    }
    final ingest = map(raw['ingest']);
    final upload = map(raw['upload_allowed']);
    final issue = map(upload['can_issue_upload_session']);
    final batch = map(upload['can_upload_batch']);
    final ownership = AccountUploadControl.parse(raw['account_upload']);
    final hidden = account['hidden_reason'];
    final consentEpoch = account['consent_epoch'];
    final eligibility = account['eligibility_revision'];
    requireV3Capability(raw);
    if (ingest['paused'] != false ||
        ownership.blocked ||
        (raw.containsKey('ownership_block_version') &&
            raw['ownership_block_version'] != 1) ||
        account['recovery_required'] != false ||
        !account.containsKey('recovery_epoch') ||
        account['recovery_epoch'] != null ||
        hidden is! List ||
        hidden.isNotEmpty ||
        consentEpoch is! int ||
        consentEpoch < 1 ||
        eligibility is! String ||
        !RegExp(r'^(0|[1-9][0-9]*)$').hasMatch(eligibility) ||
        issue['allowed'] != true ||
        issue['code'] != 'allowed' ||
        !(batch['allowed'] == true && batch['code'] == 'allowed' ||
            batch['allowed'] == false &&
                const {
                  'upload_session_required',
                  'upload_session_expired',
                }.contains(batch['code']))) {
      reject(unavailable);
    }
    final version =
        await CommunityAccountClient._appVersion() ??
        await UpdateRequirement.appVersion();
    final upgrade = UpdateRequirement.decide(raw, version ?? '');
    if (upgrade?.locked == true) {
      await UpdateRequirement.applyStatus(raw);
    }
    final notice = raw['client_notice'];
    if (upgrade?.locked == true ||
        (raw.containsKey('client_requirement') && upgrade == null) ||
        (notice is Map<String, Object?> &&
            notice['level'] == 'required' &&
            ClientNotice.valid(notice) &&
            ClientNotice.applies(notice, version))) {
      reject(unavailable);
    }
    final time = raw['server_time'];
    if (!reconfirmationUtc(time)) reject(unavailable);
    final parsed = DateTime.parse(time as String);
    final permissions = {
      'origin': origin.origin,
      'connection': binding.connection,
      'fingerprint': account['fingerprint'],
      'dataset': binding.dataset,
      'epoch': binding.epoch,
      'app': binding.sourceApp,
      'mode': binding.sourceMode,
      'grant': binding.grant,
      'policy': binding.policy,
      'policy_hash': binding.policyHash,
      'consent_epoch': consentEpoch,
      'eligibility_revision': eligibility,
      'contracts': ingest['contracts'],
      'issue': issue['code'],
      'batch': batch['code'],
      'ownership': ownership.toJson(),
    };
    return ReconfirmationStatus._(
      origin.origin,
      binding.connection,
      sha256.convert(utf8.encode(controlV2Canonical(permissions))).toString(),
      parsed,
      receivedAt,
      clock,
      _now,
      CommunityAccountStatus.parse(raw),
    );
  }
}
