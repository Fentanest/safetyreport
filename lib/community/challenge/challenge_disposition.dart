/// Local disposition records for stored ACK copies (M1e design v1 §B.3/v2 §1).
///
/// `chdisp:<ackKey>` says what happened to the challenge in one stored ACK copy.
/// It is a **record**, not a delivery success: it never means the server got
/// anything. `chhold:<ackKey>` is a bounded retry state for copies that could
/// not be verified yet. `chfault:<challengeId>` keeps the digest of a
/// conflicting second challenge (no payload).
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../v3/persistence.dart';

/// Closed set; everything stored under `chdisp:` uses one of these.
enum ChdispKind {
  none('none'),
  bad('bad'),
  same('same'),
  conflict('conflict'),
  fence('fence'),
  expired('expired'),
  queued('queued'),
  noExpected('no_expected'),
  untrusted('untrusted'),
  undecodable('undecodable'),
  expiredHold('expired_hold');

  const ChdispKind(this.code);
  final String code;

  static ChdispKind? byCode(Object? code) {
    for (final k in values) {
      if (k.code == code) return k;
    }
    return null;
  }
}

class Chdisp {
  const Chdisp(this.kind, {this.id, this.reason});
  final ChdispKind kind;
  final String? id, reason;
  Map<String, Object?> toJson() => {
    'kind': kind.code,
    if (id != null) 'id': id,
    if (reason != null) 'reason': reason,
  };
}

String chdispKey(String ackKey) => 'chdisp:$ackKey';
String chholdKey(String ackKey) => 'chhold:$ackKey';
String chfaultKey(String challengeId) => 'chfault:$challengeId';

/// `ack:<id>` / `late_ack:<id>:<hash>` / `qack:<id>`.
bool isAckCopyKey(String key) =>
    key.startsWith('ack:') ||
    key.startsWith('late_ack:') ||
    key.startsWith('qack:');

/// Write-once: an existing disposition is never replaced by a later one.
/// Returns true when this call wrote the record.
Future<bool> writeChdisp(V3State s, String ackKey, Chdisp d) async {
  final key = chdispKey(ackKey);
  if (await s.read(key) != null) return false;
  await s.write(key, d.toJson());
  return true;
}

Future<Chdisp?> readChdisp(V3State s, String ackKey) async {
  final v = await s.read(chdispKey(ackKey));
  if (v == null) return null;
  final kind = ChdispKind.byCode(v['kind']);
  if (kind == null) return null;
  return Chdisp(
    kind,
    id: v['id'] as String?,
    reason: v['reason'] as String?,
  );
}

class Chhold {
  const Chhold({
    required this.tries,
    required this.nextRetryMs,
    required this.reason,
    required this.appVersion,
  });
  final int tries, nextRetryMs;
  final String reason, appVersion;
  Map<String, Object?> toJson() => {
    'tries': tries,
    'next_retry_ms': nextRetryMs,
    'reason': reason,
    'app_ver': appVersion,
  };
  static Chhold? fromJson(Map<String, Object?>? v) {
    if (v == null) return null;
    final tries = v['tries'], next = v['next_retry_ms'];
    if (tries is! int || next is! int) return null;
    return Chhold(
      tries: tries,
      nextRetryMs: next,
      reason: '${v['reason']}',
      appVersion: '${v['app_ver']}',
    );
  }
}

/// Backoff of an unverifiable copy: `min(15m * 2^tries, 24h)`.
Duration chholdBackoff(int tries) {
  final minutes = 15 * (1 << (tries > 7 ? 7 : tries));
  final d = Duration(minutes: minutes);
  return d > const Duration(hours: 24) ? const Duration(hours: 24) : d;
}

/// Max tries before a copy is called unverifiable.
const chholdMaxTries = 5;

/// Digest of a conflicting challenge body for `chfault:` (no payload kept).
String challengeDigest(Object? challenge) =>
    sha256.convert(utf8.encode(jsonEncode(challenge))).toString();

/// Read-side gate for M1d GC (design I-E11/I-E19). `chdisp` alone never allows
/// deleting a `qack`; it is an **additional** necessary condition that M1d's
/// own evidence conditions still have to satisfy. M1d binds this interface in
/// its `reconcile_gc.dart` when the two branches merge.
abstract interface class ChdispGate {
  /// True only when [qackId] has a disposition that allows M1d to consider the
  /// copy (kind present and not `undecodable`).
  Future<bool> qackDisposed(V3State state, String qackId);
}

class StoredChdispGate implements ChdispGate {
  const StoredChdispGate();
  @override
  Future<bool> qackDisposed(V3State state, String qackId) async {
    final d = await readChdisp(state, 'qack:$qackId');
    return d != null && d.kind != ChdispKind.undecodable;
  }
}
