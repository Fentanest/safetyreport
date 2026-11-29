import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../campaign/control/control_v2_codec.dart' show controlV2Canonical;
import '../reconfirmation/reconfirmation_record.dart' show reconfirmationUtc;
import '../v3/normal_observation.dart' show normalContributor;

typedef AccountChangePair = ({String connectionId, String datasetKey});
typedef AccountChangeObservation = ({
  AccountChangePair pair,
  int epoch,
  String grantId,
});
typedef AccountChangeWriter = ({
  String connectionId,
  int epoch,
  String deviceLabel,
  String platform,
});

const sameAccountNoCleanupPurpose = 'same_account_no_server_cleanup_v1';

final _uuid = RegExp(
  r'^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$',
);
final _digest = RegExp(r'^[0-9a-f]{64}$');
final _fingerprint = RegExp(r'^[0-9a-f]{32}$');
final _epoch = RegExp(r'^[1-9][0-9]{0,18}$');
final _confirmation = RegExp(r'^[0-9]{10}\.[0-9a-f]{64}$');
final _inquiry = RegExp(r'^SR-[0-9A-F]{32}$');
const _platforms = {
  'windows',
  'linux',
  'macos',
  'docker',
  'android',
  'ios',
  'other',
};
const _requestFields = {
  'operation_id',
  'pending_digest',
  'current_dataset_key',
  'previous',
};
const _pairFields = {'connection_id', 'dataset_key'};

Never _invalid() =>
    throw const FormatException('account_change_response_invalid');

Map<String, Object?> _object(Object? value, Set<String> keys) {
  if (value is! Map ||
      value.length != keys.length ||
      !keys.every(value.containsKey)) {
    _invalid();
  }
  return value.cast<String, Object?>();
}

List<Object?> _array(Object? value) => value is List ? value : _invalid();

String _match(Object? value, RegExp pattern) =>
    value is String && pattern.hasMatch(value) ? value : _invalid();

DateTime _utc(Object? value) =>
    reconfirmationUtc(value) ? DateTime.parse(value as String) : _invalid();

int _writerEpoch(Object? value) =>
    int.tryParse(_match(value, _epoch)) ?? _invalid();

AccountChangePair _pair(Map<String, Object?> row) => (
  connectionId: _match(row['connection_id'], _uuid),
  datasetKey: _match(row['dataset_key'], _digest),
);

Map<String, String> _pairJson(AccountChangePair pair) => {
  'connection_id': pair.connectionId,
  'dataset_key': pair.datasetKey,
};

AccountChangeWriter _writer(Map<String, Object?> row) {
  final deviceLabel = row['device_label'];
  final platform = row['platform'];
  if (deviceLabel is! String ||
      platform is! String ||
      !_platforms.contains(platform)) {
    _invalid();
  }
  return (
    connectionId: _match(row['connection_id'], _uuid),
    epoch: _writerEpoch(row['writer_epoch']),
    deviceLabel: deviceLabel,
    platform: platform,
  );
}

bool _samePairs(Set<AccountChangePair> expected, Object? value) {
  final rows = _array(value);
  final observed = rows.map((row) => _pair(_object(row, _pairFields))).toSet();
  return rows.length == expected.length &&
      observed.length == rows.length &&
      observed.containsAll(expected);
}

enum AccountChangeInquiryReason {
  unidentified('unidentified'),
  sameDataset('same_dataset'),
  conditionsChanged('conditions_changed'),
  historyUnavailable('history_unavailable');

  const AccountChangeInquiryReason(this.wire);
  final String wire;
}

