import 'dart:async';
import 'dart:io' show Platform;
import 'dart:isolate';

import 'package:sqflite_common/src/mixin/constant.dart'; // ignore: implementation_imports
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqflite_common_ffi/src/method_call.dart';

import 'sqflite_ffi_impl.dart';
import 'sr_raw_workers_io.dart' show srRawChanged, srRawQuiesceAll;

bool _debug = false; // devWarning(true); // false;

/// Default timeout when checking that an existing isolate is alive.
const sqfliteIsolatePingDefaultTimeout = Duration(seconds: 2);

/// Interface to share the sqflite isolate send port between isolates.
///
/// Typically implemented using Flutter `IsolateNameServer` (see the
/// `sqflite_ffi` package) so that a single sqflite isolate is shared
/// by all the isolates of an application.
abstract class SqfliteFfiIsolatePortServer {
  /// Looks up a previously registered sqflite isolate send port.
  ///
  /// Returns null if no port is registered.
  SendPort? lookupPort();

  /// Registers the sqflite isolate send port.
  ///
  /// Returns true if the registration succeeded, false if a port was
  /// already registered (for example by another isolate).
  bool registerPort(SendPort sendPort);

  /// Removes the sqflite isolate send port registration.
  ///
  /// Returns true if a registration was removed.
  bool unregisterPort();
}

/// SR patch P6b: a port server that also has the helpers it registers observed by something that outlives
/// the spawning isolate. Called once for the helper [createIsolate] returns, before any request (so before
/// the first open) is sent to it. SR patch P10b: a failure (the observer refused or did not confirm) fails
/// the helper's creation — the helper is ended before anything was granted, and the open fails.
abstract class SrHelperSpawnObserver {
  /// SR patch P10c: a creation started (nothing spawned yet). [ready] completes with the request port once
  /// the helper is ready — after [srHelperSpawned] succeeded — or with the creation's error. Until then the
  /// port must not be handed out for use.
  void srHelperCreating(Future<SendPort> ready);

  /// Registers [helper] (whose request port is [requestPort]) with the observer.
  Future<void> srHelperSpawned(Isolate helper, SendPort requestPort);
}

/// Sqflite isolate.
class SqfliteIsolate {
  /// Sqflite isolate.
  SqfliteIsolate({required this.sendPort});

  /// Our send port.
  final SendPort sendPort;

  /// Checks that the isolate behind [sendPort] is alive and responding.
  ///
  /// Mainly needed when the port comes from a [SqfliteFfiIsolatePortServer]
  /// since a registration could refer to a dead isolate (for example after
  /// a hot restart).
  Future<bool> ping({
    Duration timeout = sqfliteIsolatePingDefaultTimeout,
  }) async {
    var recvPort = ReceivePort();
    try {
      var map = const FfiMethodCall(methodGetDatabasesPath).toDataMap();
      map['sendPort'] = recvPort.sendPort;
      sendPort.send(map);
      await recvPort.first.timeout(timeout);
      return true;
    } catch (_) {
      return false;
    } finally {
      recvPort.close();
    }
  }

  /// Handle a method call.
  Future<dynamic> handle(FfiMethodCall methodCall) async {
    var recvPort = ReceivePort();
    var map = methodCall.toDataMap();
    if (_debug) {
      // ignore: avoid_print
      print('send $map');
    }
    map['sendPort'] = recvPort.sendPort;

    sendPort.send(map);
    var response = await recvPort.first;
    if (_debug) {
      // ignore: avoid_print
      print('recv $response');
    }
    return responseToResultOrThrow(response);
  }
}

