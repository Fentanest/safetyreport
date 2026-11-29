import 'package:sqflite/sqflite.dart';

/// The last status decision, scoped to this shared DB. A pending generation
/// keeps historic writer evidence available without granting new sending.
const statusVerificationKey = 'sharing_status_verification_v1';

final _confirmed = RegExp(
  r'^confirmed:[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);

bool statusVerificationPending(String? value) =>
    value != null && !_confirmed.hasMatch(value);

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
