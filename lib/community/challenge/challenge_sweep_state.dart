/// Durable scan state of the stored-ACK sweep (`chsweep:state`), kept apart from
/// the sweep itself so the join (which creates holds online) can reopen a
/// finished sweep without a circular import.
library;

import '../v3/persistence.dart';

const chsweepKey = 'chsweep:state';

enum SweepPhase { scanning, waiting, done }

class SweepState {
  const SweepState({required this.gen, required this.phase, required this.cursor});
  final int gen;
  final SweepPhase phase;
  final String cursor;
  Map<String, Object?> toJson() => {'gen': gen, 'phase': phase.name, 'cursor': cursor};
  static SweepState read(Map<String, Object?>? v) {
    if (v == null) {
      return const SweepState(gen: 0, phase: SweepPhase.scanning, cursor: '');
    }
    final gen = v['gen'];
    final phase = SweepPhase.values.where((p) => p.name == v['phase']);
    return SweepState(
      gen: gen is int ? gen : 0,
      phase: phase.isEmpty ? SweepPhase.scanning : phase.first,
      cursor: v['cursor'] is String ? v['cursor'] as String : '',
    );
  }
}

/// Call in the **same transaction** that stores an ACK copy outside the normal
/// settle path (import, legacy migration): the old `done` must not survive.
Future<void> chsweepInvalidate(V3State tx) async {
  final cur = SweepState.read(await tx.read(chsweepKey));
  await tx.write(
    chsweepKey,
    SweepState(gen: cur.gen + 1, phase: SweepPhase.scanning, cursor: '').toJson(),
  );
}

/// Call in the **same transaction** that creates a hold: a finished sweep
/// (`done`) would never look at it. `done` becomes `waiting` on a new `gen`;
/// any other phase is left alone (a running sweep reads holds itself), so
/// cursor and concurrent CAS of a live sweep are untouched.
Future<void> chsweepReopenForHold(V3State tx) async {
  final cur = SweepState.read(await tx.read(chsweepKey));
  if (cur.phase != SweepPhase.done) return;
  await tx.write(
    chsweepKey,
    SweepState(gen: cur.gen + 1, phase: SweepPhase.waiting, cursor: cur.cursor)
        .toJson(),
  );
}
