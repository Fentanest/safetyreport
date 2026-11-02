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
// Pure strict object decoder shared with the approved GC verifier.
import '../campaign/reconcile_gc_decode.dart';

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
  return _typedChdisp(v);
}

Chdisp? _typedChdisp(Map<String, Object?> v) {
  final kind = ChdispKind.byCode(v['kind']);
  final id = v['id'], reason = v['reason'];
  if (kind == null ||
      (id != null && id is! String) ||
      (reason != null && reason is! String)) {
    return null;
  }
  return Chdisp(kind, id: id as String?, reason: reason as String?);
}

/// Physical bytes, not a re-serialized map. Missing/oversized/malformed copies
/// cannot acquire GC authority. SQL errors intentionally propagate to the owner.
Future<({bool present, String? raw})> _storedCopy(
  SqlBacked state,
  String key,
  int limit,
) async {
  final rows = await state.executor.rawQuery(
    'SELECT CASE WHEN length(CAST(value AS BLOB))<=? THEN value END value '
    'FROM v3_client_state WHERE scope=? AND key=?',
    [limit, state.stateScope, key],
  );
  if (rows.isEmpty) return (present: false, raw: null);
  final raw = rows.single['value'];
  return (present: true, raw: raw is String ? raw : null);
}

Future<String?> _copyRaw(SqlBacked state, String key, int limit) async =>
    (await _storedCopy(state, key, limit)).raw;

String _copySha(String raw) => sha256.convert(utf8.encode(raw)).toString();

/// S3's producer records the disposition of the *stored* copy in the same
/// writer transaction. A pre-copy/legacy disposition stays unbound forever;
/// this function never backfills or replaces an existing chdisp.
Future<void> recordQuarantinedDisposition(
  V3State state,
  String id,
  Map<String, Object?>? suppliedAck,
) async {
  Future<void> record(V3State tx) async {
    final key = 'qack:$id';
    if (await tx.read(chdispKey(key)) != null) return;
    Map<String, Object?>? ack = suppliedAck;
    String? raw;
    var undecodableStored = false;
    if (tx is SqlBacked) {
      final stored = await _storedCopy(tx as SqlBacked, key, 3 * 1024 * 1024);
      raw = stored.raw;
      // The actual stored bytes override stale/null arguments. No stored copy
      // means no binding; the historical disposition still remains write-once.
      if (stored.present) ack = decodeGcObject(raw).value;
      undecodableStored = stored.present && ack == null;
    }
    final malformed =
        undecodableStored ||
        (ack != null && ack.containsKey('_v3_decode_error'));
    final d = malformed
        ? const Chdisp(ChdispKind.undecodable)
        : Chdisp(
            ChdispKind.untrusted,
            reason: ack?['challenge'] != null
                ? 'had_challenge'
                : 'no_challenge',
          );
    final row = d.toJson();
    if (raw != null &&
        ack != null &&
        !malformed &&
        tx is SqlBacked &&
        state is AtomicV3State) {
      row['qack_copy'] = {
        'schema_version': 1,
        'producer': 'quarantined_copy',
        'state_scope': (tx as SqlBacked).stateScope,
        'ack_key': key,
        'sha256': _copySha(raw),
        'bytes': utf8.encode(raw).length,
      };
    }
    await tx.write(chdispKey(key), row);
  }

  // SqlV3State backed by a Transaction reuses that executor; a Database handle
  // starts a writer transaction. Never open a second connection or nested tx.
  if (state is AtomicV3State) {
    await state.atomic(record);
  } else {
    await record(state); // an unbound record, never GC authority
  }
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

/// Additional copy-level condition for M1d D7. No proof of content resolution,
/// retention, authorization or reference release is supplied by this interface.
abstract interface class ChdispGate {
  Future<bool> qackDisposed(V3State state, String qackId);
}

class StoredChdispGate implements ChdispGate {
  const StoredChdispGate();
  @override
  Future<bool> qackDisposed(V3State state, String qackId) async {
    if (state is! AtomicV3State || state is! SqlBacked) return false;
    return state.atomic((tx) async {
      if (tx is! SqlBacked) return false;
      final backed = tx as SqlBacked;
      final key = 'qack:$qackId';
      final rawDisposition = await _copyRaw(backed, chdispKey(key), 16384);
      final disposition = decodeGcObject(rawDisposition).value;
      if (disposition == null) return false;
      final d = _typedChdisp(disposition);
      // Only the S3 producer above can issue a copy-bound qack disposition.
      if (d == null || d.kind != ChdispKind.untrusted || d.id != null) {
        return false;
      }
      final copy = gcObject(disposition['qack_copy']);
      if (copy == null ||
          copy.length != 6 ||
          copy['schema_version'] is! int ||
          copy['schema_version'] != 1 ||
          copy['producer'] != 'quarantined_copy' ||
          copy['state_scope'] != backed.stateScope ||
          copy['ack_key'] != key ||
          copy['bytes'] is! int ||
          (copy['bytes'] as int) <= 0 ||
          copy['sha256'] is! String ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(copy['sha256'] as String)) {
        return false;
      }
      final raw = await _copyRaw(backed, key, 3 * 1024 * 1024);
      final ack = decodeGcObject(raw).value;
      if (raw == null || ack == null || ack.containsKey('_v3_decode_error')) {
        return false;
      }
      if (copy['bytes'] != utf8.encode(raw).length ||
          copy['sha256'] != _copySha(raw)) {
        return false;
      }
      return d.reason ==
          (ack['challenge'] != null ? 'had_challenge' : 'no_challenge');
    });
  }
}
