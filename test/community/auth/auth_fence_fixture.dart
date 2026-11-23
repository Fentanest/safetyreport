import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class WritePort implements AuthNativeWritePort {
  WritePort({this.process = 'process-1', this.uuid = 'db-1'});
  String process, uuid;
  int begin = 0, enter = 0, end = 0, open = 0;
  bool stop = false, replay = false;
  final events = <String>[];
  @override
  AuthExecutionIdentity get identity => AuthExecutionIdentity(
    ledgerEpoch: 'ledger',
    processEpoch: process,
    engineId: 'engine',
    handle: 'unit',
    dbUuid: uuid,
  );
  final List<AuthDbObservation> dbObservations = [];
  @override
  Future<void> observeDbIdentity(AuthDbObservation observation) async {
    expect(AuthCommitFence.sqlActive, isFalse);
    expect(observation.belongsTo(this), isTrue);
    dbObservations.add(observation);
  }

  @override
  Future<AuthPermitReservation> beginWrite() async {
    AuthCommitFence.requireOutsideSql();
    begin++;
    events.add('begin');
    return AuthPermitReservation(
      permitId: 'permit-$begin',
      execution: identity,
      granted: !stop,
    );
  }

  @override
  Future<AuthPermitEntry> enterWrite(String permitId) async {
    AuthCommitFence.requireOutsideSql();
    enter++;
    events.add('enter');
    if (!stop && !replay) open++;
    return AuthPermitEntry(
      permitId: permitId,
      execution: identity,
      grant: stop
          ? AuthNativeGrant.denied
          : replay
          ? AuthNativeGrant.observed
          : AuthNativeGrant.firstExecution,
      replayed: replay,
    );
  }

  @override
  Future<T> runActual<T>(String permitId, Future<T> Function() start) =>
      Future<T>.sync(start);

  @override
  Future<void> actualTxnEnd(String permitId) async {
    AuthCommitFence.requireOutsideSql();
    end++;
    open--;
    events.add('end');
  }
}

class ProtectionPort implements AuthTransitionProtectionPort {
  @override
  Future<T> runOwnedSource<T>(Future<T> Function() body) =>
      Future<T>.sync(body);
  int open = 0, enters = 0, ends = 0, releases = 0;
  bool deny = false, strict = true;
  final events = <String>[];
  @override
  Future<T> runActual<T>(
    AuthProtectedGrant grant,
    Future<T> Function() start,
  ) => Future<T>.sync(start);
  @override
  Future<AuthProtectedGrant> enterProtection(
    String dbUuid,
    AuthProtectionKind kind,
    String requestId,
  ) async {
    AuthCommitFence.requireOutsideSql();
    enters++;
    if (!deny) open++;
    events.add('protected');
    return AuthProtectedGrant(
      permitId: 'protected-$enters',
      dbUuid: dbUuid,
      ledgerEpoch: 'ledger',
      processEpoch: 'process',
      engineId: 'engine',
      barrierId: 'barrier',
      ownerId: 'owner',
      barrierGeneration: 1,
      kind: kind,
      drain: strict
          ? AuthDrainEvidence.drained
          : AuthDrainEvidence.drainedFenced,
      grant: deny ? AuthNativeGrant.denied : AuthNativeGrant.firstExecution,
    );
  }

  @override
  Future<void> actualProtectedEnd(AuthProtectedGrant grant) async {
    AuthCommitFence.requireOutsideSql();
    ends++;
    open--;
    events.add('protected-end');
  }

  @override
  Future<void> releaseBarrier(AuthProtectedGrant grant) async {
    AuthCommitFence.requireOutsideSql();
    releases++;
    events.add('barrier-end');
  }
}

class FenceFixture {
  late Directory dir;
  late CommunityStore store;
  late AuthCommitFence fence;
  final native = WritePort();
  final protection = ProtectionPort();
  late AuthTransitionController controller;
  ExternalAuthSession? session = const ExternalAuthSession(
    ownerId: 'A',
    loginInstance: 'A-1',
    usable: true,
  );
  String? latch;
  int latchAcquire = 0, latchRelease = 0, effects = 0;
  bool _closed = false;

