import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';
import 'package:ffi/ffi.dart';
import 'darwin_worker_names_host.dart'
    if (dart.library.ui) 'darwin_worker_names_flutter.dart';

/// Independent observer, not owned by the engine's root. Only actual creator
/// and worker exit events authorize native close receipts. No TTL collection.
final class DarwinFileWorkerObserver {
  static Future<SendPort>? _starting;
  static Future<SendPort> _port(String? library) async {
    final existing = lookupWorkerObserver();
    if (existing != null) return existing;
    return _starting ??= _start(library).whenComplete(() => _starting = null);
  }

  static Future<SendPort> _start(String? library) async {
    final ready = ReceivePort(), failed = ReceivePort();
    try {
      await Isolate.spawn(
        _observe,
        [ready.sendPort, library],
        onExit: failed.sendPort,
        onError: failed.sendPort,
        errorsAreFatal: true,
      );
      final result = await Future.any<Object?>([ready.first, failed.first]);
      if (result is! SendPort) {
        throw StateError('file_observer_start_failed:$result');
      }
      final port = result;
      if (publishWorkerObserver(port)) return port;
      port.send({'op': 'stop'});
      final winner = lookupWorkerObserver();
      if (winner == null) throw StateError('file_observer_missing');
      return winner;
    } finally {
      ready.close();
      failed.close();
    }
  }

  static Future<Object?> request(
    String op,
    Map<String, Object?> args, {
    String? library,
  }) async {
    final reply = ReceivePort();
    try {
      (await _port(library)).send({'op': op, ...args, 'reply': reply.sendPort});
      final result = await reply.first;
      if (result is Map && result['error'] != null) {
        throw StateError('file_observer:${result['error']}');
      }
      return result;
    } finally {
      reply.close();
    }
  }

  static Future<void> watchOwner(int owner, {String? library}) async {
    await request('owner', {
      'owner': owner,
      'control': Isolate.current.controlPort,
    }, library: library);
  }

  static Future<int> registerWorker(int owner, {String? library}) async =>
      (await request('register', {'owner': owner}, library: library))! as int;
  static Future<void> watchWorker(
    int worker,
    Isolate isolate, {
    String? library,
  }) async {
    await request('watch', {
      'worker': worker,
      'control': isolate.controlPort,
    }, library: library);
  }

  static Future<void> bind(int worker, SendPort port, {String? library}) async {
    await request('bind', {'worker': worker, 'port': port}, library: library);
  }

  static Future<void> closed(int worker, {String? library}) async {
    await request('closed', {'worker': worker}, library: library);
  }

  static Future<void> spawnFailed(int worker, {String? library}) async {
    await request('spawnFailed', {'worker': worker}, library: library);
  }
}

final class _WorkerWatch {
  _WorkerWatch(this.owner);
  final int owner;
  SendPort? port;
  bool watched = false, exited = false;
  int? receipt;
  final waiters = <SendPort>[];
}

