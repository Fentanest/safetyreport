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

  /// A stop accepted before the isolate exists (spawn still pending): applied as soon as it exists
  /// (Reviewer(sol) b22-4040ed2d P2).
  bool stopRequested = false;

  /// The worker reported that it could not close its connection (kept for diagnostics; its observed exit
  /// still becomes 'exited').
  bool closeFailed = false;
}

/// The worker's observed exit is its termination proof, also after a failed close report: its native
/// finalizers closed whatever it still had open (Reviewer(sol) b22-4040ed2d P2).
void _srObservedExit(_SrRawWorker w) {
  if (w.state == 'running' || w.state == 'close_failed') w.state = 'exited';
  if (!w.exited.isCompleted) w.exited.complete();
  srRawChanged?.call();
}

/// SR patch P9: called when a worker's exit is observed (the helper may now be idle).
void Function()? srRawChanged;

/// SR patch P9: 2 = an active worker (registered, running or close-failed), 1 = only finished records,
/// 0 = none.
int srRawLoad() {
  if (_workers.values.any(
    (w) =>
        w.state == 'registered' ||
        w.state == 'running' ||
        w.state == 'close_failed',
  )) {
    return 2;
  }
  return _workers.isEmpty ? 0 : 1;
}

final _workers = <int, _SrRawWorker>{};
var _lastWorkerId = 0;

/// The worker's top-level body. It first asks the helper for a go: a stop accepted before then (also while
/// the spawn was pending) is answered with cancel, and the worker ends without opening anything. [entry]
/// returns `{rows | error, closed: bool}` and must close its own connection before returning (`closed: true`
/// is the worker's own close receipt). [entry] is synchronous, so the worker handles no event until it
/// returned — a stop waits for that (never interrupting an open or a statement midway).
Future<void> _srRawWorkerMain(List<Object?> a) async {
  final entry = a[0] as Map<String, Object?> Function(Object?);
  final args = a[1];
  final port = a[2] as SendPort;
  final gate = ReceivePort();
  port.send(gate.sendPort);
  final go = await gate.first;
  gate.close();
  if (go != true) {
    port.send(const {'cancelled': true});
    return;
  }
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
  final inbox = StreamIterator<Object?>(result);
  final exit = ReceivePort();
  w.state = 'running';
  try {
    w.isolate = await Isolate.spawn(
      _srRawWorkerMain,
      [args['entry'], args['args'], result.sendPort],
      onExit: exit.sendPort, // observed before the worker can open anything
    );
  } catch (_) {
    // Never existed, opened nothing: cancelled (a pending stop is answered).
    await inbox.cancel();
    exit.close();
    w.state = 'cancelled';
    if (!w.exited.isCompleted) w.exited.complete();
    rethrow;
  }
  unawaited(
    exit.first.then((_) {
      exit.close();
      _srObservedExit(w);
    }),
  );
  Future<Object?> next() => Future.any<Object?>([
    inbox.moveNext().then((more) => more ? inbox.current : null),
    w.exited.future.then((_) => null),
  ]);
  // The gate: a stop that arrived while the spawn was pending (or before this point) cancels the worker
  // before it opens anything (Reviewer(sol) b22-4040ed2d P2); its observed exit then ends the stop.
  final gate = await next();
  if (gate is SendPort) gate.send(!w.stopRequested);
  final message = gate is SendPort ? await next() : null;
  await inbox.cancel();
  if (message is! Map || message['cancelled'] == true) {
    throw StateError('sr_raw_exited');
  }
  if (w.state == 'running') {
    if (message['closed'] == true) {
      w.state = 'closed';
    } else {
      w.closeFailed = true;
      w.state =
          'close_failed'; // until its observed exit turns it into 'exited'
    }
  }
  // A worker that could not close its connection has not proven anything yet: answer (error or rows) only
  // once its exit is observed, so the caller keeps its protection until the file is really closed
  // (Reviewer(sol) b22-4040ed2d "재검수 4032dd72" P1). No timeout: a worker that stays alive stays protected.
  if (message['closed'] != true) await w.exited.future;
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

/// Stops a running (or close-failed) worker and waits for its observed exit. Before the worker's gate the
/// worker is cancelled without opening anything; afterwards the stop takes effect when its synchronous
/// work is over (its own close done). A kill request without the observed exit proves nothing; the caller
/// bounds the wait.
Future<Object?> srRawStop(Map args) async {
  final w = _workers[args['workerId'] as int];
  if (w == null) return 'unknown';
  if (w.state == 'registered') {
    w.state = 'cancelled';
    return w.state;
  }
  if (w.state == 'running' || w.state == 'close_failed') {
    // Kept for the gate (spawn pending or not yet answered): the worker is cancelled before it opens.
    w.stopRequested = true;
    // Never mid-SQL: an immediate kill can land between an FFI open/prepare and the attachment of its
    // native finalizer, which then never closes the file (observed: fds left after the exit). The kill takes
    // effect at the worker's next event — after its synchronous entry closed its own connection, or while it
    // waits for the gate.
    w.isolate?.kill(priority: Isolate.beforeNextEvent);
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

/// SR patch P10: the helper is closing: a registered worker is cancelled, one not yet past its gate is
/// cancelled at the gate, a running or close-failed one is awaited until its own close or its observed exit
/// (never killed). Returns each worker's final state for the exit observer.
Future<Map<String, String>> srRawQuiesceAll() async {
  for (final w in _workers.values) {
    if (w.state == 'registered') {
      w.state = 'cancelled';
      if (!w.exited.isCompleted) w.exited.complete();
    } else if (w.state == 'running' || w.state == 'close_failed') {
      w.stopRequested = true; // still before its gate: cancelled there
    }
  }
  for (final w in _workers.values.toList()) {
    if (w.state == 'running' || w.state == 'close_failed') {
      await w.exited.future;
    }
  }
  return {for (final w in _workers.values) '${w.id}': w.state};
}

/// SR patch P9/P10: each worker's state (for the exit observer's evidence).
Map<String, String> srRawStates() => {
  for (final w in _workers.values) '${w.id}': w.state,
};
