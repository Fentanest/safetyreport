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

Full diff against upstream:

```diff
diff --git a/third_party/sqflite_common_ffi/lib/src/isolate_io.dart b/third_party/sqflite_common_ffi/lib/src/isolate_io.dart
index 623f1a72..2fff7060 100644
--- a/third_party/sqflite_common_ffi/lib/src/isolate_io.dart
+++ b/third_party/sqflite_common_ffi/lib/src/isolate_io.dart
@@ -114,6 +114,14 @@ Future<SqfliteIsolate> createIsolate(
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
@@ -168,6 +176,10 @@ Future _isolate(List<dynamic> args) async {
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
index d01cfada..7e02496e 100644
--- a/third_party/sqflite_common_ffi/lib/src/sqflite_ffi_impl.dart
+++ b/third_party/sqflite_common_ffi/lib/src/sqflite_ffi_impl.dart
@@ -1,4 +1,5 @@
 import 'dart:async';
+import 'dart:math' as math;
 import 'dart:typed_data';
 
 import 'package:path/path.dart';
@@ -34,6 +35,43 @@ var ffiSingleInstanceDbs = <String?, SqfliteFfiDatabase>{};
 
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
+bool _srInFamily(String? path, String family) {
+  if (path == null) return false;
+  if (path == family) return true;
+  return dirname(path) == dirname(family) &&
+      basename(path).startsWith('${basename(family)}.');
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
 
@@ -134,6 +172,12 @@ class SqfliteFfiDatabase {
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
@@ -163,10 +207,18 @@ class SqfliteFfiDatabase {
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
@@ -761,6 +813,7 @@ extension SqfliteFfiMethodCallHandler on FfiMethodCall {
 
   Future _wrapSqlHandler(Future Function(SqfliteFfiDatabase database) handler) {
     var database = getDatabaseOrThrow();
+    if (database._srQuiesced || database._srClosed) throw _srQuiesced();
 
     var transactionId = argumentsMap[paramTransactionId] as int?;
     return database.handleTransactionId(transactionId, () => handler(database));
@@ -780,6 +833,12 @@ extension SqfliteFfiMethodCallHandler on FfiMethodCall {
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
@@ -828,14 +887,17 @@ extension SqfliteFfiMethodCallHandler on FfiMethodCall {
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
@@ -846,10 +908,13 @@ extension SqfliteFfiMethodCallHandler on FfiMethodCall {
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
@@ -868,6 +933,60 @@ extension SqfliteFfiMethodCallHandler on FfiMethodCall {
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
```