/// Create an isolate.
///
/// If a [portServer] is provided (typically based on Flutter
/// `IsolateNameServer`), an existing sqflite isolate is reused if one is
/// registered and alive, otherwise a new isolate is spawned and registered.
Future<SqfliteIsolate> createIsolate(
  SqfliteFfiInit? ffiInit, {
  SqfliteFfiIsolatePortServer? portServer,
}) async {
  if (portServer != null) {
    var existingIsolate = await _lookupIsolate(portServer);
    if (existingIsolate != null) {
      return existingIsolate;
    }
  }
  // SR patch P10c (Reviewer(sol) b24 재검수 50b3b8dc P2): an observing port server learns that a creation
  // started before anything is spawned, with one result for every caller: the request port once the helper
  // is ready (outside watch and evidence port confirmed), or the creation's error — whatever step failed
  // (spawn, ffiInit, creator watch, observer). It hands the port out only then.
  final observer = portServer is SrHelperSpawnObserver
      ? portServer as SrHelperSpawnObserver
      : null;
  if (observer == null) return _srSpawnHelper(ffiInit, portServer);
  final ready = Completer<SendPort>();
  observer.srHelperCreating(ready.future);
  try {
    final helper = await _srSpawnHelper(ffiInit, portServer);
    ready.complete(helper.sendPort);
    return helper;
  } catch (e, st) {
    ready.completeError(e, st);
    rethrow;
  }
}

Future<SqfliteIsolate> _srSpawnHelper(
  SqfliteFfiInit? ffiInit,
  SqfliteFfiIsolatePortServer? portServer,
) async {
  // create a long-lived port for receiving messages
  var ourFirstReceivePort = ReceivePort();
  // SR patch P10: the helper's early end (bootstrap failure) is a failure here, never a hang.
  var bootstrapExit = ReceivePort();

  final Isolate spawnedIsolate;
  final Object? first;
  try {
    // spawn the isolate with an initial sendPort.
    // SR patch P10: the creating isolate's control port (and the self-cleanup choice) are spawn arguments,
    // so the helper confirms its watch on this isolate before it hands out its request port.
    spawnedIsolate = await Isolate.spawn(
      _isolate,
      [
        ourFirstReceivePort.sendPort,
        ffiInit,
        Isolate.current.controlPort,
        srSelfCleanupOnCreatorExit,
        // P10b: an observed helper may end only once that observer accepted its evidence.
        portServer is SrHelperSpawnObserver,
      ],
      debugName: 'SqfliteIsolate',
      onExit: bootstrapExit.sendPort,
    );

    // the isolate sends us its SendPort as its first message.
    // this lets us communicate with it. we’ll always use this port to
    // send it messages.
    first = await Future.any<Object?>([
      ourFirstReceivePort.first,
      bootstrapExit.first.then((_) => null),
    ]);
  } finally {
    // P10c: closed on every path, a failed spawn included.
    ourFirstReceivePort.close();
    bootstrapExit.close();
  }
  if (first is! SendPort) throw StateError('sr_helper_bootstrap_failed');
  var sendPort = first;
  // SR patch: register the helper's control (port + terminate capability) with the helper itself
  // before any open request can reach it, for an observed-onExit termination path.
  sendPort.send({
    'srControl': [
      spawnedIsolate.controlPort,
      spawnedIsolate.terminateCapability,
    ],
  });

  if (portServer != null && !portServer.registerPort(sendPort)) {
    // Another isolate registered its port first, use it if alive.
    var existingIsolate = await _lookupIsolate(portServer);
    if (existingIsolate != null) {
      // Nobody else knows about our spawned isolate, safe to kill.
      spawnedIsolate.kill();
      return existingIsolate;
    }
    // The registered port was dead and has been unregistered, use ours.
    portServer.registerPort(sendPort);
  }
  if (portServer is SrHelperSpawnObserver) {
    try {
      await (portServer as SrHelperSpawnObserver).srHelperSpawned(
        spawnedIsolate,
        sendPort,
      );
    } catch (e) {
      // SR patch P10b (Reviewer(sol) b24-62b8e296 P2): without the outside watch confirmed nothing may be
      // granted. The helper holds nothing yet: end it and fail this creation (a later open tries again).
      portServer!.unregisterPort();
      spawnedIsolate.kill(priority: Isolate.immediate);
      throw StateError('sr_helper_observer_failed: $e');
    }
  }
  return SqfliteIsolate(sendPort: sendPort);
}

