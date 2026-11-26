# SR patches over upstream sqflite_common_ffi 2.4.3

Every change against the unmodified copy (the first commit of this directory). Behaviour for existing callers is
unchanged except **P1** (close finalizes open cursors first) and the extra `srHost` key in the open reply.

| ID | File | Change | Why (Astra `astra-orphandb.md` 4.3 / 구현 방식 결정) |
|---|---|---|---|
| P1 | `lib/src/sqflite_ffi_impl.dart` `SqfliteFfiDatabase.close()` | Close every `_cursors` statement before `_ffiDb.close()`; idempotent (`_srClosed`). | `sqlite3_close_v2` defers the physical close while statements live — the file stayed open after a close ACK. Normal close, AppExit and reclaim share it. |
| P2 | same, `handleOpenDatabase` | Reply `{id, srHost}`; count opens in flight; refuse opens of a quiesced family (`sr_quiesced`); never return a closed single-instance handle. | The app tags each native lease with (helper host id, db id); late opens after a reclaim must not create untracked handles. |
| P3 | same, `_wrapSqlHandler` | Refuse SQL on a quiesced or closed handle (`sr_quiesced`). | No new or late SQL on a handle being reclaimed. |
| P4 | same, new method `srQuiesceClose {operationId, family, ids}` (global handler) | Quiesce the family; for each target (listed ids + every other handle of that family in this helper) wait for its running statement (`_handlerLock`), close it (P1; queued SQL behind an abandoned transaction is cancelled, not run); store and return a receipt per operation id: `{operationId, hostId, family, status: {id: closed / closed_before / unknown}, closedIds, pendingOpens}`. A repeat returns the stored receipt. | Close evidence is the owning helper's receipt; a lost reply is answered again by the same operation id; "not found" is never evidence (`unknown`). |
| P5 | same, new methods `srHost`, `srControl` | Return this helper's random host id; return the control port + terminate capability registered at spawn. | Host identity for receipts; base for an observed-onExit termination path (not used by automatic reclaim in B2-1). |
| P6 | `lib/src/isolate_io.dart` `createIsolate` / `_isolate` | Right after spawn, send `{srControl: [controlPort, terminateCapability]}` to the helper before any request; the helper stores it. | Control capability registered before the first DB open (Astra 구현 방식 결정 2). |
| P2b | `lib/src/sr_canonical_io.dart` (+ `_web`), `_srInFamily` in `sqflite_ffi_impl.dart` | Compare a path with a quiesced family on the real files (symlinks resolved; a not-yet-existing file by its resolved directory). | Reviewer(sol) b21-c97b3db0 P2: a handle or late open through a path alias of the same files must not escape the quiesce. |
| P6b | `lib/src/isolate_io.dart` `SrHelperSpawnObserver`, end of `createIsolate` | If the port server also implements `SrHelperSpawnObserver`, await its `srHelperSpawned(isolate, requestPort)` before returning the new helper (so before the first open). Errors leave the helper unobserved (superseded by P10b: an error now fails the creation). | Astra 구현 방식 결정 2 / Reviewer(sol) b21-c97b3db0 P2: register the helper with an exit observer that outlives the spawning root, before any open. |
| P7 | `lib/src/sr_raw_workers_io.dart` (+ `_web.dart` stub), dispatch in `sqflite_ffi_impl.dart` | Raw SQLite worker manager: `srRawRegister` (id only, nothing runs), `srRawStart` (refused for a quiesced family or a non-registered id; the helper spawns the worker with its own onExit listener first and waits for the worker's own close report), `srRawSettle` (registered → cancelled, so a late start is refused; returns registered/running/closed/close_failed/exited/cancelled/unknown), `srRawStop` (kill + wait for the observed exit), `srRawForget`, `srRawStats`. | B2-2: PlateGroupSql's raw worker survives its engine; its close result must stay where a later engine can read it (Astra 구현 방식 결정 3). |
| P7a | `lib/src/sr_raw_workers_io.dart` (B2-2 fix round 1) | The worker asks the helper for a go before it runs its entry; a stop accepted before that (also while the spawn is pending) is answered with cancel, and the worker ends without opening anything. `srRawStop` no longer kills with immediate priority: the kill takes effect at the worker's next event, i.e. after its synchronous entry closed its own connection (or while it waits for the go). An observed exit after a `close_failed` report becomes `exited`. A spawn that throws marks the worker `cancelled`. | Reviewer(sol) b22-4040ed2d P2 x2. An immediate kill can land between an FFI open/prepare and its native finalizer attach; the file then stays open after the exit (evidence `.team/evidence/opus-dbunavail/b22r3/immediate-kill-leak.log`), so "kill + observed onExit" is not proof by itself. |
| P7b | `lib/src/sr_raw_workers_io.dart` `srRawStart` (B2-2 fix round 2) | When the worker reports `closed: false`, the answer to the caller (its error, or its rows) waits for that worker's observed exit. No timeout. | Reviewer(sol) b22-4040ed2d "재검수 4032dd72" P1: a live caller released its activity guard on the error while the raw file was still open, so an exchange was admitted in front of it. The guard now ends only after the close receipt or the observed exit. |
| P8 | `lib/src/sqflite_ffi_impl.dart`: `_SrReservation`, methods `srOpenReserve`, `srSettleOpens` (global handler), `srForgetReservation`, `srOpenStats`; `handleOpenDatabase` takes `srReservation`; `srQuiesceClose` cancels reserved ones of the family | An open is reserved (`{hostId, reservation}`) before the app takes its lease and before the open is sent. An open carrying a reservation runs only while it is `reserved`, otherwise `sr_quiesced`; the open records `opened` + db id (or `reused` / `failed`) at the creation point, whether or not the reply reaches the app. Settling for a reclaim turns `reserved` into `cancelled` (a late open is refused) and reports each state; `unknown` = never reserved here. The live app forgets a reservation once its lease names the handle (or the scope ended). | Astra 구현 방식 결정 4 / 4.2-5: pending opens are known to the helper ledger before any lease or open exists; a parent that dies before the reply or before `dbTag` leaves nothing untracked. |
| P9 | `lib/src/isolate_io.dart` (`srCreator` in the spawn message, `_srWatchCreator`, `_srCheckRetire`, in-flight count), `srHelperLoad` in `sqflite_ffi_impl.dart`, `srRawLoad`/`srRawChanged` in `sr_raw_workers_io.dart` (+ web stub) | The helper watches the isolate that created it. Once that isolate has exited, after each request (and each observed raw-worker exit) it checks what it holds: an open handle, an open in flight, a reserved open or an active raw worker keeps it; nothing at all retires it at once; only finished records (receipts, settled reservations, finished workers) retire it after `srRetireGrace` (2 s) without requests. It retires with `Isolate.beforeNextEvent` (no open handle left by then), never while a request is being handled. | Reviewer(sol) b23-0dcb5821 P2 / Astra 7절 14: helpers of ended roots no longer pile up. The app's exit observer records the exit and drops the owner's port name (if it still points to that helper). |
| P10 | `lib/src/isolate_io.dart` (spawn arguments, `_srConfirmCreatorWatch`, `_srOnCreatorExit`, `_srCleanUpAndEnd`, `srEvidencePort` message, `srSelfCleanupOnCreatorExit`), `sqflite_ffi_impl.dart` (`srQuiesceHost`, `srSelfClose`, `_srCloseTargets` shared with srQuiesceClose, host-wide checks at every entrance and before queued work), `sr_raw_workers_io.dart` `srRawQuiesceAll` (+ web stub) | Bootstrap: the creating isolate's control port is a spawn argument; the helper registers its exit listener and confirms it with an immediate ping before it hands out its request port (creator gone or silent during the bootstrap: the helper ends empty and `createIsolate` fails). With self-cleanup on (default on Android): on the creator's exit the helper quiesces the whole host in that first step (no open, reservation, SQL, cursor step or raw worker; queued work re-checked before it runs), closes every handle with the reclaim's own close under the global lock, settles raw workers (registered cancelled, not yet started cancelled at the gate, running awaited until its own close or exit — never killed), hands `{closedIds, reservations, workers}` to the app's exit observer, waits for its acceptance and ends. Off (host default): the P9 helper. | Astra 'P10 판단' (수정 채택), contracts 1-6. Self-cleanup frees the ended engine's helper and every DB file at once; native leases are still returned only by a reclaim with claim and evidence. |
| P9b | `lib/src/isolate_io.dart` (`_srHandOver`, P9 `retire`), `srEvidenceSnapshot` in `sqflite_ffi_impl.dart`, `srRawStates` in `sr_raw_workers_io.dart` (+ web stub) | The P9 retirement (self-cleanup off) hands the same evidence as P10 — closed handles, reservation states, each raw worker's state — to the exit observer and ends only after it accepted it; not accepted: it keeps its receipts and tries again later. P10 uses the same hand-over. | Reviewer(sol) b23 재검수 c781de7c P2: the 2 s retirement dropped a finished raw worker's only close receipt before native returned its guard. The helper's own exit is still never evidence for a worker. |
| P10b | `lib/src/isolate_io.dart` (`createIsolate`: fifth spawn argument, observer failure handling; `_srEvidenceRequired`, `_srHandOver`, `_srRecordEmpty`) | An error from `srHelperSpawned` (the app's observer refused the watch, or the evidence port was not confirmed) fails the creation: the port name is removed, the helper — which holds nothing yet — is ended, and `createIsolate` throws `sr_helper_observer_failed` (the factory caches nothing; the next request tries again). A helper created for an `SrHelperSpawnObserver` must have its evidence accepted by that observer: without an evidence port `_srHandOver` is true only for a record with nothing in it. | Reviewer(sol) b24-62b8e296 P2 (P10 contract 1 and 6): the outside watch is confirmed before any resource exists; a helper the app observes never assumes that nothing outside relies on its receipts. The kill here ends a helper that never granted anything; it is not used as evidence. |
| P10c | `lib/src/isolate_io.dart` (`SrHelperSpawnObserver.srHelperCreating`, `createIsolate` → `_srSpawnHelper`) | A port server that observes its helpers is told that a creation started before anything is spawned, with one future for the result: the request port once the helper is ready (after `srHelperSpawned` succeeded), or the error of whichever step failed — spawn, `ffiInit`, creator watch, observer. The bootstrap's temporary ports are closed on every path, a failed spawn included. | Reviewer(sol) b24 재검수 50b3b8dc P2: the port was usable while the outside watch was still unconfirmed, and a failure before the observer callback looked like "no owner helper". The app publishes the port only on that future's success, and every caller in between waits for the same result. |
| P10d | `lib/src/sqflite_ffi_impl.dart` (`_srCloseTargets`, `srSelfClose`, `srHandleQuiesceClose`; test seam `srDebugFailClose` and a check in `SqfliteFfiDatabase.close`) | A handle whose close fails no longer stops the other closes: it stays open, is never reported closed, and is listed in `closeFailed`; `srQuiesceClose` reports it `close_failed` and does not store that receipt (a repeat of the operation tries the close again); `srSelfClose` lists in `closedIds` only what is closed. Self-cleanup then hands its evidence over and ends as before — its observed exit (the isolate's native finalizers close the long-open handle) is what proves that handle. Test seam (debug builds only, inside `assert`): `srDebugFailClose {ids, times}` makes the next closes of those handles fail. | B2 gate item 10 (Reviewer(sol) b24 재검수 296f72f4): a failed close in self-cleanup threw out of `srSelfClose`; the helper isolate died on the unhandled error without handing over its evidence (raw-worker receipts lost) and without closing the remaining handles itself (`.team/evidence/opus-dbunavail/b2g/close-failure-red.log`). |

P11 (ENGINE-ORPHAN 3.4) also rejects `srOpenReserve` and `openDatabase` tagged with a sealed `srScope`.
A refused open cancels a still-reserved ticket so it cannot be replayed later.

## 결정: 즉시 kill은 종료 증거가 아니다 (2026-11-09, 총괄 결정, B2-2 수정 1회차)

- Dart의 즉시 kill(`Isolate.immediate`)은 FFI open/prepare가 handle을 돌려준 뒤 그 native finalizer가 붙기 전에 걸릴 수 있다. 그러면 종료가 관찰돼도 파일이 닫히지 않는다(실측: db/-wal/-shm fd가 종료·GC·helper 종료 뒤에도 남음, `.team/evidence/opus-dbunavail/b22r3/immediate-kill-leak.log`). 그래서 **즉시 kill 뒤의 onExit는 종료 증거로 쓰지 않는다.**
- `srRawStop`은 worker의 **다음 이벤트에서만** 효력이 난다(`Isolate.beforeNextEvent`). 동기 entry가 자기 연결을 닫은 뒤이거나, 시작 허가를 기다리는 중(이때는 아무것도 열지 않고 끝난다)이다.
- 보호(activity lease)는 worker 자신의 **close 영수증** 또는 **관찰된 onExit**까지 유지한다. kill 요청·포트 소실·timeout은 증거가 아니다. close에 실패했다고 보고한 worker의 결과(오류·rows)는 관찰된 onExit 뒤에야 caller에게 간다(P7b) — 살아 있는 caller도 그 전에는 보호를 풀지 못한다.
- **제품 경로는 stop을 쓰지 않는다**(번호판 조회는 끝날 때까지 보호 유지). stop은 helper API와 시험에만 있다.

Full diff against upstream (the unmodified copy, commit `f696d15a`):

```diff
diff --git a/third_party/sqflite_common_ffi/lib/src/isolate_io.dart b/third_party/sqflite_common_ffi/lib/src/isolate_io.dart
index 623f1a72..35c4ef4c 100644
--- a/third_party/sqflite_common_ffi/lib/src/isolate_io.dart
+++ b/third_party/sqflite_common_ffi/lib/src/isolate_io.dart
@@ -1,4 +1,5 @@
 import 'dart:async';
+import 'dart:io' show Platform;
 import 'dart:isolate';
 
 import 'package:sqflite_common/src/mixin/constant.dart'; // ignore: implementation_imports
@@ -6,6 +7,7 @@ import 'package:sqflite_common_ffi/sqflite_ffi.dart';
 import 'package:sqflite_common_ffi/src/method_call.dart';
 
 import 'sqflite_ffi_impl.dart';
+import 'sr_raw_workers_io.dart' show srRawChanged, srRawQuiesceAll;
 
 bool _debug = false; // devWarning(true); // false;
 
@@ -35,6 +37,20 @@ abstract class SqfliteFfiIsolatePortServer {
   bool unregisterPort();
 }
 
+/// SR patch P6b: a port server that also has the helpers it registers observed by something that outlives
+/// the spawning isolate. Called once for the helper [createIsolate] returns, before any request (so before
+/// the first open) is sent to it. SR patch P10b: a failure (the observer refused or did not confirm) fails
+/// the helper's creation — the helper is ended before anything was granted, and the open fails.
+abstract class SrHelperSpawnObserver {
+  /// SR patch P10c: a creation started (nothing spawned yet). [ready] completes with the request port once
+  /// the helper is ready — after [srHelperSpawned] succeeded — or with the creation's error. Until then the
+  /// port must not be handed out for use.
+  void srHelperCreating(Future<SendPort> ready);
+
+  /// Registers [helper] (whose request port is [requestPort]) with the observer.
+  Future<void> srHelperSpawned(Isolate helper, SendPort requestPort);
+}
+
 /// Sqflite isolate.
 class SqfliteIsolate {
   /// Sqflite isolate.
@@ -100,20 +116,77 @@ Future<SqfliteIsolate> createIsolate(
       return existingIsolate;
     }
   }
+  // SR patch P10c (Reviewer(sol) b24 재검수 50b3b8dc P2): an observing port server learns that a creation
+  // started before anything is spawned, with one result for every caller: the request port once the helper
+  // is ready (outside watch and evidence port confirmed), or the creation's error — whatever step failed
+  // (spawn, ffiInit, creator watch, observer). It hands the port out only then.
+  final observer = portServer is SrHelperSpawnObserver
+      ? portServer as SrHelperSpawnObserver
+      : null;
+  if (observer == null) return _srSpawnHelper(ffiInit, portServer);
+  final ready = Completer<SendPort>();
+  observer.srHelperCreating(ready.future);
+  try {
+    final helper = await _srSpawnHelper(ffiInit, portServer);
+    ready.complete(helper.sendPort);
+    return helper;
+  } catch (e, st) {
+    ready.completeError(e, st);
+    rethrow;
+  }
+}
 
+Future<SqfliteIsolate> _srSpawnHelper(
+  SqfliteFfiInit? ffiInit,
+  SqfliteFfiIsolatePortServer? portServer,
+) async {
   // create a long-lived port for receiving messages
   var ourFirstReceivePort = ReceivePort();
+  // SR patch P10: the helper's early end (bootstrap failure) is a failure here, never a hang.
+  var bootstrapExit = ReceivePort();
 
-  // spawn the isolate with an initial sendPort.
-  var spawnedIsolate = await Isolate.spawn(_isolate, [
-    ourFirstReceivePort.sendPort,
-    ffiInit,
-  ], debugName: 'SqfliteIsolate');
+  final Isolate spawnedIsolate;
+  final Object? first;
+  try {
+    // spawn the isolate with an initial sendPort.
+    // SR patch P10: the creating isolate's control port (and the self-cleanup choice) are spawn arguments,
+    // so the helper confirms its watch on this isolate before it hands out its request port.
+    spawnedIsolate = await Isolate.spawn(
+      _isolate,
+      [
+        ourFirstReceivePort.sendPort,
+        ffiInit,
+        Isolate.current.controlPort,
+        srSelfCleanupOnCreatorExit,
+        // P10b: an observed helper may end only once that observer accepted its evidence.
+        portServer is SrHelperSpawnObserver,
+      ],
+      debugName: 'SqfliteIsolate',
+      onExit: bootstrapExit.sendPort,
+    );
 
-  // the isolate sends us its SendPort as its first message.
-  // this lets us communicate with it. we’ll always use this port to
-  // send it messages.
-  var sendPort = (await ourFirstReceivePort.first) as SendPort;
+    // the isolate sends us its SendPort as its first message.
+    // this lets us communicate with it. we’ll always use this port to
+    // send it messages.
+    first = await Future.any<Object?>([
+      ourFirstReceivePort.first,
+      bootstrapExit.first.then((_) => null),
+    ]);
+  } finally {
+    // P10c: closed on every path, a failed spawn included.
+    ourFirstReceivePort.close();
+    bootstrapExit.close();
+  }
+  if (first is! SendPort) throw StateError('sr_helper_bootstrap_failed');
+  var sendPort = first;
+  // SR patch: register the helper's control (port + terminate capability) with the helper itself
+  // before any open request can reach it, for an observed-onExit termination path.
+  sendPort.send({
+    'srControl': [
+      spawnedIsolate.controlPort,
+      spawnedIsolate.terminateCapability,
+    ],
+  });
 
   if (portServer != null && !portServer.registerPort(sendPort)) {
     // Another isolate registered its port first, use it if alive.
@@ -126,6 +199,20 @@ Future<SqfliteIsolate> createIsolate(
     // The registered port was dead and has been unregistered, use ours.
     portServer.registerPort(sendPort);
   }
+  if (portServer is SrHelperSpawnObserver) {
+    try {
+      await (portServer as SrHelperSpawnObserver).srHelperSpawned(
+        spawnedIsolate,
+        sendPort,
+      );
+    } catch (e) {
+      // SR patch P10b (Reviewer(sol) b24-62b8e296 P2): without the outside watch confirmed nothing may be
+      // granted. The helper holds nothing yet: end it and fail this creation (a later open tries again).
+      portServer!.unregisterPort();
+      spawnedIsolate.kill(priority: Isolate.immediate);
+      throw StateError('sr_helper_observer_failed: $e');
+    }
+  }
   return SqfliteIsolate(sendPort: sendPort);
 }
 
@@ -146,6 +233,136 @@ Future<SqfliteIsolate?> _lookupIsolate(
   return null;
 }
 
+// --- SR patch P9/P10: the helper's life after its creating isolate ended (see SR_PATCHES.md) --------------
+
+/// SR patch P10: whether a helper created from this isolate closes everything it holds once this isolate
+/// has exited (and then hands its evidence to the app's exit observer and ends). On by default on Android
+/// (one helper per FlutterEngine root); host tests of the external reclaim keep the earlier helper (P9:
+/// it ends only when it holds nothing) unless they turn this on.
+bool srSelfCleanupOnCreatorExit = Platform.isAndroid;
+
+var _srSelfCleanup = false;
+var _srCreatorGone = false;
+var _srInFlight = 0;
+Timer? _srRetireTimer;
+
+/// P9: leftover records keep a retiring helper this long after its last request.
+const srRetireGrace = Duration(seconds: 2);
+
+/// P10: how long the bootstrap waits for the creator's ping answer before it gives up (nothing granted).
+const srBootstrapWait = Duration(seconds: 5);
+
+/// The app's exit observer (P10 evidence): set by the `srEvidencePort` request.
+SendPort? _srEvidencePort;
+
+/// P10b: this helper was created for an observer ([SrHelperSpawnObserver]); its evidence must be accepted by
+/// that observer before it ends.
+var _srEvidenceRequired = false;
+
+/// Contract 1 (Astra P10): listen for the creator's exit, then confirm the listener with an immediate ping on
+/// the same control channel (control messages are handled in order). Only then is the request port handed
+/// out, so no resource exists before the watch is in place. False: the creator ended (or never answered)
+/// during the bootstrap — nothing was ever granted, the helper ends empty.
+Future<bool> _srConfirmCreatorWatch(SendPort creator) async {
+  final gone = Completer<void>();
+  final exitPort = RawReceivePort();
+  exitPort.handler = (_) {
+    exitPort.close();
+    if (!gone.isCompleted) gone.complete();
+    _srCreatorGone = true;
+    _srOnCreatorExit();
+  };
+  Isolate(creator).addOnExitListener(exitPort.sendPort);
+  final pong = ReceivePort();
+  Isolate(
+    creator,
+  ).ping(pong.sendPort, response: true, priority: Isolate.immediate);
+  final answer = await Future.any<Object?>([
+    pong.first,
+    gone.future.then((_) => 'gone'),
+    Future<Object?>.delayed(srBootstrapWait, () => 'silent'),
+  ]);
+  pong.close();
+  if (answer == true && !gone.isCompleted) return true;
+  exitPort.close();
+  return false;
+}
+
+void _srOnCreatorExit() {
+  if (_srSelfCleanup) {
+    if (srHostQuiesced) return;
+    // Contract 3: the first synchronous step closes every entrance (open, reserve, SQL, cursor, raw).
+    srQuiesceHost();
+    unawaited(_srCleanUpAndEnd());
+  } else {
+    _srCheckRetire();
+  }
+}
+
+/// Contracts 3-6: close everything with the same close as an external reclaim (serialized with it), settle
+/// the raw workers (a running one is awaited until its own close or exit), hand the evidence to the app's
+/// observer and end only once it accepted it.
+Future<void> _srCleanUpAndEnd() async {
+  final record = await srSelfClose();
+  record['workers'] = await srRawQuiesceAll();
+  while (!await _srHandOver(record)) {
+    // Not accepted: keep the receipts and try again.
+    await Future<void>.delayed(const Duration(seconds: 5));
+  }
+  Isolate.current.kill(priority: Isolate.beforeNextEvent);
+}
+
+/// Hands [record] to the app's exit observer and waits for its acceptance. Without an evidence port it is
+/// true only for a helper nobody observes, or for a record with nothing in it (P10b, Reviewer(sol)
+/// b24-62b8e296 P2: a helper created for an observer never assumes nothing outside relies on it).
+Future<bool> _srHandOver(Map<String, Object?> record) async {
+  final port = _srEvidencePort;
+  if (port == null) return !_srEvidenceRequired || _srRecordEmpty(record);
+  final ack = ReceivePort();
+  port.send(['prepare', srHostId, record, ack.sendPort]);
+  final ok = await ack.first.timeout(
+    const Duration(seconds: 5),
+    onTimeout: () => false,
+  );
+  ack.close();
+  return ok == true;
+}
+
+bool _srRecordEmpty(Map<String, Object?> record) => record.values.every(
+  (v) => !(v is Iterable && v.isNotEmpty) && !(v is Map && v.isNotEmpty),
+);
+
+/// P9 (self-cleanup off): after its creator exited: with nothing held at all the helper ends now; with only
+/// finished records it ends after [srRetireGrace] without requests; while it holds anything live it stays.
+void _srCheckRetire() {
+  if (_srSelfCleanup) return;
+  _srRetireTimer?.cancel();
+  _srRetireTimer = null;
+  if (!_srCreatorGone || _srInFlight > 0) return;
+  final load = srHelperLoad();
+  if (load == 2) return;
+  // The worker close results, reservation states and closed handles are the only receipts of what this
+  // helper ran: they go to the exit observer (accepted) before the helper ends (Reviewer(sol) c781de7c P2;
+  // the helper's own exit is never evidence for a raw worker).
+  Future<void> retire() async {
+    if (_srInFlight != 0 || srHelperLoad() == 2) return;
+    if (!await _srHandOver(srEvidenceSnapshot())) {
+      // Not accepted: keep the receipts, try again later.
+      _srRetireTimer = Timer(srRetireGrace, _srCheckRetire);
+      return;
+    }
+    if (_srInFlight == 0 && srHelperLoad() != 2) {
+      Isolate.current.kill(priority: Isolate.beforeNextEvent);
+    }
+  }
+
+  if (load == 0) {
+    retire();
+  } else {
+    _srRetireTimer = Timer(srRetireGrace, retire);
+  }
+}
+
 /// The isolate
 Future _isolate(List<dynamic> args) async {
   // open our receive port. this is like turning on
@@ -154,10 +371,19 @@ Future _isolate(List<dynamic> args) async {
 
   final sendPort = args[0] as SendPort;
   final ffiInit = (args[1] as SqfliteFfiInit?);
+  final creator = args.length > 2 ? args[2] as SendPort? : null;
+  _srSelfCleanup = args.length > 3 && args[3] == true;
+  _srEvidenceRequired = args.length > 4 && args[4] == true;
 
   // Initialize with the FFI callback if provided
   ffiInit?.call();
 
+  srRawChanged = _srCheckRetire;
+  if (creator != null && !await _srConfirmCreatorWatch(creator)) {
+    ourReceivePort.close();
+    return; // nothing was granted: end empty (the creator sees the bootstrap fail)
+  }
+
   // tell whoever created us what port they can reach us on
   // (like giving them our phone number)
   sendPort.send(ourReceivePort.sendPort);
@@ -168,6 +394,16 @@ Future _isolate(List<dynamic> args) async {
     // devPrint('msg: $msg');
     // Handle message asynchronously
     unawaited(() async {
+      if (msg is Map && msg.containsKey('srControl')) {
+        srControl = (msg['srControl'] as List).cast<Object?>();
+        return;
+      }
+      if (msg is Map && msg['srEvidencePort'] is SendPort) {
+        _srEvidencePort = msg['srEvidencePort'] as SendPort;
+        final reply = msg['reply'];
+        if (reply is SendPort) reply.send(true);
+        return;
+      }
       if (msg is Map) {
         var sendPort = msg['sendPort'];
 
@@ -179,11 +415,15 @@ Future _isolate(List<dynamic> args) async {
           var methodCall = FfiMethodCall.fromDataMap(msg);
 
           if (methodCall != null) {
+            _srInFlight++;
             try {
               var result = await methodCall.handleImpl();
               sendResponse(FfiMethodResponse(result: result));
             } catch (e, st) {
               sendResponse(FfiMethodResponse.fromException(e, st));
+            } finally {
+              _srInFlight--;
+              _srCheckRetire();
             }
           }
         }
diff --git a/third_party/sqflite_common_ffi/lib/src/sqflite_ffi_impl.dart b/third_party/sqflite_common_ffi/lib/src/sqflite_ffi_impl.dart
index d01cfada..98f15816 100644
--- a/third_party/sqflite_common_ffi/lib/src/sqflite_ffi_impl.dart
+++ b/third_party/sqflite_common_ffi/lib/src/sqflite_ffi_impl.dart
@@ -1,4 +1,5 @@
 import 'dart:async';
+import 'dart:math' as math;
 import 'dart:typed_data';
 
 import 'package:path/path.dart';
@@ -13,8 +14,12 @@ import 'package:synchronized/synchronized.dart';
 import 'database_tracker.dart'
     if (dart.library.js_interop) 'database_tracker_web.dart';
 import 'import.dart';
+import 'sr_canonical_io.dart'
+    if (dart.library.js_interop) 'sr_canonical_web.dart';
 import 'sqflite_ffi_impl_io.dart'
     if (dart.library.js_interop) 'sqflite_ffi_impl_web.dart';
+import 'sr_raw_workers_io.dart'
+    if (dart.library.js_interop) 'sr_raw_workers_web.dart';
 
 export 'sqflite_ffi_handler.dart'
     show SqfliteFfiHandler; // compatibility, was defined here before
@@ -34,6 +39,164 @@ var ffiSingleInstanceDbs = <String?, SqfliteFfiDatabase>{};
 
 var _lastFfiId = 0;
 
+// --- SR patch (safetyreport orphan DB reclaim, see SR_PATCHES.md) -----------------------------
+/// This helper's identity (random, one per helper isolate). Returned with every open so the
+/// app can tie a native lease to (host, id); a receipt from another helper never matches.
+final String srHostId = () {
+  final r = math.Random.secure();
+  return List<String>.generate(
+    16,
+    (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0'),
+  ).join();
+}();
+
+/// Close receipts by operation id: a repeated quiesce/close returns the same result.
+final _srReceipts = <String, Map<String, Object?>>{};
+
+/// Families (main DB file path) whose new opens this helper refuses after a reclaim close.
+final _srQuiescedFamilies = <String>{};
+
+/// Opens in flight inside this helper (reply not sent yet).
+var _srPendingOpens = 0;
+
+/// SR patch P8: open reservations. The app reserves before it takes its native lease and before it sends
+/// the open, so every open is known here from the start; the handle an open creates is recorded at the
+/// creation point, whether or not its reply ever reaches the app.
+class _SrReservation {
+  _SrReservation(this.path);
+  final String? path;
+
+  /// reserved | opened | reused | failed | cancelled
+  String state = 'reserved';
+  int? dbId;
+}
+
+final _srReservations = <int, _SrReservation>{};
+var _srLastReservation = 0;
+
+/// Isolate control (port + terminate capability) registered by the spawner before the
+/// first open request, for an observed-onExit termination path.
+List<Object?>? srControl;
+
+/// Compared on the real files (P2b): a symlinked directory or file is the same family.
+bool _srInFamily(String? path, String family) {
+  if (path == null) return false;
+  if (path == family) return true;
+  final real = srCanonicalPath(path), base = srCanonicalPath(family);
+  if (real == base) return true;
+  return dirname(real) == dirname(base) &&
+      basename(real).startsWith('${basename(base)}.');
+}
+
+/// SR patch P10: the whole helper is closing (its creator exited): no new open, reservation, SQL, cursor
+/// step or raw worker from now on. Checked at every entrance and again right before queued work runs.
+var _srHostQuiesced = false;
+
+/// SR patch P10.
+bool get srHostQuiesced => _srHostQuiesced;
+
+/// SR patch P10: close every entrance (synchronous, first step after the creator's exit).
+void srQuiesceHost() {
+  _srHostQuiesced = true;
+  for (final r in _srReservations.values) {
+    if (r.state == 'reserved') r.state = 'cancelled';
+  }
+}
+
+/// SR patch P10: close everything this helper holds — every family, community and temporary DBs too —
+/// with the same per-handle close as srQuiesceClose (serialized with it by the global handler lock; a
+/// handle an external reclaim already closed is reported as closed before). Returns the evidence for the
+/// app's exit observer: every handle id this helper ever had and the state of each reservation.
+Future<Map<String, Object?>> srSelfClose() => _globalHandlerLock.synchronized(
+  () async {
+    srQuiesceHost();
+    final targets = [
+      for (final db in ffiDbs.values)
+        if (!db._srClosed) db,
+    ];
+    final failed = <int>[];
+    final closedNow = await _srCloseTargets(targets, failed);
+    return <String, Object?>{
+      'hostId': srHostId,
+      // P10d: only what is closed; a handle whose close failed is listed apart.
+      'closedIds': [
+        for (final e in ffiDbs.entries)
+          if (e.value._srClosed) e.key,
+      ],
+      'closeFailed': failed,
+      'closedNow': closedNow,
+      'reservations': {
+        for (final e in _srReservations.entries) '${e.key}': e.value.state,
+      },
+    };
+  },
+);
+
+/// SR patch P10d test seam: handle id → how many more closes fail (debug builds only).
+final _srDebugCloseFailures = <int, int>{};
+
+/// SR patch P9/P10: the evidence a helper hands to the app's exit observer before it ends: every handle id
+/// it ever had (all closed by then), each reservation's state and each raw worker's final state.
+Map<String, Object?> srEvidenceSnapshot() => <String, Object?>{
+  'hostId': srHostId,
+  'closedIds': [
+    for (final e in ffiDbs.entries)
+      if (e.value._srClosed) e.key,
+  ],
+  'reservations': {
+    for (final e in _srReservations.entries) '${e.key}': e.value.state,
+  },
+  'workers': srRawStates(),
+};
+
+/// Waits for a statement already running on each target, then closes it (cursors finalized, queued SQL
+/// cancelled, an open transaction rolled back by the close). Shared by srQuiesceClose and srSelfClose.
+/// SR patch P10d: a close that fails does not stop the others; that handle stays open (never reported as
+/// closed) and its id is added to [failed].
+Future<List<int>> _srCloseTargets(
+  List<SqfliteFfiDatabase> targets, [
+  List<int>? failed,
+]) async {
+  for (final db in targets) {
+    db._srQuiesced = true;
+  }
+  final closedNow = <int>[];
+  for (final db in targets) {
+    await db._handlerLock.synchronized(() {
+      if (db._srClosed) return;
+      try {
+        db.close();
+      } catch (_) {
+        failed?.add(db.id);
+        return;
+      }
+      if (db.singleInstance && ffiSingleInstanceDbs[db.path] == db) {
+        ffiSingleInstanceDbs.remove(db.path);
+        tracker.markClosed(db._ffiDb);
+      }
+      closedNow.add(db.id);
+    });
+  }
+  return closedNow;
+}
+
+/// SR patch P9: what this helper still holds. 2 = something live (an open handle, an open in flight, a
+/// reserved open, an active raw worker): it must stay. 1 = only finished records (close receipts, settled
+/// reservations, finished workers). 0 = nothing at all.
+int srHelperLoad() {
+  if (_srPendingOpens > 0 || ffiDbs.values.any((db) => !db._srClosed)) return 2;
+  if (_srReservations.values.any((r) => r.state == 'reserved')) return 2;
+  final raw = srRawLoad();
+  if (raw == 2) return 2;
+  return _srReservations.isEmpty && _srReceipts.isEmpty && raw == 0 ? 0 : 1;
+}
+
+SqfliteFfiException _srQuiesced() => SqfliteFfiException(
+  code: 'sr_quiesced',
+  message: 'database is being closed for reclaim',
+);
+// ------------------------------------------------------------------------------------------------
+
 /// Ffi log level.
 int logLevel = sqfliteLogLevelNone;
 
@@ -134,6 +297,12 @@ class SqfliteFfiDatabase {
   final _cursors = <int, _SqfliteFfiCursorInfo>{};
   var _lastCursorId = 0;
 
+  /// SR patch: no new SQL once a reclaim targets this database.
+  bool _srQuiesced = false;
+
+  /// SR patch: closed through [close] (every cursor statement finalized first).
+  bool _srClosed = false;
+
   /// Debug map.
   Map<String, Object?> toDebugMap() {
     var map = <String, Object?>{
@@ -163,10 +332,27 @@ class SqfliteFfiDatabase {
   String toString() => toDebugMap().toString();
 
   /// Close the database.
+  ///
+  /// SR patch: every open cursor statement is closed first (otherwise sqlite3_close_v2 defers the
+  /// physical close and the file stays open). Normal close and reclaim close share this path.
   void close() {
+    if (_srClosed) return;
+    // SR patch P10d test seam (debug builds only, asserts on): a close that fails.
+    assert(() {
+      final n = _srDebugCloseFailures[id];
+      if (n != null && n > 0) {
+        _srDebugCloseFailures[id] = n - 1;
+        throw StateError('sr_debug_close_failed');
+      }
+      return true;
+    }());
     _cancelQueuedHandlers();
+    for (final cursorId in _cursors.keys.toList()) {
+      _closeCursor(cursorId);
+    }
     logResult(result: 'Closing database $this');
     _ffiDb.close();
+    _srClosed = true;
   }
 
   List<Object?> _ffiArguments(List? sqlArguments) {
@@ -761,9 +947,18 @@ extension SqfliteFfiMethodCallHandler on FfiMethodCall {
 
   Future _wrapSqlHandler(Future Function(SqfliteFfiDatabase database) handler) {
     var database = getDatabaseOrThrow();
+    if (_srHostQuiesced || database._srQuiesced || database._srClosed) {
+      throw _srQuiesced();
+    }
 
     var transactionId = argumentsMap[paramTransactionId] as int?;
-    return database.handleTransactionId(transactionId, () => handler(database));
+    // SR patch P10: queued work (behind a transaction) is checked again right before it runs.
+    return database.handleTransactionId(transactionId, () {
+      if (_srHostQuiesced || database._srQuiesced || database._srClosed) {
+        throw _srQuiesced();
+      }
+      return handler(database);
+    });
   }
 
   Future _wrapGlobalHandler(Future Function() handler) {
@@ -780,6 +975,51 @@ extension SqfliteFfiMethodCallHandler on FfiMethodCall {
         return await _wrapGlobalHandler(handleOpenDatabase);
       case methodCloseDatabase:
         return await _wrapGlobalHandler(handleCloseDatabase);
+      case 'srHost':
+        return <String, Object?>{'hostId': srHostId};
+      case 'srControl':
+        return srControl;
+      case 'srQuiesceClose':
+        return await _wrapGlobalHandler(srHandleQuiesceClose);
+      case 'srOpenReserve':
+        if (_srHostQuiesced) throw _srQuiesced();
+        return srHandleOpenReserve();
+      case 'srSettleOpens':
+        return await _wrapGlobalHandler(() async => srHandleSettleOpens());
+      case 'srDebugFailClose':
+        // SR patch P10d test seam (debug builds only, asserts on): the next [times] closes of these handles fail.
+        assert(() {
+          for (final id in (argumentsMap['ids'] as List).cast<int>()) {
+            _srDebugCloseFailures[id] = argumentsMap['times'] as int? ?? 1;
+          }
+          return true;
+        }());
+        return null;
+      case 'srOpenStats':
+        return <String, Object?>{'reservations': _srReservations.length};
+      case 'srForgetReservation':
+        srHandleForgetReservation();
+        return null;
+      case 'srRawRegister':
+        if (_srHostQuiesced) throw _srQuiesced();
+        return srRawRegister(srHostId);
+      case 'srRawStart':
+        return await srRawStart(
+          argumentsMap,
+          refused: (path) =>
+              _srHostQuiesced ||
+              _srQuiescedFamilies.any((f) => _srInFamily(path, f)),
+          quiescedError: _srQuiesced,
+        );
+      case 'srRawSettle':
+        return srRawSettle(argumentsMap, srHostId);
+      case 'srRawStop':
+        return await srRawStop(argumentsMap);
+      case 'srRawForget':
+        srRawForget(argumentsMap);
+        return null;
+      case 'srRawStats':
+        return srRawStats();
 
       case methodQuery:
         return await _wrapSqlHandler(handleQuery);
@@ -828,28 +1068,51 @@ extension SqfliteFfiMethodCallHandler on FfiMethodCall {
     var path = argumentsMap['path'] as String;
 
     Map wrapDbId(int id) {
-      return <String, Object?>{'id': id};
+      return <String, Object?>{'id': id, 'srHost': srHostId};
     }
 
     var singleInstance = (argumentsMap['singleInstance'] as bool?) ?? false;
     var readOnly = (argumentsMap['readOnly'] as bool?) ?? false;
+    final reservationId = argumentsMap['srReservation'] as int?;
+    final reservation = reservationId == null
+        ? null
+        : _srReservations[reservationId];
+    if (reservationId != null &&
+        (reservation == null || reservation.state != 'reserved')) {
+      throw _srQuiesced(); // cancelled by a reclaim (or never reserved here): never open late
+    }
+    if (_srHostQuiesced ||
+        _srQuiescedFamilies.any((f) => _srInFamily(path, f))) {
+      reservation?.state = 'cancelled';
+      throw _srQuiesced();
+    }
     if (singleInstance) {
       var database = ffiSingleInstanceDbs[path];
-      if (database != null) {
+      if (database != null && !database._srClosed) {
         if (logLevel >= sqfliteLogLevelVerbose) {
           database.logResult(
             result: 'Reopening existing single database $database',
           );
         }
+        reservation
+          ?..state = 'reused'
+          ..dbId = database.id;
         return wrapDbId(database.id);
       }
     }
 
     common.CommonDatabase ffiDb;
+    _srPendingOpens++;
     try {
       ffiDb = await sqfliteFfiHandler.openPlatform(argumentsMap);
     } on common.SqliteException catch (e) {
+      reservation?.state = 'failed';
       throw wrapSqlException(e, code: 'open_failed');
+    } catch (_) {
+      reservation?.state = 'failed';
+      rethrow;
+    } finally {
+      _srPendingOpens--;
     }
 
     var id = ++_lastFfiId;
@@ -865,9 +1128,94 @@ extension SqfliteFfiMethodCallHandler on FfiMethodCall {
     if (singleInstance) {
       ffiSingleInstanceDbs[path] = database;
     }
+    reservation
+      ?..state = 'opened'
+      ..dbId = id;
     return wrapDbId(id);
   }
 
+  /// SR patch P8: reserve an open (nothing is opened yet).
+  Map<String, Object?> srHandleOpenReserve() {
+    final r = _SrReservation(argumentsMap['path'] as String?);
+    _srReservations[++_srLastReservation] = r;
+    return {'hostId': srHostId, 'reservation': _srLastReservation};
+  }
+
+  /// SR patch P8: for a reclaim (global handler, so an open in flight finishes first). A reservation not
+  /// yet used is cancelled (its open is refused if it still arrives). Per id: state and the db id it
+  /// created; 'unknown' = never reserved here.
+  Map<String, Object?> srHandleSettleOpens() {
+    final ids = (argumentsMap['reservations'] as List).cast<int>();
+    final status = <String, Object?>{};
+    for (final id in ids) {
+      final r = _srReservations[id];
+      if (r == null) {
+        status['$id'] = {'state': 'unknown'};
+        continue;
+      }
+      if (r.state == 'reserved') r.state = 'cancelled';
+      status['$id'] = {'state': r.state, 'dbId': r.dbId};
+    }
+    return {'hostId': srHostId, 'status': status};
+  }
+
+  /// SR patch P8: the live app no longer needs the record (its lease was retagged or released). An unused
+  /// reservation is dropped too: a later open with it is refused (never reserved here any more).
+  void srHandleForgetReservation() {
+    _srReservations.remove(argumentsMap['reservation'] as int);
+  }
+
+  /// SR patch: quiesce a family and close the listed handles (plus every other handle of that family
+  /// this helper still has), each after its running statement and with its cursors finalized. Late
+  /// opens of the family and SQL on these handles are refused from now on. Queued SQL waiting behind
+  /// an abandoned transaction is cancelled, not run. The receipt is kept per operation id; a repeat
+  /// returns it unchanged. Per id: 'closed' (now), 'closed_before' (closed earlier through the
+  /// patched close), 'unknown' (never seen here — not evidence of anything).
+  Future<Map<String, Object?>> srHandleQuiesceClose() async {
+    final operationId = argumentsMap['operationId'] as String;
+    final family = argumentsMap['family'] as String;
+    final ids = (argumentsMap['ids'] as List).cast<int>();
+    final previous = _srReceipts[operationId];
+    if (previous != null) return previous;
+    _srQuiescedFamilies.add(family);
+    for (final r in _srReservations.values) {
+      if (r.state == 'reserved' && _srInFamily(r.path, family)) {
+        r.state = 'cancelled';
+      }
+    }
+    final targets = <SqfliteFfiDatabase>[
+      for (final db in ffiDbs.values)
+        if (!db._srClosed &&
+            (ids.contains(db.id) || _srInFamily(db.path, family)))
+          db,
+    ];
+    // Wait for a statement already running on each handle; queued SQL is cancelled by close().
+    final failed = <int>[];
+    final closedNow = await _srCloseTargets(targets, failed);
+    final status = <String, String>{
+      for (final id in ids)
+        '$id': closedNow.contains(id)
+            ? 'closed'
+            : failed.contains(id)
+            ? 'close_failed'
+            : (ffiDbs[id]?._srClosed ?? false)
+            ? 'closed_before'
+            : 'unknown',
+    };
+    final receipt = <String, Object?>{
+      'operationId': operationId,
+      'hostId': srHostId,
+      'family': family,
+      'status': status,
+      'closedIds': closedNow,
+      'closeFailed': failed,
+      'pendingOpens': _srPendingOpens,
+    };
+    // P10d: a receipt with a failed close is not stored — a repeat of this operation tries the close again.
+    if (failed.isEmpty) _srReceipts[operationId] = receipt;
+    return receipt;
+  }
+
   /// Handle close database.
   Future handleCloseDatabase() async {
     var database = getDatabaseOrThrow();
diff --git a/third_party/sqflite_common_ffi/lib/src/sr_canonical_io.dart b/third_party/sqflite_common_ffi/lib/src/sr_canonical_io.dart
new file mode 100644
index 00000000..e2076615
--- /dev/null
+++ b/third_party/sqflite_common_ffi/lib/src/sr_canonical_io.dart
@@ -0,0 +1,21 @@
+// SR patch P2b (safetyreport orphan DB reclaim, see SR_PATCHES.md).
+import 'dart:io';
+
+import 'package:path/path.dart' as p;
+
+/// The real location of a database path, so a family quiesced under its canonical path also covers the same
+/// files reached through a symlinked directory or file (Reviewer(sol) b21-c97b3db0 P2). The file need not
+/// exist yet (a late open of a new file): then its directory is resolved. Unresolvable paths are normalized.
+String srCanonicalPath(String path) {
+  if (path == ':memory:') return path;
+  final plain = path.startsWith('file:') ? Uri.parse(path).path : path;
+  try {
+    final file = File(plain);
+    if (file.existsSync()) return file.resolveSymbolicLinksSync();
+    final dir = Directory(p.dirname(plain));
+    if (dir.existsSync()) {
+      return p.join(dir.resolveSymbolicLinksSync(), p.basename(plain));
+    }
+  } catch (_) {}
+  return p.normalize(p.absolute(plain));
+}
diff --git a/third_party/sqflite_common_ffi/lib/src/sr_canonical_web.dart b/third_party/sqflite_common_ffi/lib/src/sr_canonical_web.dart
new file mode 100644
index 00000000..8a8a469d
--- /dev/null
+++ b/third_party/sqflite_common_ffi/lib/src/sr_canonical_web.dart
@@ -0,0 +1,5 @@
+// SR patch P2b: no file system aliases on the web.
+import 'package:path/path.dart' as p;
+
+/// See sr_canonical_io.dart.
+String srCanonicalPath(String path) => p.normalize(path);
diff --git a/third_party/sqflite_common_ffi/lib/src/sr_raw_workers_io.dart b/third_party/sqflite_common_ffi/lib/src/sr_raw_workers_io.dart
new file mode 100644
index 00000000..757bf8d3
--- /dev/null
+++ b/third_party/sqflite_common_ffi/lib/src/sr_raw_workers_io.dart
@@ -0,0 +1,232 @@
+// SR patch P7 (safetyreport, see SR_PATCHES.md): raw SQLite worker management inside the helper.
+//
+// Register -> protect (caller takes its native lease) -> start (this helper spawns the worker and owns its
+// Isolate and onExit) -> the worker opens, works, closes its connection and reports that close here.
+// The helper keeps the result even if the engine that asked is gone, so a later reclaimer can prove it.
+import 'dart:async';
+import 'dart:isolate';
+
+class _SrRawWorker {
+  _SrRawWorker(this.id);
+  final int id;
+
+  /// registered | running | closed | close_failed | exited | cancelled
+  String state = 'registered';
+  Isolate? isolate;
+  final exited = Completer<void>();
+
+  /// A stop accepted before the isolate exists (spawn still pending): applied as soon as it exists
+  /// (Reviewer(sol) b22-4040ed2d P2).
+  bool stopRequested = false;
+
+  /// The worker reported that it could not close its connection (kept for diagnostics; its observed exit
+  /// still becomes 'exited').
+  bool closeFailed = false;
+}
+
+/// The worker's observed exit is its termination proof, also after a failed close report: its native
+/// finalizers closed whatever it still had open (Reviewer(sol) b22-4040ed2d P2).
+void _srObservedExit(_SrRawWorker w) {
+  if (w.state == 'running' || w.state == 'close_failed') w.state = 'exited';
+  if (!w.exited.isCompleted) w.exited.complete();
+  srRawChanged?.call();
+}
+
+/// SR patch P9: called when a worker's exit is observed (the helper may now be idle).
+void Function()? srRawChanged;
+
+/// SR patch P9: 2 = an active worker (registered, running or close-failed), 1 = only finished records,
+/// 0 = none.
+int srRawLoad() {
+  if (_workers.values.any(
+    (w) =>
+        w.state == 'registered' ||
+        w.state == 'running' ||
+        w.state == 'close_failed',
+  )) {
+    return 2;
+  }
+  return _workers.isEmpty ? 0 : 1;
+}
+
+final _workers = <int, _SrRawWorker>{};
+var _lastWorkerId = 0;
+
+/// The worker's top-level body. It first asks the helper for a go: a stop accepted before then (also while
+/// the spawn was pending) is answered with cancel, and the worker ends without opening anything. [entry]
+/// returns `{rows | error, closed: bool}` and must close its own connection before returning (`closed: true`
+/// is the worker's own close receipt). [entry] is synchronous, so the worker handles no event until it
+/// returned — a stop waits for that (never interrupting an open or a statement midway).
+Future<void> _srRawWorkerMain(List<Object?> a) async {
+  final entry = a[0] as Map<String, Object?> Function(Object?);
+  final args = a[1];
+  final port = a[2] as SendPort;
+  final gate = ReceivePort();
+  port.send(gate.sendPort);
+  final go = await gate.first;
+  gate.close();
+  if (go != true) {
+    port.send(const {'cancelled': true});
+    return;
+  }
+  Map<String, Object?> result;
+  try {
+    result = entry(args);
+  } catch (e) {
+    result = {'error': '$e', 'closed': false};
+  }
+  port.send(result);
+}
+
+/// Allocates a worker id; nothing runs and nothing is opened yet.
+Map<String, Object?> srRawRegister(String hostId) {
+  final w = _SrRawWorker(++_lastWorkerId);
+  _workers[w.id] = w;
+  return {'hostId': hostId, 'workerId': w.id};
+}
+
+/// Starts a registered worker. Refused (and cancelled) when [refused] says its family is quiesced.
+Future<Object?> srRawStart(
+  Map args, {
+  required bool Function(String path) refused,
+  required Object Function() quiescedError,
+}) async {
+  final w = _workers[args['workerId'] as int];
+  if (w == null || w.state != 'registered') throw quiescedError();
+  if (refused(args['path'] as String)) {
+    w.state = 'cancelled';
+    throw quiescedError();
+  }
+  final result = ReceivePort();
+  final inbox = StreamIterator<Object?>(result);
+  final exit = ReceivePort();
+  w.state = 'running';
+  try {
+    w.isolate = await Isolate.spawn(
+      _srRawWorkerMain,
+      [args['entry'], args['args'], result.sendPort],
+      onExit: exit.sendPort, // observed before the worker can open anything
+    );
+  } catch (_) {
+    // Never existed, opened nothing: cancelled (a pending stop is answered).
+    await inbox.cancel();
+    exit.close();
+    w.state = 'cancelled';
+    if (!w.exited.isCompleted) w.exited.complete();
+    rethrow;
+  }
+  unawaited(
+    exit.first.then((_) {
+      exit.close();
+      _srObservedExit(w);
+    }),
+  );
+  Future<Object?> next() => Future.any<Object?>([
+    inbox.moveNext().then((more) => more ? inbox.current : null),
+    w.exited.future.then((_) => null),
+  ]);
+  // The gate: a stop that arrived while the spawn was pending (or before this point) cancels the worker
+  // before it opens anything (Reviewer(sol) b22-4040ed2d P2); its observed exit then ends the stop.
+  final gate = await next();
+  if (gate is SendPort) gate.send(!w.stopRequested);
+  final message = gate is SendPort ? await next() : null;
+  await inbox.cancel();
+  if (message is! Map || message['cancelled'] == true) {
+    throw StateError('sr_raw_exited');
+  }
+  if (w.state == 'running') {
+    if (message['closed'] == true) {
+      w.state = 'closed';
+    } else {
+      w.closeFailed = true;
+      w.state =
+          'close_failed'; // until its observed exit turns it into 'exited'
+    }
+  }
+  // A worker that could not close its connection has not proven anything yet: answer (error or rows) only
+  // once its exit is observed, so the caller keeps its protection until the file is really closed
+  // (Reviewer(sol) b22-4040ed2d "재검수 4032dd72" P1). No timeout: a worker that stays alive stays protected.
+  if (message['closed'] != true) await w.exited.future;
+  final error = message['error'];
+  if (error != null) throw StateError('$error');
+  return message['rows'];
+}
+
+/// For a reclaim: a registered worker that never started is cancelled (a late start is refused);
+/// returns each worker's state ('unknown' = never seen here, not evidence).
+Map<String, Object?> srRawSettle(Map args, String hostId) {
+  final ids = (args['workerIds'] as List).cast<int>();
+  final status = <String, String>{};
+  for (final id in ids) {
+    final w = _workers[id];
+    if (w == null) {
+      status['$id'] = 'unknown';
+      continue;
+    }
+    if (w.state == 'registered') w.state = 'cancelled';
+    status['$id'] = w.state;
+  }
+  return {'hostId': hostId, 'status': status};
+}
+
+/// Stops a running (or close-failed) worker and waits for its observed exit. Before the worker's gate the
+/// worker is cancelled without opening anything; afterwards the stop takes effect when its synchronous
+/// work is over (its own close done). A kill request without the observed exit proves nothing; the caller
+/// bounds the wait.
+Future<Object?> srRawStop(Map args) async {
+  final w = _workers[args['workerId'] as int];
+  if (w == null) return 'unknown';
+  if (w.state == 'registered') {
+    w.state = 'cancelled';
+    return w.state;
+  }
+  if (w.state == 'running' || w.state == 'close_failed') {
+    // Kept for the gate (spawn pending or not yet answered): the worker is cancelled before it opens.
+    w.stopRequested = true;
+    // Never mid-SQL: an immediate kill can land between an FFI open/prepare and the attachment of its
+    // native finalizer, which then never closes the file (observed: fds left after the exit). The kill takes
+    // effect at the worker's next event — after its synchronous entry closed its own connection, or while it
+    // waits for the gate.
+    w.isolate?.kill(priority: Isolate.beforeNextEvent);
+    await w.exited.future;
+  }
+  return w.state;
+}
+
+/// The live caller released its protection: the record is no longer needed.
+void srRawForget(Map args) {
+  final w = _workers[args['workerId'] as int];
+  if (w != null && w.state != 'running' && w.state != 'registered') {
+    _workers.remove(w.id);
+  }
+}
+
+Map<String, Object?> srRawStats() => {
+  'records': _workers.length,
+  'running': _workers.values.where((w) => w.state == 'running').length,
+};
+
+/// SR patch P10: the helper is closing: a registered worker is cancelled, one not yet past its gate is
+/// cancelled at the gate, a running or close-failed one is awaited until its own close or its observed exit
+/// (never killed). Returns each worker's final state for the exit observer.
+Future<Map<String, String>> srRawQuiesceAll() async {
+  for (final w in _workers.values) {
+    if (w.state == 'registered') {
+      w.state = 'cancelled';
+      if (!w.exited.isCompleted) w.exited.complete();
+    } else if (w.state == 'running' || w.state == 'close_failed') {
+      w.stopRequested = true; // still before its gate: cancelled there
+    }
+  }
+  for (final w in _workers.values.toList()) {
+    if (w.state == 'running' || w.state == 'close_failed') {
+      await w.exited.future;
+    }
+  }
+  return {for (final w in _workers.values) '${w.id}': w.state};
+}
+
+/// SR patch P9/P10: each worker's state (for the exit observer's evidence).
+Map<String, String> srRawStates() => {
+  for (final w in _workers.values) '${w.id}': w.state,
+};
diff --git a/third_party/sqflite_common_ffi/lib/src/sr_raw_workers_web.dart b/third_party/sqflite_common_ffi/lib/src/sr_raw_workers_web.dart
new file mode 100644
index 00000000..ef28b785
--- /dev/null
+++ b/third_party/sqflite_common_ffi/lib/src/sr_raw_workers_web.dart
@@ -0,0 +1,25 @@
+// SR patch P7: raw workers are not supported on the web (no isolates there).
+Map<String, Object?> srRawRegister(String hostId) =>
+    throw UnsupportedError('sr_raw_unsupported');
+Future<Object?> srRawStart(
+  Map args, {
+  required bool Function(String path) refused,
+  required Object Function() quiescedError,
+}) => throw UnsupportedError('sr_raw_unsupported');
+Map<String, Object?> srRawSettle(Map args, String hostId) =>
+    throw UnsupportedError('sr_raw_unsupported');
+Future<Object?> srRawStop(Map args) =>
+    throw UnsupportedError('sr_raw_unsupported');
+void srRawForget(Map args) => throw UnsupportedError('sr_raw_unsupported');
+Map<String, Object?> srRawStats() =>
+    throw UnsupportedError('sr_raw_unsupported');
+
+/// SR patch P9: no raw workers on the web.
+void Function()? srRawChanged;
+int srRawLoad() => 0;
+
+/// SR patch P10: no raw workers on the web.
+Future<Map<String, String>> srRawQuiesceAll() async => const {};
+
+/// SR patch P9/P10: no raw workers on the web.
+Map<String, String> srRawStates() => const {};
```
