import 'dart:async';
import 'dart:isolate';

import 'package:sqflite_common/src/mixin/constant.dart'; // ignore: implementation_imports
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqflite_common_ffi/src/method_call.dart';

import 'sqflite_ffi_impl.dart';
import 'sr_raw_workers_io.dart' show srRawChanged;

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
/// the first open) is sent to it. A failure leaves the helper unobserved (its leases then need a receipt).
abstract class SrHelperSpawnObserver {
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

  // create a long-lived port for receiving messages
  var ourFirstReceivePort = ReceivePort();

  // spawn the isolate with an initial sendPort.
  var spawnedIsolate = await Isolate.spawn(_isolate, [
    ourFirstReceivePort.sendPort,
    ffiInit,
  ], debugName: 'SqfliteIsolate');

  // the isolate sends us its SendPort as its first message.
  // this lets us communicate with it. we’ll always use this port to
  // send it messages.
  var sendPort = (await ourFirstReceivePort.first) as SendPort;
  // SR patch: register the helper's control (port + terminate capability) with the helper itself
  // before any open request can reach it, for an observed-onExit termination path.
  sendPort.send({
    'srControl': [
      spawnedIsolate.controlPort,
      spawnedIsolate.terminateCapability,
    ],
    // SR patch P9: the isolate that created this helper; once it has exited and nothing is held, the
    // helper retires.
    'srCreator': Isolate.current.controlPort,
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
    } catch (_) {}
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

// --- SR patch P9: retire an idle helper whose creator is gone (see SR_PATCHES.md) -----------------------
var _srCreatorGone = false;
var _srInFlight = 0;
Timer? _srRetireTimer;

/// Leftover records (receipts, settled reservations, finished workers) keep a retiring helper this long
/// after its last request, so a reclaimer's next call or a repeated close request is still answered.
const srRetireGrace = Duration(seconds: 2);

void _srWatchCreator(SendPort creator) {
  final gone = RawReceivePort();
  gone.handler = (_) {
    gone.close();
    _srCreatorGone = true;
    _srCheckRetire();
  };
  Isolate(creator).addOnExitListener(gone.sendPort);
  srRawChanged = _srCheckRetire;
}

/// After its creator exited: with nothing held at all the helper ends now; with only finished records it
/// ends after [srRetireGrace] without requests; while it holds anything live it stays (a reclaim closes
/// that first). The exit is observed like any other (HelperExitObserver), and no request is dropped while
/// one is being handled.
void _srCheckRetire() {
  _srRetireTimer?.cancel();
  _srRetireTimer = null;
  if (!_srCreatorGone || _srInFlight > 0) return;
  final load = srHelperLoad();
  if (load == 2) return;
  void retire() {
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

  // Initialize with the FFI callback if provided
  ffiInit?.call();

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
        final creator = msg['srCreator'];
        if (creator is SendPort) _srWatchCreator(creator);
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