/// Returns an isolate from the port server registration, null if none or
/// no longer alive (in which case the registration is removed).
Future<SqfliteIsolate?> _lookupIsolate(
  SqfliteFfiIsolatePortServer portServer,
) async {
  var sendPort = portServer.lookupPort();
  if (sendPort != null) {
    var existingIsolate = SqfliteIsolate(sendPort: sendPort);
    if (await existingIsolate.ping()) {
      return existingIsolate;
    }
    // Dead registration (e.g. leftover from a hot restart), forget it.
    portServer.unregisterPort();
  }
  return null;
}

// --- SR patch P9/P10: the helper's life after its creating isolate ended (see SR_PATCHES.md) --------------

/// SR patch P10: whether a helper created from this isolate closes everything it holds once this isolate
/// has exited (and then hands its evidence to the app's exit observer and ends). On by default on Android
/// (one helper per FlutterEngine root); host tests of the external reclaim keep the earlier helper (P9:
/// it ends only when it holds nothing) unless they turn this on.
bool srSelfCleanupOnCreatorExit = Platform.isAndroid;

var _srSelfCleanup = false;
var _srCreatorGone = false;
var _srInFlight = 0;
Timer? _srRetireTimer;

/// P9: leftover records keep a retiring helper this long after its last request.
const srRetireGrace = Duration(seconds: 2);

/// P10: how long the bootstrap waits for the creator's ping answer before it gives up (nothing granted).
const srBootstrapWait = Duration(seconds: 5);

/// The app's exit observer (P10 evidence): set by the `srEvidencePort` request.
SendPort? _srEvidencePort;

/// P10b: this helper was created for an observer ([SrHelperSpawnObserver]); its evidence must be accepted by
/// that observer before it ends.
var _srEvidenceRequired = false;

/// Contract 1 (Astra P10): listen for the creator's exit, then confirm the listener with an immediate ping on
/// the same control channel (control messages are handled in order). Only then is the request port handed
/// out, so no resource exists before the watch is in place. False: the creator ended (or never answered)
/// during the bootstrap — nothing was ever granted, the helper ends empty.
Future<bool> _srConfirmCreatorWatch(SendPort creator) async {
  final gone = Completer<void>();
  final exitPort = RawReceivePort();
  exitPort.handler = (_) {
    exitPort.close();
    if (!gone.isCompleted) gone.complete();
    _srCreatorGone = true;
    _srOnCreatorExit();
  };
  Isolate(creator).addOnExitListener(exitPort.sendPort);
  final pong = ReceivePort();
  Isolate(
    creator,
  ).ping(pong.sendPort, response: true, priority: Isolate.immediate);
  final answer = await Future.any<Object?>([
    pong.first,
    gone.future.then((_) => 'gone'),
    Future<Object?>.delayed(srBootstrapWait, () => 'silent'),
  ]);
  pong.close();
  if (answer == true && !gone.isCompleted) return true;
  exitPort.close();
  return false;
}

void _srOnCreatorExit() {
  if (_srSelfCleanup) {
    if (srHostQuiesced) return;
    // Contract 3: the first synchronous step closes every entrance (open, reserve, SQL, cursor, raw).
    srQuiesceHost();
    unawaited(_srCleanUpAndEnd());
  } else {
    _srCheckRetire();
  }
}

/// Contracts 3-6: close everything with the same close as an external reclaim (serialized with it), settle
/// the raw workers (a running one is awaited until its own close or exit), hand the evidence to the app's
/// observer and end only once it accepted it.
Future<void> _srCleanUpAndEnd() async {
  final record = await srSelfClose();
  record['workers'] = await srRawQuiesceAll();
  while (!await _srHandOver(record)) {
    // Not accepted: keep the receipts and try again.
    await Future<void>.delayed(const Duration(seconds: 5));
  }
  Isolate.current.kill(priority: Isolate.beforeNextEvent);
}

