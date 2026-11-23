// Shared by the Android harness and host tests; no platform side effects here.
class GateKillSpec {
  GateKillSpec(this.point, this.pathPart, this.nth);
  final String point;
  final String pathPart;
  final int nth;

  static GateKillSpec parse(String phase) {
    final match = RegExp(
      r'^kill:([A-Za-z0-9_.-]+):([A-Za-z0-9_./-]+):([1-9][0-9]*)$',
    ).firstMatch(phase);
    if (match == null) throw StateError('invalid kill phase: $phase');
    return GateKillSpec(match[1]!, match[2]!, int.parse(match[3]!));
  }
}

/// Returning or throwing before the checkpoint is never a successful kill test.
Future<void> requireGateInterruption(Future<void> Function() restore) async {
  await restore();
  throw StateError('NOKILL: restore finished without process death');
}

/// This must pass before verify opens the live DB and runs product recovery.
void requireGateKillEvidence({
  required Map request,
  required Map state,
  required Map marker,
  required int verifyPid,
}) {
  final evidence = request['killEvidence'];
  if (evidence is! Map ||
      evidence['observed_dead'] != true ||
      evidence['status'] != 'killed') {
    throw StateError('verify requires host-confirmed process death');
  }
  final killRequest = evidence['request'];
  final event = evidence['event'];
  final savedMarker = evidence['marker'];
  if (killRequest is! Map || event is! Map || savedMarker is! Map) {
    throw StateError('missing kill receipt fields');
  }
  final spec = GateKillSpec.parse(killRequest['phase'] as String);
  final run = killRequest['run'];
  final killedPid = marker['pid'];
  if (state['verifiedRun'] == run) {
    throw StateError(
      'kill run already verified; restored receipts cannot be reused',
    );
  }
  if (run is! String ||
      run.isEmpty ||
      run == request['run'] ||
      killedPid is! int ||
      killedPid == verifyPid ||
      state['run'] != run ||
      state['phase'] != killRequest['phase'] ||
      state['pid'] != killedPid ||
      marker['run'] != run ||
      marker['phase'] != killRequest['phase'] ||
      marker['point'] != spec.point ||
      marker['nth'] != spec.nth ||
      marker['path'] is! String ||
      !(marker['path'] as String).contains(spec.pathPart) ||
      event['event'] != 'kill-reached' ||
      event['run'] != run ||
      event['phase'] != killRequest['phase'] ||
      event['pid'] != killedPid) {
    throw StateError(
      'kill evidence does not match the interrupted run/checkpoint/PID',
    );
  }
  bool sameMarker(Object? value) =>
      value is Map &&
      value.length == marker.length &&
      marker.keys.every((key) => value[key] == marker[key]);
  if (!sameMarker(savedMarker) || !sameMarker(event['marker'])) {
    throw StateError('stale or mismatched checkpoint marker');
  }
}

/// Stable public-file intent survives missing/evicted logcat publication lines.
String gatePublicBackupFilename(String run) {
  if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(run)) {
    throw StateError('invalid run nonce');
  }
  return 'backup_data_gate_$run.db';
}