/// The operation and full set stay the same across lookup, confirmation and
/// recovery. Only byte-identical connection/dataset pairs are deduplicated.
final class AccountChangeRequest {
  AccountChangeRequest({
    required this.operationId,
    required this.pendingDigest,
    required this.currentDataset,
    required Iterable<AccountChangePair> previous,
  }) : previous = Set.unmodifiable(previous) {
    _match(operationId, _uuid);
    _match(pendingDigest, _digest);
    _match(currentDataset, _digest);
    for (final pair in this.previous) {
      _pair(_pairJson(pair));
    }
    if (this.previous.length > 5 ||
        this.previous.map((pair) => pair.connectionId).toSet().length !=
            this.previous.length) {
      _invalid();
    }
  }

  final String operationId, pendingDigest, currentDataset;
  final Set<AccountChangePair> previous;

  bool get allCurrent =>
      previous.isNotEmpty &&
      previous.every((p) => p.datasetKey == currentDataset);

  bool get allPrevious =>
      previous.isNotEmpty &&
      previous.every((p) => p.datasetKey != currentDataset);

  Map<String, Object?> _body(int protocol) => {
    'protocol': protocol,
    'operation_id': operationId,
    'pending_digest': pendingDigest,
    'current_dataset_key': currentDataset,
    'previous': previous.map(_pairJson).toList(),
  };

  Map<String, Object?> checkBody({int protocol = 2}) {
    if (previous.isEmpty || (protocol != 1 && protocol != 2)) _invalid();
    return _body(protocol);
  }

  Map<String, Object?> inquiryBody(AccountChangeInquiryReason reason) => {
    ..._body(1),
    'reason': reason.wire,
  };

  bool _matches(Map<String, Object?> row) =>
      row['operation_id'] == operationId &&
      row['pending_digest'] == pendingDigest &&
      row['current_dataset_key'] == currentDataset &&
      _samePairs(previous, row['previous']);
}

final class AccountChangeSessionProof {
  AccountChangeSessionProof({required String ownerId, required String sessionId})
    : accountFingerprint = normalContributor(_match(ownerId, _uuid)),
      sessionFingerprint = sha256
          .convert(
            utf8.encode(
              'sr-community-account-change|same-account-v1|$ownerId|${_match(sessionId, _uuid)}',
            ),
          )
          .toString();

  final String accountFingerprint, sessionFingerprint;
}

sealed class AccountChangeCheck {
  const AccountChangeCheck(this.checkedAt);
  final DateTime checkedAt;

  static AccountChangeCheck parse(
    Map<String, Object?> body, {
    required AccountChangeRequest request,
    required int protocol,
    Duration Function()? responseAge,
    AccountChangeSessionProof? session,
    Iterable<AccountChangeObservation> observations = const [],
  }) {
    if ((protocol != 1 && protocol != 2) ||
        body['protocol'] is! int ||
        body['protocol'] != protocol ||
        request.previous.isEmpty) {
      _invalid();
    }
    final checkedAt = _utc(body['checked_at']);
    final age = responseAge ?? accountChangeResponseAge();
    const common = {'protocol', 'state', 'checked_at'};
    switch (body['state']) {
      case 'unidentified':
        _object(body, common);
        return AccountChangeUnidentified._(checkedAt);
      case 'same_account_ready'
          when protocol == 2 && request.allCurrent && session != null:
        _object(body, {...common, 'expires_at', 'evidence'});
        return SameAccountReady._parse(
          body,
          request,
          session,
          observations,
          checkedAt,
          age,
        );
      case 'ready' when request.allPrevious:
        _object(body, {
          ...common,
          'expires_at',
          'confirmation_token',
          'impact',
        });
        return AccountChangeReady._parse(body, request, checkedAt, age);
      case 'already_completed' when request.allPrevious:
        _object(body, {...common, 'receipt'});
        return AccountChangeAlreadyCompleted._(
          checkedAt,
          AccountChangeReceipt._parse(
            body['receipt'],
            request,
            noLaterThan: checkedAt,
          ),
        );
      default:
        _invalid();
    }
  }
}

final class AccountChangeUnidentified extends AccountChangeCheck {
  const AccountChangeUnidentified._(super.checkedAt);
}

