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
| P6b | `lib/src/isolate_io.dart` `SrHelperSpawnObserver`, end of `createIsolate` | If the port server also implements `SrHelperSpawnObserver`, await its `srHelperSpawned(isolate, requestPort)` before returning the new helper (so before the first open). Errors leave the helper unobserved. | Astra 구현 방식 결정 2 / Reviewer(sol) b21-c97b3db0 P2: register the helper with an exit observer that outlives the spawning root, before any open. |

Full diff against upstream:

```diff
diff --git a/third_party/sqflite_common_ffi/lib/src/isolate_io.dart b/third_party/sqflite_common_ffi/lib/src/isolate_io.dart
index 623f1a72..ec3fb0c4 100644
--- a/third_party/sqflite_common_ffi/lib/src/isolate_io.dart
+++ b/third_party/sqflite_common_ffi/lib/src/isolate_io.dart
@@ -35,6 +35,14 @@ abstract class SqfliteFfiIsolatePortServer {
   bool unregisterPort();
 }
 
+/// SR patch P6b: a port server that also has the helpers it registers observed by something that outlives
+/// the spawning isolate. Called once for the helper [createIsolate] returns, before any request (so before
+/// the first open) is sent to it. A failure leaves the helper unobserved (its leases then need a receipt).
+abstract class SrHelperSpawnObserver {
+  /// Registers [helper] (whose request port is [requestPort]) with the observer.
+  Future<void> srHelperSpawned(Isolate helper, SendPort requestPort);
+}
+
 /// Sqflite isolate.
 class SqfliteIsolate {
   /// Sqflite isolate.
@@ -114,6 +122,14 @@ Future<SqfliteIsolate> createIsolate(
   // this lets us communicate with it. we’ll always use this port to
   // send it messages.
   var sendPort = (await ourFirstReceivePort.first) as SendPort;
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
@@ -126,6 +142,14 @@ Future<SqfliteIsolate> createIsolate(
     // The registered port was dead and has been unregistered, use ours.
     portServer.registerPort(sendPort);
   }
+  if (portServer is SrHelperSpawnObserver) {
+    try {
+      await (portServer as SrHelperSpawnObserver).srHelperSpawned(
+        spawnedIsolate,
+        sendPort,
+      );
+    } catch (_) {}
+  }
   return SqfliteIsolate(sendPort: sendPort);
 }
 
@@ -168,6 +192,10 @@ Future _isolate(List<dynamic> args) async {
     // devPrint('msg: $msg');
     // Handle message asynchronously
     unawaited(() async {
+      if (msg is Map && msg.containsKey('srControl')) {
+        srControl = (msg['srControl'] as List).cast<Object?>();
+        return;
+      }
       if (msg is Map) {
         var sendPort = msg['sendPort'];
 
diff --git a/third_party/sqflite_common_ffi/lib/src/sqflite_ffi_impl.dart b/third_party/sqflite_common_ffi/lib/src/sqflite_ffi_impl.dart
index d01cfada..60ed17be 100644
--- a/third_party/sqflite_common_ffi/lib/src/sqflite_ffi_impl.dart
+++ b/third_party/sqflite_common_ffi/lib/src/sqflite_ffi_impl.dart
@@ -1,4 +1,5 @@
 import 'dart:async';
+import 'dart:math' as math;
 import 'dart:typed_data';
 
 import 'package:path/path.dart';
@@ -13,6 +14,8 @@ import 'package:synchronized/synchronized.dart';
 import 'database_tracker.dart'
     if (dart.library.js_interop) 'database_tracker_web.dart';
 import 'import.dart';
+import 'sr_canonical_io.dart'
+    if (dart.library.js_interop) 'sr_canonical_web.dart';
 import 'sqflite_ffi_impl_io.dart'
     if (dart.library.js_interop) 'sqflite_ffi_impl_web.dart';
 
@@ -34,6 +37,46 @@ var ffiSingleInstanceDbs = <String?, SqfliteFfiDatabase>{};
 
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
+SqfliteFfiException _srQuiesced() => SqfliteFfiException(
+  code: 'sr_quiesced',
+  message: 'database is being closed for reclaim',
+);
+// ------------------------------------------------------------------------------------------------
+
 /// Ffi log level.
 int logLevel = sqfliteLogLevelNone;
 
@@ -134,6 +177,12 @@ class SqfliteFfiDatabase {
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
@@ -163,10 +212,18 @@ class SqfliteFfiDatabase {
   String toString() => toDebugMap().toString();
 
   /// Close the database.
+  ///
+  /// SR patch: every open cursor statement is closed first (otherwise sqlite3_close_v2 defers the
+  /// physical close and the file stays open). Normal close and reclaim close share this path.
   void close() {
+    if (_srClosed) return;
     _cancelQueuedHandlers();
+    for (final cursorId in _cursors.keys.toList()) {
+      _closeCursor(cursorId);
+    }
     logResult(result: 'Closing database $this');
     _ffiDb.close();
+    _srClosed = true;
   }
 
   List<Object?> _ffiArguments(List? sqlArguments) {
@@ -761,6 +818,7 @@ extension SqfliteFfiMethodCallHandler on FfiMethodCall {
 
   Future _wrapSqlHandler(Future Function(SqfliteFfiDatabase database) handler) {
     var database = getDatabaseOrThrow();
+    if (database._srQuiesced || database._srClosed) throw _srQuiesced();
 
     var transactionId = argumentsMap[paramTransactionId] as int?;
     return database.handleTransactionId(transactionId, () => handler(database));
@@ -780,6 +838,12 @@ extension SqfliteFfiMethodCallHandler on FfiMethodCall {
         return await _wrapGlobalHandler(handleOpenDatabase);
       case methodCloseDatabase:
         return await _wrapGlobalHandler(handleCloseDatabase);
+      case 'srHost':
+        return <String, Object?>{'hostId': srHostId};
+      case 'srControl':
+        return srControl;
+      case 'srQuiesceClose':
+        return await _wrapGlobalHandler(srHandleQuiesceClose);
 
       case methodQuery:
         return await _wrapSqlHandler(handleQuery);
@@ -828,14 +892,17 @@ extension SqfliteFfiMethodCallHandler on FfiMethodCall {
     var path = argumentsMap['path'] as String;
 
     Map wrapDbId(int id) {
-      return <String, Object?>{'id': id};
+      return <String, Object?>{'id': id, 'srHost': srHostId};
     }
 
     var singleInstance = (argumentsMap['singleInstance'] as bool?) ?? false;
     var readOnly = (argumentsMap['readOnly'] as bool?) ?? false;
+    if (_srQuiescedFamilies.any((f) => _srInFamily(path, f))) {
+      throw _srQuiesced();
+    }
     if (singleInstance) {
       var database = ffiSingleInstanceDbs[path];
-      if (database != null) {
+      if (database != null && !database._srClosed) {
         if (logLevel >= sqfliteLogLevelVerbose) {
           database.logResult(
             result: 'Reopening existing single database $database',
@@ -846,10 +913,13 @@ extension SqfliteFfiMethodCallHandler on FfiMethodCall {
     }
 
     common.CommonDatabase ffiDb;
+    _srPendingOpens++;
     try {
       ffiDb = await sqfliteFfiHandler.openPlatform(argumentsMap);
     } on common.SqliteException catch (e) {
       throw wrapSqlException(e, code: 'open_failed');
+    } finally {
+      _srPendingOpens--;
     }
 
     var id = ++_lastFfiId;
@@ -868,6 +938,60 @@ extension SqfliteFfiMethodCallHandler on FfiMethodCall {
     return wrapDbId(id);
   }
 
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
+    final targets = <SqfliteFfiDatabase>[
+      for (final db in ffiDbs.values)
+        if (!db._srClosed &&
+            (ids.contains(db.id) || _srInFamily(db.path, family)))
+          db,
+    ];
+    for (final db in targets) {
+      db._srQuiesced = true;
+    }
+    final closedNow = <int>[];
+    for (final db in targets) {
+      // Wait for a statement already running on this handle; queued SQL is cancelled by close().
+      await db._handlerLock.synchronized(() {
+        if (db.singleInstance && ffiSingleInstanceDbs[db.path] == db) {
+          ffiSingleInstanceDbs.remove(db.path);
+          tracker.markClosed(db._ffiDb);
+        }
+        db.close();
+      });
+      closedNow.add(db.id);
+    }
+    final status = <String, String>{
+      for (final id in ids)
+        '$id': closedNow.contains(id)
+            ? 'closed'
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
+      'pendingOpens': _srPendingOpens,
+    };
+    _srReceipts[operationId] = receipt;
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
```
