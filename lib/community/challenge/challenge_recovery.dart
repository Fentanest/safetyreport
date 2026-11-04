/// Durable recovery sweep for stored ACK copies (M1e design v2 §5, v3 §1/§2).
///
/// A challenge can only be joined to an ACK copy that was verified against the
/// **persisted expectation** (`batch:` + `tracking:`). The sweep re-runs that
/// check for every copy that has neither `chdisp` nor `chhold`, in bounded
/// batches, and applies table A to the passing ones. Progress is durable: a
/// copy that cannot pass keeps a record (`chdisp` or `chhold`), so nothing at
/// the front of the key order can block the rest. The scan state `chsweep:state`
/// is a compare-and-set on `gen`; every writer that brings a new copy into the
/// store outside the normal ACK path must call [chsweepInvalidate] in the same
/// transaction.
library;

import 'challenge_errors.dart';
import '../update_requirement.dart' show compareAppVersions;
import '../v3/persistence.dart';
import '../v3/wire.dart' show v3HashForRequest, validateV3Ack;
import 'challenge_disposition.dart';
import 'challenge_gate.dart';
import 'challenge_join.dart';
import 'challenge_sweep_state.dart';

export 'challenge_sweep_state.dart';

const sweepBatch = 50;

class SweepResult {
  const SweepResult({
    required this.processed,
    required this.hasMore,
    this.gatedUntil,
    this.storageWait = false,
    this.superseded = false,
  });
  final int processed;
  final bool hasMore;
  final DateTime? gatedUntil;
  final bool storageWait;
  final bool superseded;
}

/// Why a copy could not be classified as passing.
enum _Verdict { pass, conflict, unknown, noExpected, undecodable }

class _Expected {
  const _Expected(this.body, this.digest);
  final Map<String, Object?> body;
  final String digest;
}