/// Track both elapsed times from the actual HTTP response. The wall clock
/// covers suspension when the monotonic clock stops, and a rollback expires
/// the response. These readings are independent of the server clock.
Duration Function() accountChangeResponseAge({
  DateTime Function()? wallClock,
  Duration Function()? monotonicElapsed,
}) {
  final clock = wallClock ?? DateTime.now;
  final receivedAt = clock();
  final stopwatch = Stopwatch()..start();
  final elapsed = monotonicElapsed ?? (() => stopwatch.elapsed);
  return () {
    final wallAge = clock().difference(receivedAt);
    if (wallAge.isNegative) return wallAge;
    final monotonicAge = elapsed();
    return wallAge > monotonicAge ? wallAge : monotonicAge;
  };
}

sealed class AccountChangeConfirmation extends AccountChangeCheck {
  AccountChangeConfirmation._(
    super.checkedAt,
    this.expiresAt,
    Duration Function() responseAge,
  ) : _responseAge = responseAge;

  final DateTime expiresAt;
  final Duration Function() _responseAge;

  bool get isFresh => _isUsableAt(_responseAge());

  bool _isUsableAt(Duration age) {
    final lifetime = expiresAt.difference(checkedAt);
    return lifetime > Duration.zero &&
        lifetime <= const Duration(minutes: 5) &&
        !age.isNegative &&
        age < lifetime;
  }

  /// A timestamp on the server's time axis for the local sealed receipt.
  DateTime confirmationTime() {
    final age = _responseAge();
    if (!_isUsableAt(age)) _invalid();
    return checkedAt.add(age);
  }
}

final class SameAccountReady extends AccountChangeConfirmation {
  SameAccountReady._(
    super.checkedAt,
    super.expiresAt,
    super.responseAge,
    this.bindingRevision,
    this.activeWriter,
    this.grantId,
    this.policyVersion,
    this.policyDigest,
    this.evidenceDigest,
  ) : super._();

  final String bindingRevision,
      grantId,
      policyVersion,
      policyDigest,
      evidenceDigest;
  final AccountChangeWriter activeWriter;

