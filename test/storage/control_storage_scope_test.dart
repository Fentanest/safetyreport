import 'dart:async';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
// ignore: implementation_imports, depend_on_referenced_packages
import 'package:sqflite_common/src/mixin/factory.dart';
// ignore: implementation_imports, depend_on_referenced_packages
import 'package:sqflite_common/src/factory_mixin.dart';
import 'package:app_file_storage/app_file_storage.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _ProbeFactory with SqfliteDatabaseFactoryMixin {
  _ProbeFactory(this.backend);
  final DatabaseFactory backend;
  int closes = 0;
  Future<void> Function(String)? before;
  @override
  Future<T> invokeMethod<T>(String method, [Object? arguments]) async {
    if (method == 'closeDatabase') closes++;
    await before?.call(method);
    return (backend as SqfliteInvokeHandler).invokeMethod<T>(method, arguments);
  }

  @override
  Future<String> getDatabasesPath() => backend.getDatabasesPath();
  @override
  Future<void> setDatabasesPath(String? path) =>
      backend.setDatabasesPath(path!);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  setUp(() async {
    sqfliteFfiInit();
    directory = await Directory.systemTemp.createTemp('control-related-');
  });
  tearDown(() async {
    await directory.delete(recursive: true);
  });
  Future<Database> open(String name) => DatabaseStorage.open(
    databaseFactoryFfi,
    '${directory.path}/$name.db',
    options: OpenDatabaseOptions(singleInstance: false),
  );

  test(
    'receipt follows actual manager close and lease release; reuse does no IO',
    () async {
      final scope = ControlStorageScope.create();
      final db = await scope.run(() => open('owned'));
      await scope.run(() => db.execute('CREATE TABLE probe(n INTEGER)'));
      expect(db.isOpen, isTrue);
      final ack = await scope.closeRelated();
      expect(db.isOpen, isFalse);
      expect(ack.belongsTo(scope), isTrue);
      expect(identical(await scope.closeRelated(), ack), isTrue);
      expect(ack.belongsTo(ControlStorageScope.create()), isFalse);
      expect(
        () => scope.run(() => open('late')),
        throwsA(isA<DatabaseStorageBusy>()),
      );
    },
  );

  test(
    'original raw action is registered before factory; sealing joins its real end',
    () async {
      final scope = ControlStorageScope.create();
      final entered = Completer<void>(), release = Completer<void>();
      final work = scope.run(() async {
        entered.complete();
        final db = await open('delayed');
        await release.future;
        await db.execute('CREATE TABLE committed(n INTEGER)');
      });
      await entered.future;
      var closed = false;
      final finish = scope.closeRelated().then((ack) {
        closed = true;
        return ack;
      });
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      release.complete();
      await work;
      expect((await finish).belongsTo(scope), isTrue);
    },
  );

  test(
    'independently opened shared handle is borrowed and stays open',
    () async {
      final db = await open('outside');
      final scope = ControlStorageScope.create();
      try {
        await scope.run(
          () => db.execute('CREATE TABLE independent(n INTEGER)'),
        );
        final ack = await scope.closeRelated();
        expect(ack.belongsTo(scope), isTrue);
        expect(db.isOpen, isTrue);
        await db.insert('independent', {'n': 1});
        expect(await db.query('independent'), hasLength(1));
      } finally {
        await db.close();
      }
    },
  );

  test(
    'synchronous factory failure settles source slot without a fake completion',
    () async {
      final scope = ControlStorageScope.create();
      final error = StateError('original');
      await expectLater(
        scope.run<void>(() => throw error),
        throwsA(same(error)),
      );
      expect((await scope.closeRelated()).belongsTo(scope), isTrue);
    },
  );
  test(
    'raw close ACK without original lease ACK remains pending; exact release retry closes once',
    () async {
      DatabaseStorage.debugNativeBridge = true;
      var seq = 0, fail = true;
      final live = <String>{};
      final factory = _ProbeFactory(databaseFactoryFfi);
      final scope = ControlStorageScope.create();
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(DatabaseStorage.channel, (call) async {
        final args = call.arguments as Map;
        switch (call.method) {
          case 'dbResolve':
            return {'path': args['path'], 'family': args['path']};
          case 'dbConnect':
            final token = 'connection-${++seq}';
            live.add(token);
            return token;
          case 'dbWrite':
            final token = 'write-${++seq}';
            live.add(token);
            return token;
          case 'dbCheck':
          case 'dbTag':
            return null;
          case 'dbRelease':
            final token = args['token'] as String;
            if (token.startsWith('connection-') && fail) {
              fail = false;
              throw PlatformException(code: 'FILE_STORAGE');
            }
            live.remove(token);
            return null;
          default:
            throw StateError('unexpected_storage_method');
        }
      });
      try {
        await scope.run(
          () => DatabaseStorage.open(
            factory,
            '${directory.path}/lease.db',
            options: OpenDatabaseOptions(singleInstance: false),
          ),
        );
        await expectLater(
          scope.closeRelated(),
          throwsA(isA<DatabaseStorageBusy>()),
        );
        expect(factory.closes, 1);
        expect(live.where((t) => t.startsWith('connection-')), hasLength(1));
        final ack = await scope.closeRelated();
        expect(ack.belongsTo(scope), isTrue);
        expect(live, isEmpty);
        expect(factory.closes, 1);
      } finally {
        DatabaseStorage.debugNativeBridge = false;
        messenger.setMockMethodCallHandler(DatabaseStorage.channel, null);
      }
    },
  );

  test(
    'an accepted borrower delays owner close; closing admission blocks a late borrower',
    () async {
      final scope = ControlStorageScope.create(),
          factory = _ProbeFactory(databaseFactoryFfi);
      final db = await scope.run(
        () => DatabaseStorage.open(
          factory,
          '${directory.path}/race.db',
          options: OpenDatabaseOptions(singleInstance: false),
        ),
      );
      final queryStarted = Completer<void>(), releaseQuery = Completer<void>();
      factory.before = (method) async {
        if (method == 'query') {
          queryStarted.complete();
          await releaseQuery.future;
        }
      };
      final query = db.rawQuery('SELECT 1');
      await queryStarted.future;
      await expectLater(
        scope.closeRelated(),
        throwsA(isA<DatabaseStorageBusy>()),
      );
      expect(factory.closes, 0);
      expect(db.isOpen, isTrue);
      releaseQuery.complete();
      await query;
      final dispatcher = (db as dynamic).factory as SqfliteInvokeHandler;
      final id = (db as dynamic).id as int;
      final closeStarted = Completer<void>(), releaseClose = Completer<void>();
      factory.before = (method) async {
        if (method == 'closeDatabase') {
          closeStarted.complete();
          await releaseClose.future;
        }
      };
      final finish = scope.closeRelated();
      await closeStarted.future;
      await expectLater(
        dispatcher.invokeMethod<dynamic>('query', {
          'id': id,
          'sql': 'SELECT 2',
          'arguments': <Object?>[],
        }),
        throwsA(isA<DatabaseStorageBusy>()),
      );
      releaseClose.complete();
      expect((await finish).belongsTo(scope), isTrue);
      expect(factory.closes, 1);
    },
  );
  test(
    'managed activity registers before raw start and a late captured callback starts nothing',
    () async {
      final scope = ControlStorageScope.create();
      final path = '${directory.path}/activity.db';
      await File(path).writeAsString('fixture');
      final entered = Completer<void>(), release = Completer<void>();
      late Future<void> raw;
      late Future<void> Function() lateStart;
      var bodies = 0;
      await scope.run(() async {
        raw = DatabaseStorage.readActivity(path, () async {
          entered.complete();
          await release.future;
          bodies++;
        });
        lateStart = Zone.current.bindCallback(
          () => DatabaseStorage.readActivity(path, () async {
            bodies++;
          }),
        );
      });
      await entered.future;
      var closed = false;
      final closing = scope.closeRelated().then((ack) {
        closed = true;
        return ack;
      });
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      release.complete();
      await raw;
      expect((await closing).belongsTo(scope), isTrue);
      expect(bodies, 1);
      expect(lateStart, throwsA(isA<DatabaseStorageBusy>()));
      expect(bodies, 1);
    },
  );
}