/// Hands [record] to the app's exit observer and waits for its acceptance. Without an evidence port it is
/// true only for a helper nobody observes, or for a record with nothing in it (P10b, Reviewer(sol)
/// b24-62b8e296 P2: a helper created for an observer never assumes nothing outside relies on it).
Future<bool> _srHandOver(Map<String, Object?> record) async {
  final port = _srEvidencePort;
  if (port == null) return !_srEvidenceRequired || _srRecordEmpty(record);
  final ack = ReceivePort();
  port.send(['prepare', srHostId, record, ack.sendPort]);
  final ok = await ack.first.timeout(
    const Duration(seconds: 5),
    onTimeout: () => false,
  );
  ack.close();
  return ok == true;
}

bool _srRecordEmpty(Map<String, Object?> record) => record.values.every(
  (v) => !(v is Iterable && v.isNotEmpty) && !(v is Map && v.isNotEmpty),
);

/// P9 (self-cleanup off): after its creator exited: with nothing held at all the helper ends now; with only
/// finished records it ends after [srRetireGrace] without requests; while it holds anything live it stays.
void _srCheckRetire() {
  if (_srSelfCleanup) return;
  _srRetireTimer?.cancel();
  _srRetireTimer = null;
  if (!_srCreatorGone || _srInFlight > 0) return;
  final load = srHelperLoad();
  if (load == 2) return;
  // The worker close results, reservation states and closed handles are the only receipts of what this
  // helper ran: they go to the exit observer (accepted) before the helper ends (Reviewer(sol) c781de7c P2;
  // the helper's own exit is never evidence for a raw worker).
  Future<void> retire() async {
    if (_srInFlight != 0 || srHelperLoad() == 2) return;
    if (!await _srHandOver(srEvidenceSnapshot())) {
      // Not accepted: keep the receipts, try again later.
      _srRetireTimer = Timer(srRetireGrace, _srCheckRetire);
      return;
    }
    if (_srInFlight == 0 && srHelperLoad() != 2) {
      Isolate.current.kill(priority: Isolate.beforeNextEvent);
    }
  }

  if (load == 0) {
    retire();
  } else {
    _srRetireTimer = Timer(srRetireGrace, retire);
  }
}

/// The isolate
Future _isolate(List<dynamic> args) async {
  // open our receive port. this is like turning on
  // our cellphone.
  var ourReceivePort = ReceivePort();

  final sendPort = args[0] as SendPort;
  final ffiInit = (args[1] as SqfliteFfiInit?);
  final creator = args.length > 2 ? args[2] as SendPort? : null;
  _srSelfCleanup = args.length > 3 && args[3] == true;
  _srEvidenceRequired = args.length > 4 && args[4] == true;

  // Initialize with the FFI callback if provided
  ffiInit?.call();

  srRawChanged = _srCheckRetire;
  if (creator != null && !await _srConfirmCreatorWatch(creator)) {
    ourReceivePort.close();
    return; // nothing was granted: end empty (the creator sees the bootstrap fail)
  }

  // tell whoever created us what port they can reach us on
  // (like giving them our phone number)
  sendPort.send(ourReceivePort.sendPort);

  // listen for text messages that are sent to us,
  // and respond to them with this algorithm
  await for (var msg in ourReceivePort) {
    // devPrint('msg: $msg');
    // Handle message asynchronously
    unawaited(() async {
      if (msg is Map && msg.containsKey('srControl')) {
        srControl = (msg['srControl'] as List).cast<Object?>();
        return;
      }
      if (msg is Map && msg['srEvidencePort'] is SendPort) {
        _srEvidencePort = msg['srEvidencePort'] as SendPort;
        final reply = msg['reply'];
        if (reply is SendPort) reply.send(true);
        return;
      }
      if (msg is Map) {
        var sendPort = msg['sendPort'];

        if (sendPort is SendPort) {
          void sendResponse(FfiMethodResponse response) {
            sendPort.send(response.toDataMap());
          }

          var methodCall = FfiMethodCall.fromDataMap(msg);

          if (methodCall != null) {
            _srInFlight++;
            try {
              var result = await methodCall.handleImpl();
              sendResponse(FfiMethodResponse(result: result));
            } catch (e, st) {
              sendResponse(FfiMethodResponse.fromException(e, st));
            } finally {
              _srInFlight--;
              _srCheckRetire();
            }
          }
        }
      }
    }());
  }
}