  static SameAccountReady _parse(
    Map<String, Object?> body,
    AccountChangeRequest request,
    AccountChangeSessionProof session,
    Iterable<AccountChangeObservation> observations,
    DateTime checkedAt,
    Duration Function() responseAge,
  ) {
    final expiresAt = _utc(body['expires_at']);
    final evidence = _object(body['evidence'], {
      ..._requestFields,
      'purpose',
      'account_fingerprint',
      'session_fingerprint',
      'binding_revision',
      'active_writer',
      'consent',
      'server_cleanup',
    });
    if (expiresAt.difference(checkedAt) != const Duration(minutes: 5) ||
        evidence['purpose'] != sameAccountNoCleanupPurpose ||
        evidence['server_cleanup'] != 'not_required' ||
        evidence['operation_id'] != request.operationId ||
        evidence['pending_digest'] != request.pendingDigest ||
        evidence['current_dataset_key'] != request.currentDataset ||
        _match(evidence['account_fingerprint'], _fingerprint) !=
            session.accountFingerprint ||
        _match(evidence['session_fingerprint'], _digest) !=
            session.sessionFingerprint) {
      _invalid();
    }
    final consent = _object(evidence['consent'], {
      'state',
      'grant_id',
      'policy_version',
      'consent_text_sha256',
    });
    final policy = consent['policy_version'];
    if (consent['state'] != 'active' ||
        policy is! String ||
        policy.trim().isEmpty) {
      _invalid();
    }
    final grantId = _match(consent['grant_id'], _uuid);
    final writerRow = _object(evidence['active_writer'], {
      ..._pairFields,
      'writer_epoch',
      'device_label',
      'platform',
    });
    final writer = _writer(writerRow);
    if (writerRow['dataset_key'] != request.currentDataset) _invalid();
    final seen = <AccountChangePair, ({int epoch, Set<String> grants})>{};
    String? last;
    for (final raw in _array(evidence['previous'])) {
      final row = _object(raw, {
        ..._pairFields,
        'status',
        'writer_epoch',
        'consent_grant_ids',
      });
      final pair = _pair(row);
      final isWriter = pair.connectionId == writer.connectionId;
      final epoch = _writerEpoch(row['writer_epoch']);
      final ids = _array(row['consent_grant_ids']);
      final grants = ids.map((id) => _match(id, _uuid)).toSet();
      if (!request.previous.contains(pair) ||
          (last != null && last.compareTo(pair.connectionId) >= 0) ||
          row['status'] != (isWriter ? 'active' : 'superseded') ||
          (isWriter && (epoch != writer.epoch || !grants.contains(grantId))) ||
          grants.isEmpty ||
          grants.length != ids.length ||
          !_strictlyOrdered(grants)) {
        _invalid();
      }
      seen[pair] = (epoch: epoch, grants: grants);
      last = pair.connectionId;
    }
    final covered = <AccountChangePair>{};
    for (final observation in observations) {
      final row = seen[observation.pair];
      if (row == null ||
          row.epoch != observation.epoch ||
          !row.grants.contains(observation.grantId)) {
        _invalid();
      }
      covered.add(observation.pair);
    }
    if (seen.length != request.previous.length ||
        covered.length != request.previous.length) {
      _invalid();
    }
    final parsed = SameAccountReady._(
      checkedAt,
      expiresAt,
      responseAge,
      _match(evidence['binding_revision'], _uuid),
      writer,
      grantId,
      policy,
      _match(consent['consent_text_sha256'], _digest),
      sha256.convert(utf8.encode(controlV2Canonical(body))).toString(),
    );
    if (!parsed.isFresh) _invalid();
    return parsed;
  }
}

bool _strictlyOrdered(Iterable<String> values) {
  String? last;
  for (final value in values) {
    if (last != null && last.compareTo(value) >= 0) return false;
    last = value;
  }
  return true;
}

final class AccountChangeReady extends AccountChangeConfirmation {
  AccountChangeReady._(
    super.checkedAt,
    super.expiresAt,
    super.responseAge,
    this._confirmationToken,
    this._request,
    this.dataset,
    this.bindingRevision,
    this.deletedReports,
    this.activeWriters,
  ) : super._();

  final String _confirmationToken;
  final AccountChangeRequest _request;
  final String dataset, bindingRevision;
  final int deletedReports;
  final List<AccountChangeWriter> activeWriters;

  bool isFor(AccountChangeRequest request) =>
      _request._matches(request.checkBody());

  Map<String, Object?> confirmedBody() {
    if (!isFresh) _invalid();
    return {
      ..._request._body(1),
      'confirmation_token': _confirmationToken,
      'confirmed': true,
    };
  }

  AccountChangeReceipt parseCompletion(Map<String, Object?> body) {
    _object(body, {'protocol', 'state', 'receipt'});
    if (body['protocol'] is! int ||
        body['protocol'] != 1 ||
        body['state'] != 'completed') {
      _invalid();
    }
    final receipt = AccountChangeReceipt._parse(body['receipt'], _request);
    if (receipt.kind != 'operation' ||
        receipt.completedAt.isBefore(checkedAt)) {
      _invalid();
    }
    return receipt;
  }

