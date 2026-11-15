import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/worker_finish.dart';
import 'package:safetyreport/services/background_login_check.dart';
import 'package:safetyreport/services/app_storage_paths.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/campaign/control/control_ledger.dart';
import 'package:safetyreport/community/campaign/control/control_ports.dart';
import 'package:safetyreport/community/campaign/control/control_types.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/local_database_exchange.dart';

class _Owner implements ProcessLifeLock {
  _Owner(this.ok);
  final bool ok;
  @override
  Future<bool> tryAcquire() async => ok;
}

class _BadCloseDb extends Fake implements Database {
  @override
  Future<List<Map<String, Object?>>> rawQuery(
    String sql, [
    List<Object?>? args,
  ]) async => throw const FormatException('corrupt');
  @override
  Future<void> close() async =>
      throw const FileSystemException('close not acknowledged');
}

class _Factory extends Fake implements DatabaseFactory {
  int opens = 0;
  @override
  Future<Database> openDatabase(
    String path, {
    OpenDatabaseOptions? options,
  }) async {
    opens++;
    return _BadCloseDb();
  }
}

class _PublicDirectory extends Fake implements Directory {
  _PublicDirectory(this.path, this.created);
  @override
  final String path;
  final List<String> created;
  @override
  bool existsSync() => created.contains(path);
  @override
  void createSync({bool recursive = false}) {
    created.add(path);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('c2-p3-');
    OwnershipBroker.resetEngineForTest();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });
  test(
    'finish is attempted after close error; owned pending closes without forging completion proof',
    () async {
      final events = <String>[];
      await finishWorkerAfterDbClose(
        () async {
          events.add('finish');
        },
        closeDatabase: () async {
          events.add('close');
          throw StateError('close');
        },
      );
      expect(events, ['close', 'finish']);
      const channel = MethodChannel('c2-p3-finish');
      final sent = <Object?>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        sent.add(call.arguments);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final broker = OwnershipBroker.engine;
      final session = broker.bindWorkerSession(WorkerMode.legacy)!;
      var closes = 0;
      await sendWorkerFinish(
        channel,
        session,
        const OwnedPending('legacy_no_proof'),
        closeDatabase: () async {
          closes++;
          throw StateError('close');
        },
      );
      expect(closes, 1);
      expect(sent, isEmpty);
      await sendWorkerFinish(
        channel,
        session,
        OwnedTerminal('deferred', broker.completionProof(session)!),
        closeDatabase: () async {
          closes++;
          throw StateError('close');
        },
      );
      expect(closes, 2);
      expect(sent, hasLength(1));
    },
  );
  test(
    'only unused private attempts are removed, live attempt blocks another, completion removes own copy',
    () async {
      final private = Directory('${root.path}/account');
      final a = await AccountRecoveryFiles.beginAttempt(rootOverride: private);
      await PrivateFiles.writeText(a.file, 'first');
      await expectLater(
        AccountRecoveryFiles.beginAttempt(rootOverride: private),
        throwsStateError,
      );
      expect(a.file.readAsStringSync(), 'first');
      await a.close();
      final b = await AccountRecoveryFiles.beginAttempt(rootOverride: private);
      expect(a.file.existsSync(), isFalse);
      await PrivateFiles.writeText(b.file, 'second');
      expect(private.listSync().whereType<Directory>(), hasLength(1));
      final legacy = File('${root.path}/old-public.db')
        ..writeAsStringSync('keep');
      await AccountRecoveryFiles.removeCompleted(legacy, rootOverride: private);
      expect(legacy.readAsStringSync(), 'keep');
      await AccountRecoveryFiles.removeCompleted(b.file, rootOverride: private);
      await b.close();
      expect(b.file.existsSync(), isFalse);
    },
  );
  test(
    'exportsRoot retains create-on-request contract; read descriptors do not create',
    () async {
      final created = <String>[];
      IOOverrides.runZoned(() {
        expect(AppStoragePaths.exportRootsForReading, hasLength(2));
        expect(created, isEmpty);
        final d = AppStoragePaths.exportsRoot();
        expect(d.path, contains('/Documents/mysafetyreport'));
        expect(created, [d.path]);
      }, createDirectory: (path) => _PublicDirectory(path, created));
    },
  );
  test(
    'boot maps owner denial to Cold and unknown close/manifest state to Fault without fresh open',
    () async {
      final path = '${root.path}/control.db';
      final file = File(path)..writeAsStringSync('preserve');
      final env = ControlEnv(
        monoMs: () => 1,
        wallMs: () => 42,
        newId: () => '11111111-1111-4111-8111-111111111111',
      );
      final factory = _Factory();
      final cold = await CampaignControlLedger.boot(
        path: path,
        factory: factory,
        lock: _Owner(false),
        env: env,
      );
      expect(cold.currentHealth, ControlHealth.cold);
      expect(factory.opens, 0);
      final fault = await CampaignControlLedger.boot(
        path: path,
        factory: factory,
        lock: _Owner(true),
        env: env,
      );
      expect(fault.currentHealth, ControlHealth.fault);
      expect(factory.opens, 1);
      expect(file.readAsStringSync(), 'preserve');
      final malformed = File(
        '$path.quarantine-11111111-1111-4111-8111-111111111111.manifest.json.new',
      )..writeAsStringSync('half');
      final blocked = await CampaignControlLedger.boot(
        path: path,
        factory: factory,
        lock: _Owner(true),
        env: env,
      );
      expect(blocked.currentHealth, ControlHealth.fault);
      expect(factory.opens, 1);
      expect(malformed.readAsStringSync(), 'half');
    },
  );
  test(
    'publish rejects nonempty WAL before making a byte backup or rotating dataset',
    () async {
      final path = '${root.path}/standalone_reports.db';
      final input = File('${root.path}/input.db')..writeAsStringSync('new');
      File(path).writeAsStringSync('old');
      File('$path-wal').writeAsStringSync('uncheckpointed');
      final store = await CommunityStore.open(scopeRoot: '${'${root.path}/community.db'}.scope', 
        path: '${root.path}/community.db',
      );
      try {
        final dataset = await store.localDatasetId();
        var committed = false;
        await expectLater(
          LocalDatabaseExchange.publish(
            destination: path,
            prepared: input.path,
            reason: 'fixture',
            store: store,
            commit: () async {
              committed = true;
            },
          ),
          throwsStateError,
        );
        expect(committed, isFalse);
        expect(await store.localDatasetId(), dataset);
        expect(
          root.listSync().where((e) => e.path.contains('exchange-good')),
          isEmpty,
        );
      } finally {
        await CommunityStore.closeForTest(store.path);
      }
    },
  );
  test(
    'C4 account-only root cleanup requires its exact ownership marker',
    () async {
      final private = Directory('${root.path}/account-only');
      final unknown = await AccountRecoveryFiles.reserve(rootOverride: private);
      await PrivateFiles.writeText(unknown, 'other feature must survive');
      await AccountRecoveryFiles.removeCompleted(
        unknown,
        rootOverride: private,
      );
      expect(unknown.readAsStringSync(), 'other feature must survive');
      final a = await AccountRecoveryFiles.beginAttempt(rootOverride: private);
      await PrivateFiles.writeText(a.file, 'own');
      await a.close();
      final b = await AccountRecoveryFiles.beginAttempt(rootOverride: private);
      expect(a.file.existsSync(), isFalse);
      expect(unknown.existsSync(), isTrue);
      final marker = File(
        '${b.file.parent.path}/${AccountRecoveryFiles.ownerMarker}',
      );
      await PrivateFiles.writeText(
        marker,
        '{"format_version":1,"purpose":"other","directory":"bad"}',
      );
      await PrivateFiles.writeText(b.file, 'unproven');
      await b.close();
      await AccountRecoveryFiles.removeCompleted(b.file, rootOverride: private);
      expect(b.file.readAsStringSync(), 'unproven');
      expect(unknown.existsSync(), isTrue);
    },
  );
}
