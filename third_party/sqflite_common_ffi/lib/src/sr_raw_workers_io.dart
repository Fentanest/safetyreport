// SR patch P7 (safetyreport, see SR_PATCHES.md): raw SQLite worker management inside the helper.
//
// Register -> protect (caller takes its native lease) -> start (this helper spawns the worker and owns its
// Isolate and onExit) -> the worker opens, works, closes its connection and reports that close here.
// The helper keeps the result even if the engine that asked is gone, so a later reclaimer can prove it.
import 'dart:async';
import 'dart:isolate';

class _SrRawWorker {
  _SrRawWorker(this.id);
  final int id;

  /// registered | running | closed | close_failed | exited | cancelled
  String state = 'registered';
  Isolate? isolate;
  final exited = Completer<void>();
}

final _workers = <int, _SrRawWorker>{};
var _lastWorkerId = 0;

/// The worker's top-level body. [entry] returns `{rows | error, closed: bool}` and must close its own
/// connection before returning (`closed: true` is the worker's own close receipt).
void _srRawWorkerMain(List<Object?> a) {
  final entry = a[0] as Map<String, Object?> Function(Object?);
  final args = a[1];
  final port = a[2] as SendPort;
  Map<String, Object?> result;
  try {
    result = entry(args);
  } catch (e) {
    result = {'error': '$e', 'closed': false};
  }
  port.send(result);
}

/// Allocates a worker id; nothing runs and nothing is opened yet.
Map<String, Object?> srRawRegister(String hostId) {
  final w = _SrRawWorker(++_lastWorkerId);
  _workers[w.id] = w;
  return {'hostId': hostId, 'workerId': w.id};
}

/// Starts a registered worker. Refused (and cancelled) when [refused] says its family is quiesced.
Future<Object?> srRawStart(
  Map args, {
  required bool Function(String path) refused,
  required Object Function() quiescedError,
}) async {
  final w = _workers[args['workerId'] as int];
  if (w == null || w.state != 'registered') throw quiescedError();
  if (refused(args['path'] as String)) {
    w.state = 'cancelled';
    throw quiescedError();
  }
  final result = ReceivePort();
  final exit = ReceivePort();
  w.state = 'running';
  w.isolate = await Isolate.spawn(
    _srRawWorkerMain,
    [args['entry'], args['args'], result.sendPort],
    onExit: exit.sendPort, // observed before the worker can open anything
  );
  unawaited(
    exit.first.then((_) {
      exit.close();
      if (w.state == 'running') w.state = 'exited';
      if (!w.exited.isCompleted) w.exited.complete();
    }),
  );
  final message = await Future.any<Object?>([
    result.first,
    w.exited.future.then((_) => null),
  ]);
  result.close();
  if (message is! Map) throw StateError('sr_raw_exited');
  if (w.state == 'running') {
    w.state = message['closed'] == true ? 'closed' : 'close_failed';
  }
  final error = message['error'];
  if (error != null) throw StateError('$error');
  return message['rows'];
}

/// For a reclaim: a registered worker that never started is cancelled (a late start is refused);
/// returns each worker's state ('unknown' = never seen here, not evidence).
Map<String, Object?> srRawSettle(Map args, String hostId) {
  final ids = (args['workerIds'] as List).cast<int>();
  final status = <String, String>{};
  for (final id in ids) {
    final w = _workers[id];
    if (w == null) {
      status['$id'] = 'unknown';
      continue;
    }
    if (w.state == 'registered') w.state = 'cancelled';
    status['$id'] = w.state;
  }
  return {'hostId': hostId, 'status': status};
}

/// Stops a running worker: kill it and wait for its observed exit (its native finalizers close the raw
/// connection). A kill without the observed exit proves nothing; the caller bounds the wait.
Future<Object?> srRawStop(Map args) async {
  final w = _workers[args['workerId'] as int];
  if (w == null) return 'unknown';
  if (w.state == 'registered') {
    w.state = 'cancelled';
    return w.state;
  }
  if (w.state == 'running') {
    w.isolate?.kill(priority: Isolate.immediate);
    await w.exited.future;
  }
  return w.state;
}

/// The live caller released its protection: the record is no longer needed.
void srRawForget(Map args) {
  final w = _workers[args['workerId'] as int];
  if (w != null && w.state != 'running' && w.state != 'registered') {
    _workers.remove(w.id);
  }
}

Map<String, Object?> srRawStats() => {
  'records': _workers.length,
  'running': _workers.values.where((w) => w.state == 'running').length,
};