class ChallengeRecovery {
  ChallengeRecovery({
    required this.state,
    required this.join,
    required this.gate,
    required this.appVersion,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final AtomicV3State state;
  final V3ChallengeJoin join;
  final ChallengeStorageGate gate;
  final String appVersion;
  final DateTime Function() _clock;

  /// Earliest time the sweep has work. `scanning` means now, `waiting` the
  /// earliest hold, `done` nothing. A read failure raises the gate.
  Future<DateTime?> recoveryDue() async {
    final now = _clock();
    final nb = gate.activeNotBefore(now);
    if (nb != null) return nb;
    try {
      final st = SweepState.read(await state.read(chsweepKey));
      switch (st.phase) {
        case SweepPhase.done:
          return null;
        case SweepPhase.scanning:
          return now;
        case SweepPhase.waiting:
          final nowMs = now.toUtc().millisecondsSinceEpoch;
          int? min;
          for (final e in (await state.entries('chhold:')).values) {
            final h = Chhold.fromJson(e);
            if (h == null) continue;
            final due = _holdPulled(h) ? nowMs : h.nextRetryMs;
            if (min == null || due < min) min = due;
          }
          return min == null
              ? now
              : DateTime.fromMillisecondsSinceEpoch(min, isUtc: true);
      }
    } catch (error, stack) {
      rethrowSqlAuthorityFailure(error, stack);
      // The failure is handled now, not when the read began (a slow failed read
      // must still return a time strictly in the future).
      return gate.recordFailure(_clock());
    }
  }

  /// A hold is due at its `next_retry`, or at once when the app is newer than
  /// the version that parked it (an update may understand what it did not).
  bool _holdPulled(Chhold h) =>
      h.appVersion.isNotEmpty &&
      compareAppVersions(appVersion, h.appVersion) == 1;

  Future<SweepResult> sweep({Future<bool> Function()? fence}) async {
    final now = _clock();
    final nb = gate.activeNotBefore(now);
    if (nb != null) {
      return SweepResult(processed: 0, hasMore: true, gatedUntil: nb);
    }
    try {
      final st0 = SweepState.read(await state.read(chsweepKey));
      if (st0.phase == SweepPhase.done) {
        return const SweepResult(processed: 0, hasMore: false);
      }
      // Candidate copies after the cursor with no disposition/hold, plus holds
      // that came due.
      final disposed = <String>{
        for (final k in (await state.entries('chdisp:')).keys)
          k.substring('chdisp:'.length),
      };
      final holds = <String, Chhold>{};
      for (final e in (await state.entries('chhold:')).entries) {
        final h = Chhold.fromJson(e.value);
        if (h != null) holds[e.key.substring('chhold:'.length)] = h;
      }
      final keys = <String>[
        for (final prefix in const ['ack:', 'late_ack:', 'qack:'])
          ...(await state.entries(prefix)).keys,
      ]..sort();
      final nowMs = now.toUtc().millisecondsSinceEpoch;
      final candidates = <String>[];
      for (final k in keys) {
        if (disposed.contains(k)) continue;
        final h = holds[k];
        if (h != null && h.nextRetryMs > nowMs && !_holdPulled(h)) continue;
        if (st0.phase == SweepPhase.scanning &&
            k.compareTo(st0.cursor) <= 0 &&
            h == null) {
          continue;
        }
        candidates.add(k);
        if (candidates.length >= sweepBatch) break;
      }
      var processed = 0;
      var last = st0.cursor;
      for (final key in candidates) {
        if (fence != null && !await fence()) break;
        final token = gate.writeToken();
        // D124: only a candidate that actually wrote a decision (disposition, hold or closing record) counts as
        // progress. A copy that is mid-settle (ack + batch, no tracking yet) writes nothing; counting it made the
        // unit report Progress, which clears the native retry back-off.
        if (await _handleCopy(key)) {
          gate.recordWriteSuccess(token);
          processed++;
        }
        if (holds[key] == null && key.compareTo(last) > 0) last = key;
      }
      // End-of-call state, CAS on the gen that was read.
      final more = candidates.length >= sweepBatch;
      final stillHolding =
          holds.isNotEmpty || (await state.entries('chhold:')).isNotEmpty;
      final advanceToken = gate.writeToken();
      final superseded = !await _advance(st0, last, more, stillHolding);
      // Only a write that really committed lifts the gate: an empty scan or a
      // superseded CAS wrote nothing, so a disk that cannot write keeps its
      // backoff growing.
      if (!superseded) gate.recordWriteSuccess(advanceToken);
      return SweepResult(
        processed: processed,
        hasMore: more,
        superseded: superseded,
      );
    } on V3StorageWait {
      return SweepResult(
        processed: 0,
        hasMore: true,
        gatedUntil: gate.recordFailure(_clock()),
        storageWait: true,
      );
    } catch (error, stack) {
      rethrowSqlAuthorityFailure(error, stack);
      return SweepResult(
        processed: 0,
        hasMore: true,
        gatedUntil: gate.recordFailure(_clock()),
        storageWait: true,
      );
    }
  }

  Future<bool> _advance(
    SweepState read,
    String lastCursor,
    bool more,
    bool holds,
  ) {
    return v3Atomic(state, (tx) async {
      final cur = SweepState.read(await tx.read(chsweepKey));
      if (cur.gen != read.gen) return false; // someone invalidated: keep theirs
      if (more) {
        await tx.write(
          chsweepKey,
          SweepState(
            gen: cur.gen,
            phase: SweepPhase.scanning,
            cursor: lastCursor,
          ).toJson(),
        );
        return true;
      }
      // End of the key order: re-check inside this transaction.
      final undisposed = await _anyUndisposed(tx);
      final anyHold = (await tx.entries('chhold:')).isNotEmpty;
      final next = undisposed
          ? SweepState(gen: cur.gen, phase: SweepPhase.scanning, cursor: '')
          : anyHold
          ? SweepState(
              gen: cur.gen,
              phase: SweepPhase.waiting,
              cursor: lastCursor,
            )
          : SweepState(
              gen: cur.gen,
              phase: SweepPhase.done,
              cursor: lastCursor,
            );
      await tx.write(chsweepKey, next.toJson());
      return true;
    });
  }

  Future<bool> _anyUndisposed(V3State tx) async {
    final disposed = (await tx.entries('chdisp:')).keys.toSet();
    for (final prefix in const ['ack:', 'late_ack:', 'qack:']) {
      for (final k in (await tx.entries(prefix)).keys) {
        if (!disposed.contains('chdisp:$k')) {
          // A copy without tracking/batch yet is not decidable here and is
          // skipped (it will be handled by the normal settle path).
          if (k.startsWith('ack:') && await _pendingSettle(tx, k)) continue;
          if (await tx.read(chholdKey(k)) != null) continue;
          return true;
        }
      }
    }
    return false;
  }

  /// `ack:<id>` with a batch but no tracking is mid-settle: not a candidate.
  Future<bool> _pendingSettle(V3State tx, String ackKey) async {
    final id = ackKey.substring('ack:'.length);
    return await tx.read('batch:$id') != null &&
        await tx.read('tracking:$id') == null;
  }

  /// Returns true when the transaction wrote a decision.
  Future<bool> _handleCopy(String key) async {
    if (key.startsWith('qack:')) {
      return v3Atomic(state, (tx) async {
        final q = await tx.read(key);
        if (q == null) return false;
        // Reuse S3's actual-copy producer: disposition and provenance are
        // captured from these stored bytes in this same writer transaction.
        await join.recordQuarantined(tx, key.substring('qack:'.length), q);
        await tx.remove(chholdKey(key));
        return true;
      });
    }
    return v3Atomic(state, (tx) async {
      final ackMap = await tx.read(key);
      if (ackMap == null) return false;
      // A concurrent sweep may have decided this copy since the candidate list
      // was read: the stored decision is newer than our snapshot.
      if (await readChdisp(tx, key) != null) return false;
      final id = key.startsWith('ack:')
          ? key.substring('ack:'.length)
          : key.split(':')[1];
      if (key.startsWith('ack:') && await _pendingSettle(tx, key)) return false;
      if (ackMap['_v3_decode_error'] is String) {
        await writeChdisp(tx, key, const Chdisp(ChdispKind.undecodable));
        await tx.remove(chholdKey(key));
        return true;
      }
      final expected = await _expected(tx, id);
      final verdict = expected == null
          ? _Verdict.noExpected
          : _classify(ackMap, expected);
      switch (verdict) {
        case _Verdict.pass:
          await join.applyAtAckTx(
            tx,
            ack: ackMap,
            body: expected!.body,
            ackKey: key,
          );
          await tx.remove(chholdKey(key));
        case _Verdict.conflict:
          await writeChdisp(
            tx,
            key,
            const Chdisp(ChdispKind.untrusted, reason: 'ack_conflict'),
          );
          await tx.remove(chholdKey(key));
        case _Verdict.noExpected:
          await writeChdisp(tx, key, const Chdisp(ChdispKind.noExpected));
          await tx.remove(chholdKey(key));
        case _Verdict.undecodable:
          await writeChdisp(tx, key, const Chdisp(ChdispKind.undecodable));
          await tx.remove(chholdKey(key));
        case _Verdict.unknown:
          return _hold(tx, key);
      }
      return true;
    });
  }

  /// Returns true when the transaction wrote (a new hold or a closing record).
  Future<bool> _hold(V3State tx, String key) async {
    // The hold is re-read inside the transaction: the candidate list is only a
    // hint and may be older than a concurrent writer's. Every guard that made
    // the copy a candidate is applied again to what was just read.
    final current = Chhold.fromJson(await tx.read(chholdKey(key)));
    final now = _clock();
    if (current != null &&
        current.nextRetryMs > now.toUtc().millisecondsSinceEpoch &&
        !_holdPulled(current)) {
      // Another sweep already spent this try and set a later retry time.
      return false;
    }
    final tries = (current?.tries ?? 0) + 1;
    // The ACK's own deadline: a copy whose challenge window has passed is
    // closed instead of held forever.
    final ack = await tx.read(key);
    final raw = ack?['challenge'];
    final exp = raw is Map ? raw['expires_at'] : null;
    final expires = exp is String ? DateTime.tryParse(exp) : null;
    if (expires != null && !expires.isAfter(now.toUtc())) {
      await writeChdisp(tx, key, const Chdisp(ChdispKind.expiredHold));
      await tx.remove(chholdKey(key));
      return true;
    }
    if (tries >= chholdMaxTries) {
      await writeChdisp(
        tx,
        key,
        const Chdisp(ChdispKind.untrusted, reason: 'unverifiable'),
      );
      await tx.remove(chholdKey(key));
      return true;
    }
    await tx.write(
      chholdKey(key),
      Chhold(
        tries: tries,
        nextRetryMs: now
            .toUtc()
            .add(chholdBackoff(tries))
            .millisecondsSinceEpoch,
        reason: 'ack_unknown',
        appVersion: appVersion,
      ).toJson(),
    );
    return true;
  }

  /// The expectation a copy is verified against: the request body persisted
  /// before sending (`batch:<id>`) while the batch exists, otherwise the
  /// settled `tracking:<id>` record, from which the identity fields and the
  /// request digest are rebuilt. Without either there is nothing to trust.
  Future<_Expected?> _expected(V3State tx, String id) async {
    final b = await tx.read('batch:$id');
    if (b != null &&
        b['_v3_inactive'] != true &&
        b['_v3_decode_error'] == null) {
      return _Expected(b, v3HashForRequest(b));
    }
    final t = await tx.read('tracking:$id');
    final event = t?['event'];
    final digest = t?['request_digest'];
    if (t == null || event is! Map || digest is! String) return null;
    final binding = t['binding'] is Map ? t['binding'] as Map : const {};
    return _Expected(<String, Object?>{
      'request_id': t['request_id'],
      'account_id': t['account_id'],
      'dataset_key': t['dataset_key'],
      'connection_id': binding['connection_id'],
      'consent_grant_id': binding['consent_grant_id'],
      'writer_epoch': binding['writer_epoch'],
      'events': [
        {
          'event_id': id,
          'source_report_id': event['source_report_id'],
          'raw': event['raw'],
          'supplement_sha256': event['supplement_sha256'],
        },
      ],
    }, digest);
  }

  _Verdict _classify(Map<String, Object?> ack, _Expected expected) {
    try {
      validateV3Ack(ack, expected.body, expected.digest);
      return _Verdict.pass;
    } on FormatException catch (e) {
      return e.message == 'ack_unknown' ? _Verdict.unknown : _Verdict.conflict;
    } catch (error, stack) {
      rethrowSqlAuthorityFailure(error, stack);
      return _Verdict.undecodable;
    }
  }
}
