import 'package:sqflite/sqflite.dart';
import 'file_storage.dart';

final _drainHandlers = <Object, Future<void> Function(String)>{};

/// The native callback is per engine. Both long-lived app stores participate.
void onAppDatabaseDrain(Object owner, Future<void> Function(String) handler) {
  _drainHandlers[owner] = handler;
  DatabaseStorage.onDrain = (path) async {
    for (final drain in List.of(_drainHandlers.values)) {
      await drain(path);
    }
  };
}

/// Applies connection-local settings on every open, including independent
/// WorkManager engines, snapshot readers and duplicate rebuild publishers.
/// Keep journal mode at the call site: portable exports intentionally use DELETE.
const sqliteBusyTimeoutMs = 5000;

Future<Database> openAppDatabase(
  String path, {
  DatabaseFactory? factory,
  int? version,
  OnDatabaseConfigureFn? onConfigure,
  OnDatabaseCreateFn? onCreate,
  OnDatabaseVersionChangeFn? onUpgrade,
  bool readOnly = false,
  bool singleInstance = true,
  int busyTimeoutMs = sqliteBusyTimeoutMs,
}) => DatabaseStorage.open(
  factory ?? databaseFactory,
  path,
  options: OpenDatabaseOptions(
    version: version,
    readOnly: readOnly,
    singleInstance: singleInstance,
    onConfigure: (db) async {
      // Set this before WAL/schema work, which can itself need a lock. This
      // also runs for readOnly opens with our pinned sqflite_common version.
      await db.rawQuery('PRAGMA busy_timeout=$busyTimeoutMs');
      await onConfigure?.call(db);
    },
    onCreate: onCreate,
    onUpgrade: onUpgrade,
  ),
);
