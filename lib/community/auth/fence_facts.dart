import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:sqflite/sqflite.dart';

/// Same-instant window for fence reads (upload cost fix S1, D310).
///
/// The fence rules (`requireAuthInTx`, `_requireOriginal`, `checkOwnership`,
/// participation scope, …) are NOT changed: they run the same comparisons in
/// the same order and throw the same errors. Only their reads go through
/// [rows]: inside an open window for the SAME executor, the first read of a
/// fact runs its original SQL and later reads of that fact in the window get
/// an unmodifiable copy of those rows.
///
/// A window is opened only around code that does not write with that executor
/// (the start and end checks of one exclusive write transaction, a read
/// transaction, or a non-transaction pre-check). Inside an exclusive write
/// transaction nobody else can write and the same connection is serialized,
/// so the same read returns the same rows within the window.
///
/// Conditions (design v3 §V3-3):
/// 1. a window is closed when its body ends; a callback that later runs in its
///    zone reads directly (never from a closed window);
/// 2. writes inside an open window are a bug (tests watch [debugInOpenWindow]);
/// 3. an inner window never uses an outer window's memory;
/// 4. a failed read is not remembered;
/// 5. returned rows are unmodifiable copies keeping column order and types;
/// 6. lease `until > ?` keeps SQLite's comparison (TEXT affinity: text by
///    bytes, a BLOB is greater than any text, NULL is never greater).
final class FenceFacts {
  FenceFacts._(this._executor);

  final DatabaseExecutor _executor;
  bool _closed = false;
  final Map<String, List<Map<String, Object?>>> _rows = {};

  static final Object _zoneKey = Object();

  /// Test only: run every fence read directly (the behaviour before S1).
  @visibleForTesting
  static bool debugDisabled = false;

  /// Test only: cost counters (windows opened; fence reads run in a window,
  /// answered from a window, run outside any window).
  @visibleForTesting
  static int debugWindows = 0, debugMisses = 0, debugHits = 0, debugDirect = 0;

  /// Test only: true while code runs in an open window (any executor).
  @visibleForTesting
  static bool get debugInOpenWindow {
    final facts = Zone.current[_zoneKey];
    return facts is FenceFacts && !facts._closed;
  }

  /// Runs [body] with a new window for [executor].
  static Future<T> window<T>(
    DatabaseExecutor executor,
    Future<T> Function() body,
  ) async {
    if (debugDisabled) return body();
    debugWindows++;
    final facts = FenceFacts._(executor);
    try {
      return await runZoned(body, zoneValues: {_zoneKey: facts});
    } finally {
      facts._closed = true;
    }
  }

  static FenceFacts? _open(DatabaseExecutor executor) {
    final facts = Zone.current[_zoneKey];
    return facts is FenceFacts &&
            !facts._closed &&
            identical(facts._executor, executor)
        ? facts
        : null;
  }

  /// One fence read identified by [key] (the same key must always mean the
  /// same SQL with the same arguments).
  static Future<List<Map<String, Object?>>> rows(
    DatabaseExecutor executor,
    String key,
    Future<List<Map<String, Object?>>> Function() read,
  ) async {
    final facts = _open(executor);
    if (facts == null) {
      debugDirect++;
      return read();
    }
    final remembered = facts._rows[key];
    if (remembered != null) {
      debugHits++;
      return remembered;
    }
    debugMisses++;
    final fresh = await read(); // a failure propagates and is not remembered
    final frozen = List<Map<String, Object?>>.unmodifiable([
      for (final row in fresh) Map<String, Object?>.unmodifiable(row),
    ]);
    if (!facts._closed) facts._rows[key] = frozen;
    return frozen;
  }

  /// `SELECT * FROM leases WHERE name=? AND owner=? AND until>?` with the
  /// lease row read once per window and [now] compared at every use.
  static Future<List<Map<String, Object?>>> leasesOwnedUntilAfter(
    DatabaseExecutor executor,
    String name,
    String owner,
    String now,
  ) async {
    if (_open(executor) == null) {
      return executor.query(
        'leases',
        where: 'name=? AND owner=? AND until>?',
        whereArgs: [name, owner, now],
      );
    }
    final all = await rows(
      executor,
      'leases*:$name',
      () => executor.query('leases', where: 'name=?', whereArgs: [name]),
    );
    return List<Map<String, Object?>>.unmodifiable([
      for (final row in all)
        if (_textEquals(row['owner'], owner) &&
            sqliteGreaterThanText(row['until'], now))
          row,
    ]);
  }

  /// `SELECT * FROM context WHERE id=1 AND state='active'`, derived from the
  /// remembered `SELECT * FROM context WHERE id=1`.
  static Future<List<Map<String, Object?>>> activeContextRows(
    DatabaseExecutor executor,
  ) async {
    if (_open(executor) == null) {
      return executor.query('context', where: "id=1 AND state='active'");
    }
    final all = await contextRows(executor);
    return List<Map<String, Object?>>.unmodifiable([
      for (final row in all)
        if (_textEquals(row['state'], 'active')) row,
    ]);
  }

  /// `SELECT * FROM context WHERE id=1`.
  static Future<List<Map<String, Object?>>> contextRows(
    DatabaseExecutor executor,
  ) => rows(
    executor,
    'context',
    () => executor.rawQuery('SELECT * FROM context WHERE id=1'),
  );

  /// `SELECT value FROM meta WHERE key=?`.
  static Future<List<Map<String, Object?>>> metaRows(
    DatabaseExecutor executor,
    String key,
  ) => rows(
    executor,
    'meta:$key',
    () => executor.rawQuery('SELECT value FROM meta WHERE key=?', [key]),
  );

  static bool _textEquals(Object? stored, String text) =>
      stored is String && stored == text;

  /// SQLite `stored > text` for a column with TEXT affinity: text compares by
  /// bytes (BINARY collation), a BLOB sorts after every text, NULL and
  /// numbers are never greater than text.
  static bool sqliteGreaterThanText(Object? stored, String text) {
    if (stored is String) return _compareUtf8(stored, text) > 0;
    if (stored is Uint8List) return true;
    return false;
  }

  static int _compareUtf8(String a, String b) {
    // BINARY collation compares UTF-8 bytes; code-unit order differs only for
    // surrogate pairs, so compare runes.
    final ra = a.runes.iterator, rb = b.runes.iterator;
    while (true) {
      final ha = ra.moveNext(), hb = rb.moveNext();
      if (!ha || !hb) return ha == hb ? 0 : (ha ? 1 : -1);
      if (ra.current != rb.current) return ra.current < rb.current ? -1 : 1;
    }
  }
}