  static AccountChangeReady _parse(
    Map<String, Object?> body,
    AccountChangeRequest request,
    DateTime checkedAt,
    Duration Function() responseAge,
  ) {
    final expiresAt = _utc(body['expires_at']);
    final token = _match(body['confirmation_token'], _confirmation);
    // The authenticated confirmation embeds its expiry in whole seconds.
    final expirySeconds = int.parse(token.substring(0, 10));
    if (expiresAt !=
        DateTime.fromMillisecondsSinceEpoch(
          expirySeconds * 1000,
          isUtc: true,
        )) {
      _invalid();
    }
    final impact = _object(body['impact'], {
      'dataset_key',
      'binding_revision',
      'deleted_reports',
      'active_writers',
    });
    final dataset = _match(impact['dataset_key'], _digest);
    final count = impact['deleted_reports'];
    if (count is! int ||
        count < 0 ||
        request.previous.any((p) => p.datasetKey != dataset)) {
      _invalid();
    }
    final writers = <AccountChangeWriter>[];
    for (final raw in _array(impact['active_writers'])) {
      final row = _object(raw, {
        'connection_id',
        'writer_epoch',
        'device_label',
        'platform',
        'last_upload',
      });
      final last = _object(row['last_upload'], {'state', 'received_at'});
      if (last['state'] != 'unavailable' || last['received_at'] != null) {
        _invalid();
      }
      writers.add(_writer(row));
    }
    if (!_strictlyOrdered(writers.map((w) => w.connectionId))) _invalid();
    final parsed = AccountChangeReady._(
      checkedAt,
      expiresAt,
      responseAge,
      token,
      request,
      dataset,
      _match(impact['binding_revision'], _uuid),
      count,
      List.unmodifiable(writers),
    );
    if (!parsed.isFresh) _invalid();
    return parsed;
  }
}

final class AccountChangeAlreadyCompleted extends AccountChangeCheck {
  const AccountChangeAlreadyCompleted._(super.checkedAt, this.receipt);
  final AccountChangeReceipt receipt;
}

typedef AccountChangeDeletion = ({
  String dataset,
  String deletionId,
  DateTime at,
});

final class AccountChangeReceipt {
  AccountChangeReceipt._(
    this.kind,
    this.completedAt,
    this.deletions,
    this.digest,
    this._request,
  );

  final String kind, digest;
  final DateTime completedAt;
  final List<AccountChangeDeletion> deletions;
  final AccountChangeRequest _request;

  bool isFor(AccountChangeRequest request) =>
      _request._matches(request.checkBody());

  static AccountChangeReceipt _parse(
    Object? value,
    AccountChangeRequest request, {
    DateTime? noLaterThan,
  }) {
    final row = _object(value, {..._requestFields, 'completed_at', 'evidence'});
    if (!request.allPrevious || !request._matches(row)) _invalid();
    final completed = _utc(row['completed_at']);
    final evidence = _object(row['evidence'], {'kind', 'deletions'});
    final kind = evidence['kind'];
    if ((noLaterThan != null && completed.isAfter(noLaterThan)) ||
        (kind != 'operation' && kind != 'prior_deletion')) {
      _invalid();
    }
    final remaining = request.previous.map((p) => p.datasetKey).toSet();
    final deletions = <AccountChangeDeletion>[];
    for (final raw in _array(evidence['deletions'])) {
      final item = _object(raw, {'dataset_key', 'deletion_id', 'deleted_at'});
      final dataset = _match(item['dataset_key'], _digest);
      final at = _utc(item['deleted_at']);
      if (!remaining.remove(dataset) || at.isAfter(completed)) _invalid();
      deletions.add((
        dataset: dataset,
        deletionId: _match(item['deletion_id'], _uuid),
        at: at,
      ));
    }
    if (remaining.isNotEmpty || !deletions.any((d) => d.at == completed)) {
      _invalid();
    }
    return AccountChangeReceipt._(
      kind as String,
      completed,
      List.unmodifiable(deletions),
      sha256.convert(utf8.encode(controlV2Canonical(row))).toString(),
      request,
    );
  }
}

String parseAccountChangeInquiry(Map<String, Object?> body) {
  _object(body, {'protocol', 'inquiry_code'});
  if (body['protocol'] is! int || body['protocol'] != 1) _invalid();
  return _match(body['inquiry_code'], _inquiry);
}
