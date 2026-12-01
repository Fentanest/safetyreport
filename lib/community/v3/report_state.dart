import '../ownership/admission.dart' show AccountUploadControl;
import '../upload/upload_policy.dart' show isReceiptUuid;

const v3ReportStateRoute = 'community-ingest-v3/report-state';
const _maxRevision = 9007199254740991;
final _sha256 = RegExp(r'^[0-9a-f]{64}$');

bool isReportStateHash(Object? value) =>
    value is String && _sha256.hasMatch(value);

bool isReportStateRevision(Object? value) =>
    value is int && value >= 1 && value <= _maxRevision;

const reportStateTerminal = {'published', 'not_public'};

bool validReportStateReceipt(Object? value) {
  if (value is! Map ||
      !isReceiptUuid(value['event_id']) ||
      !isReceiptUuid(value['receipt_id']) ||
      value['attested'] != true ||
      !const {
        'parse_pending',
        ...reportStateTerminal,
      }.contains(value['state']) ||
      !value.containsKey('not_public_reason') ||
      !value.containsKey('client_observation_sha256')) {
    return false;
  }
  final reason = value['not_public_reason'];
  final observation = value['client_observation_sha256'];
  final content = value['content'];
  return (reason == null ||
          reason is String && reason.isNotEmpty && reason.length <= 80) &&
      (observation == null || isReportStateHash(observation)) &&
      content is Map &&
      isReportStateHash(content['source_report_key']) &&
      isReportStateHash(content['raw_sha256']) &&
      isReportStateHash(content['supplement_sha256']) &&
      isReportStateRevision(content['content_revision']);
}

sealed class ReportStateDecision {
  const ReportStateDecision();

  static ReportStateDecision parseSingle(
    Map<String, Object?> response,
    String sourceKey,
  ) {
    final rows = response['results'];
    if (response['protocol'] is! int ||
        response['protocol'] != 3 ||
        response.keys.any(
          (k) => !const {
            'protocol',
            'results',
            'ownership_block_version',
            'account_upload',
          }.contains(k),
        ) ||
        (response.containsKey('ownership_block_version') &&
            response['ownership_block_version'] != 1) ||
        (response.containsKey('account_upload') &&
            response['account_upload'] is! Map) ||
        rows is! List ||
        rows.length != 1 ||
        rows.single is! Map ||
        rows.single['source_report_key'] != sourceKey) {
      throw const FormatException('report_state_invalid');
    }
    if (response.containsKey('account_upload')) {
      AccountUploadControl.parse(response['account_upload']);
    }
    final row = rows.single as Map;
    final receipt = row['receipt'];
    final revision = row['min_source_revision'];
    final token = row['cas_token'];
    if (row['decision'] == 'adopt_receipt' &&
        row.length == 3 &&
        validReportStateReceipt(receipt) &&
        (receipt as Map).length == 7) {
      return ReportStateAdopt(receipt.cast<String, Object?>());
    }
    if (row['decision'] == 'reissue_allowed' &&
        row.length == 4 &&
        isReportStateRevision(revision) &&
        isReportStateHash(token)) {
      return ReportStateReissue(revision as int, token as String);
    }
    if (row['decision'] == 'hold' && row.length == 2) {
      return const ReportStateHold();
    }
    throw const FormatException('report_state_invalid');
  }
}

final class ReportStateAdopt extends ReportStateDecision {
  const ReportStateAdopt(this.receipt);
  final Map<String, Object?> receipt;
}

final class ReportStateReissue extends ReportStateDecision {
  const ReportStateReissue(this.minimumRevision, this.token);
  final int minimumRevision;
  final String token;
}

final class ReportStateHold extends ReportStateDecision {
  const ReportStateHold();
}
