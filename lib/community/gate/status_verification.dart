import 'package:sqflite/sqflite.dart';

/// The last status decision, scoped to this shared DB. A pending generation
/// keeps historic writer evidence available without granting new sending.
const statusVerificationKey = 'sharing_status_verification_v1';

final _confirmed = RegExp(
  r'^confirmed:[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);

bool statusVerificationPending(String? value) =>
    value != null && !_confirmed.hasMatch(value);

final _pending = RegExp(
  r'^pending:[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);

bool isStatusVerificationRecord(String? value) {
  if (value == null) return false;
  if (_confirmed.hasMatch(value) || _pending.hasMatch(value)) return true;
  const prefix = 'probe-wait:';
  return value == prefix ||
      (value.startsWith(prefix) && _confirmed.hasMatch(value.substring(prefix.length)));
}

String statusProbeWait(String? observed) => 'probe-wait:${observed ?? ''}';

/// A local probe loser can close sending while leaving the probe that was
/// already running eligible to publish its actual result. A real failure
/// advances to a different generation and fences that result too.
bool statusVerificationMatches(String? observed, String? current) =>
    current == observed || current == statusProbeWait(observed);

Future<bool> hasPendingStatusVerification(DatabaseExecutor executor) async {
  final rows = await executor.query(
    'meta',
    columns: ['value'],
    where: 'key=?',
    whereArgs: [statusVerificationKey],
  );
  return rows.isNotEmpty &&
      statusVerificationPending(rows.single['value'] as String?);
}

/// The active writer and its send fence are read from the same SQL snapshot.
Future<({Map<String, Object?>? context, bool pending})> readSendContext(
  DatabaseExecutor executor,
) async {
  final row = (await executor.rawQuery(
    'SELECT c.*, m.value AS status_verification FROM (SELECT 1 AS id) seed '
    'LEFT JOIN context c ON c.id=seed.id AND c.state=? '
    'LEFT JOIN meta m ON m.key=?',
    ['active', statusVerificationKey],
  )).single;
  final context = row['id'] == null
      ? null
      : (Map<String, Object?>.of(row)..remove('status_verification'));
  return (
    context: context,
    pending: statusVerificationPending(row['status_verification'] as String?),
  );
}