void _observe(List<Object?> args) {
  final lib = args[1] == null
      ? DynamicLibrary.process()
      : DynamicLibrary.open(args[1]! as String);
  final nativeRegister = lib
      .lookupFunction<
        Int32 Function(Uint64, Pointer<Uint64>),
        int Function(int, Pointer<Uint64>)
      >('sr_io_worker_register');
  final reap = lib.lookupFunction<Int32 Function(Uint64), int Function(int)>(
    'sr_io_worker_reap',
  );
  final creatorExit = lib
      .lookupFunction<Int32 Function(Uint64), int Function(int)>(
        'sr_owner_creator_exit',
      );
  final messages = ReceivePort();
  final owners = <int, bool>{};
  final confirmations = <int, Future<void>>{};
  final confirmed = <int>{};
  final workers = <int, _WorkerWatch>{};
  void receipt(int id, _WorkerWatch w) {
    final error = reap(id);
    // EBUSY retains all descriptors and tickets; actual exit can race the last
    // native pin finishing. A retry waits; it never fabricates a close proof.
    if (error == 16) {
      Timer(const Duration(milliseconds: 10), () => receipt(id, w));
      return;
    }
    w.receipt = error;
    for (final reply in w.waiters) {
      reply.send(error == 0 ? true : {'error': error});
    }
    w.waiters.clear();
  }

  messages.listen((dynamic message) async {
    if (message is List) {
      if (message[0] == 'creator') {
        final owner = message[1] as int;
        owners[owner] = true;
        creatorExit(owner); // EBUSY means file receipts still pending.
        for (final w in workers.values.where((w) => w.owner == owner)) {
          w.port?.send([null, 'quiesce', const []]);
        }
      } else if (message[0] == 'worker') {
        final id = message[1] as int, w = workers[id];
        if (w != null) {
          w.exited = true;
          receipt(id, w);
        }
      }
      return;
    }
    final m = (message as Map).cast<String, Object?>();
    final reply = m['reply'] as SendPort?;
    try {
      switch (m['op']) {
        case 'shutdownIfIdle':
          if (owners.values.any((exited) => !exited) ||
              workers.values.any((w) => w.receipt != 0)) {
            throw StateError('file_observer_still_referenced');
          }
          reply?.send(true);
          messages.close();
          return;
        case 'stop':
          messages.close();
          return;
        case 'owner':
          final owner = m['owner']! as int;
          final confirming = confirmations.putIfAbsent(owner, () async {
            owners[owner] = false;
            final isolate = Isolate(m['control']! as SendPort);
            isolate.addOnExitListener(
              messages.sendPort,
              response: ['creator', owner],
            );
            final ping = ReceivePort();
            try {
              isolate.ping(
                ping.sendPort,
                response: true,
                priority: Isolate.immediate,
              );
              await ping.first.timeout(const Duration(seconds: 2));
              if (owners[owner] != false) {
                throw StateError('file_creator_exited');
              }
              confirmed.add(owner);
            } finally {
              ping.close();
            }
          });
          await confirming;
          reply?.send(true);
        case 'register':
          final owner = m['owner']! as int;
          if (owners[owner] != false || !confirmed.contains(owner)) {
            throw StateError('file_creator_not_watched');
          }
          final out = calloc<Uint64>();
          try {
            final error = nativeRegister(owner, out);
            if (error != 0) throw StateError('file_worker_registration:$error');
            workers[out.value] = _WorkerWatch(owner);
            reply?.send(out.value);
          } finally {
            calloc.free(out);
          }
        case 'watch':
          final id = m['worker']! as int, w = workers[id];
          if (w == null || w.watched) throw StateError('file_worker_watch');
          Isolate(
            m['control']! as SendPort,
          ).addOnExitListener(messages.sendPort, response: ['worker', id]);
          w.watched = true;
          reply?.send(true);
        case 'bind':
          final w = workers[m['worker']];
          if (w == null || !w.watched) {
            throw StateError('file_worker_not_watched');
          }
          w.port = m['port']! as SendPort;
          if (owners[w.owner] == true) {
            w.port!.send([null, 'quiesce', const []]);
          }
          reply?.send(true);
        case 'closed':
          final w = workers[m['worker']];
          if (w == null) throw StateError('file_worker_unknown');
          if (w.receipt != null) {
            reply?.send(w.receipt == 0 ? true : {'error': w.receipt});
          } else if (reply != null) {
            w.waiters.add(reply);
          }
        case 'spawnFailed':
          final id = m['worker']! as int, w = workers[id];
          // No isolate was created; no root/open could have run.
          if (w == null || w.watched) {
            throw StateError('file_worker_spawn_state');
          }
          w.exited = true;
          receipt(id, w);
          reply?.send(w.receipt == 0 ? true : {'error': w.receipt});
        default:
          throw StateError('file_observer_method');
      }
    } catch (e) {
      reply?.send({'error': '$e'});
    }
  });
  (args[0]! as SendPort).send(messages.sendPort);
}