  /// Test hook: wrap the store's factory (e.g. a statement observer).
  DatabaseFactory? factory;
  Future<void> open({bool seed = true}) async {
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('auth-fence-');
    // 만든 자리에서 바로 등록한다: tearDown이 닫기에 닿기 전에 던져도 폴더는 지워진다.
    // close()는 _closed로 한 번만 실행된다.
    addTearDown(close);
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
      path: '${dir.path}/community.db',
      factory: factory ?? databaseFactoryFfi,
    );
    fence = AuthCommitFence(store: store, dbUuid: 'db-1');
    await store.setMeta('db_incarnation', 'db-1');
    await store.db.execute('CREATE TABLE probe(k TEXT PRIMARY KEY,v TEXT)');
    if (seed) await seedAuthority();
    controller = AuthTransitionController(fence: fence, protection: protection);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AuthSessionWriterLatch.channel, (call) async {
          AuthCommitFence.requireOutsideSql();
          final id = (call.arguments as Map)['lease_id'] as String;
          if (call.method == 'authLockSessionAcquire') {
            latchAcquire++;
            if (latch != null && latch != id) return false;
            latch = id;
            return true;
          }
          if (call.method == 'authLockSessionRelease') {
            expect(latch, id);
            latchRelease++;
            latch = null;
            return null;
          }
          throw MissingPluginException();
        });
  }

  Future<void> seedAuthority({
    int g = 1,
    String owner = 'A',
    String login = 'A-1',
  }) async {
    await store.db.execute(AuthCommitFence.schema);
    await store.db.insert('auth_authority', {
      'id': 1,
      'format_version': 1,
      'db_incarnation': 'db-1',
      'auth_generation': g,
      'phase': 'stable',
      'owner_id': owner,
      'login_instance': login,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<ExternalAuthSession?> readSession() async {
    AuthCommitFence.requireOutsideSql();
    return session;
  }

  Future<AuthTicket> ticket(AuthExecutionContext execution) =>
      fence.captureTicket(readSession: readSession, execution: execution);
  Future<void> put(Transaction tx, String key) async {
    await tx.insert('probe', {'k': key, 'v': '1'});
  }

  Future<List<String>> get keys async =>
      (await store.db.query('probe')).map((r) => r['k'] as String).toList();
  Future<AuthTransitionResult> change(
    AuthTransitionTarget target, {
    Future<void> Function(AuthTransitionCapability)? effect,
    AuthTransitionRequest? request,
  }) async {
    final r = request ?? await controller.prepare(target);
    return controller.run(
      r,
      effect: (cap) async {
        effects++;
        if (effect != null) await effect(cap);
        session = target.phase == AuthPhase.loggedOut
            ? null
            : ExternalAuthSession(
                ownerId: target.ownerId,
                loginInstance: target.loginInstance,
                usable: target.phase == AuthPhase.stable,
              );
      },
      readSession: readSession,
    );
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    // open()이 store를 만들기 전에 실패했으면 닫을 DB가 없다.
    String? dbPath;
    try {
      dbPath = store.db.path;
    } catch (_) {
      dbPath = null;
    }
    Object? firstError;
    StackTrace? firstStack;

    // 검증·닫기 중 어디에서 오류가 나도 폴더 삭제까지 닿게 try/finally 구조로 묶고,
    // 원래 오류를 삼키지 않고 삭제를 시도한 뒤 그대로 다시 던진다.
    try {
      expect(native.open, 0);
      expect(protection.open, 0);
      expect(latch, isNull);
    } catch (e, s) {
      firstError = e;
      firstStack = s;
    }
    try {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(AuthSessionWriterLatch.channel, null);
    } catch (e, s) {
      firstError ??= e;
      firstStack ??= s;
    }
    try {
      if (dbPath != null) await CommunityStore.closeForTest(dbPath);
    } catch (e, s) {
      firstError ??= e;
      firstStack ??= s;
    }
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (e, s) {
      firstError ??= e;
      firstStack ??= s;
    }
    if (firstError != null) Error.throwWithStackTrace(firstError, firstStack!);
  }
}

Matcher waitCode(String code) =>
    isA<AuthFenceWait>().having((e) => e.code, 'code', code);
