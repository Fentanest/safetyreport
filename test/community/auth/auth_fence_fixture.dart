import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../temp_store_cleanup.dart';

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
  bool _dirCreated = false;
  bool _storeOpened = false;

  /// Test hook: wrap the store's factory (e.g. a statement observer).
  DatabaseFactory? factory;

  /// 정리는 시험 파일의 tearDown이 [close]로 한다. 원래 순서(호스트 종료 등 파일
  /// 정리 → fixture 검증·DB 닫기 → 폴더 삭제)를 지키려고 여기서 `addTearDown`으로
  /// 등록하지 않는다(나중에 등록한 정리가 먼저 돌아 순서가 뒤집힌다). 파일 정리가
  /// 던져도 닫기·삭제까지 가게 하려면 [closeFenceAfter]를 쓴다. 이 함수가 중간에
  /// 실패하면 그 자리에서 닫고 지운 뒤 원래 오류를 다시 던진다.
  Future<void> open({bool seed = true}) async {
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('auth-fence-');
    _dirCreated = true;
    try {
      await _open(seed: seed);
    } catch (e, s) {
      _closed = true;
      await closeAndDeleteTempStore(
        _storeOpened ? store : null,
        dir,
        cause: CleanupFailure(e, s),
      );
      rethrow;
    }
  }

  Future<void> _open({required bool seed}) async {
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
      path: '${dir.path}/community.db',
      factory: factory ?? databaseFactoryFfi,
    );
    _storeOpened = true;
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

  /// 검증 → 잠금 채널 해제 → DB 닫기(캐시에서도 뺀다) → 폴더 삭제. 한 번만 돈다.
  /// 앞 단계가 실패해도 뒤 단계까지 하고, 오류는 원래 객체·스택 그대로 모두 낸다.
  /// 닫지 못한 DB가 남으면 폴더를 지우지 않고 그 사실을 오류에 담는다.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final failures = <CleanupFailure>[];
    try {
      expect(native.open, 0);
      expect(protection.open, 0);
      expect(latch, isNull);
    } catch (e, s) {
      failures.add(CleanupFailure(e, s));
    }
    try {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(AuthSessionWriterLatch.channel, null);
    } catch (e, s) {
      failures.add(CleanupFailure(e, s));
    }
    if (_dirCreated) {
      try {
        await closeAndDeleteTempStore(_storeOpened ? store : null, dir);
      } catch (e, s) {
        failures.add(CleanupFailure(e, s));
      }
    }
    throwCleanupFailures(_dirCreated ? dir.path : 'auth-fence', failures);
  }
}

/// 시험 파일의 tearDown에서 쓴다. [before](호스트 종료·바인딩 해제처럼 원래
/// `fixture.close()` 앞에 있던 정리)를 먼저 하고, 그것이 던져도 fixture의 검증·
/// DB 닫기·폴더 삭제를 이어서 한다. 순서는 원래와 같고 오류는 모두 낸다.
/// [fixture]는 tearDown 때 읽는다(setUp이 fixture를 만들기 전에 실패한 경우).
Future<void> closeFenceAfter(
  FenceFixture Function() fixture,
  FutureOr<void> Function() before,
) async {
  final failures = <CleanupFailure>[];
  try {
    await before();
  } catch (e, s) {
    failures.add(CleanupFailure(e, s));
  }
  try {
    await fixture().close();
  } catch (e, s) {
    failures.add(CleanupFailure(e, s));
  }
  throwCleanupFailures('fence fixture tearDown', failures);
}

Matcher waitCode(String code) =>
    isA<AuthFenceWait>().having((e) => e.code, 'code', code);
