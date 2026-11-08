// M1f 제어 원장 참조 구현 (정본: .team/reports/m1f-core-astra.md).
//
// community.db 밖의 별도 SQLite(원장)에 barrier·참가자·permit·intent·delivery·
// operation_receipt를 둔다. 모든 변경 연산은 짧은 단일 원장 transaction이며
// requestId별 operation_receipt로 G4(재호출=저장 결과, 새 실행권 0)를 지킨다.
// 원장 쓰기 실패는 health=Fault로 고정하고 같은 프로세스에서 복권하지 않는다.
library;

import '../../../services/file_storage.dart';

import 'package:sqflite/sqflite.dart';

import 'control_plan.dart';
import 'control_ports.dart';
import 'control_types.dart';

const _schemaVersion = 1;

class _LedgerFailure implements Exception {
  const _LedgerFailure(this.code);
  final String code;
}

const _ddl = [
  '''CREATE TABLE control(singleton INTEGER PRIMARY KEY CHECK(singleton=1),
 schema_version INTEGER NOT NULL, ledger_epoch TEXT NOT NULL, next_seq INTEGER NOT NULL,
 process_epoch TEXT NOT NULL, health TEXT NOT NULL, bound_db_uuid TEXT,
 reset_state TEXT NOT NULL, active_driver_handle TEXT, planner_handle TEXT,
 current_intent_id TEXT, evaluation_req_seq INTEGER NOT NULL, evaluation_done_seq INTEGER NOT NULL,
 evaluation_due_ms INTEGER, control_retry_count INTEGER NOT NULL, next_barrier_gen INTEGER NOT NULL,
 next_row INTEGER NOT NULL, reset_target_uuid TEXT)''',
  '''CREATE TABLE barrier(id TEXT PRIMARY KEY, request_id TEXT UNIQUE NOT NULL, owner_id TEXT NOT NULL,
 process_epoch TEXT NOT NULL, generation INTEGER NOT NULL, state TEXT NOT NULL, deadline_mono_ms INTEGER NOT NULL)''',
  '''CREATE TABLE participant(handle TEXT PRIMARY KEY, start_request_id TEXT UNIQUE NOT NULL,
 process_epoch TEXT NOT NULL, engine_id TEXT NOT NULL, db_uuid TEXT NOT NULL, parent_handle TEXT,
 unit TEXT NOT NULL, state TEXT NOT NULL, covered INTEGER NOT NULL, end_reason TEXT, is_driver INTEGER NOT NULL DEFAULT 0)''',
  '''CREATE TABLE permit(id TEXT PRIMARY KEY, request_id TEXT UNIQUE NOT NULL, holder_handle TEXT, barrier_id TEXT,
 kind TEXT NOT NULL, db_uuid TEXT NOT NULL, state TEXT NOT NULL, result TEXT)''',
  '''CREATE TABLE intent(id TEXT PRIMARY KEY, semantic TEXT NOT NULL, abs_due_ms INTEGER, constraints_digest TEXT NOT NULL,
 db_uuid TEXT NOT NULL, state TEXT NOT NULL, creation_reason TEXT NOT NULL, canonical_payload_digest TEXT NOT NULL)''',
  '''CREATE TABLE delivery(seq INTEGER NOT NULL, epoch TEXT NOT NULL, intent_id TEXT NOT NULL,
 request_uuid TEXT UNIQUE NOT NULL, unique_name TEXT UNIQUE NOT NULL, driver_handle TEXT,
 state TEXT NOT NULL, wm_completed_ms INTEGER, finish_reason TEXT, retry_at_ms INTEGER,
 PRIMARY KEY(epoch, seq))''',
  '''CREATE TABLE operation_receipt(request_id TEXT PRIMARY KEY, kind TEXT NOT NULL, process_epoch TEXT NOT NULL,
 engine_id TEXT, state TEXT NOT NULL, result_ref TEXT NOT NULL)''',
  '''CREATE TABLE unit_retry(db_uuid TEXT NOT NULL, unit TEXT NOT NULL, work_identity TEXT NOT NULL,
 no_progress_count INTEGER NOT NULL, retry_at_ms INTEGER, last_outcome_id TEXT,
 PRIMARY KEY(db_uuid, unit, work_identity))''',
];

/// 참조 구현이 기대하는 주입 시계·ID.
class ControlEnv {
  ControlEnv({
    required this.monoMs,
    required this.wallMs,
    required this.newId,
    this.engineId = 'engine-1',
  });
  final int Function() monoMs;
  final int Function() wallMs;
  final String Function() newId;
  final String engineId;
}

abstract class CampaignControlPort {
  Future<Res> reserveUnit({
    required String requestId,
    required String unit,
    required String dbUuid,
    String? parentHandle,
    bool covered = true,
  });
  Future<Res> enterUnit(String handle, String requestId);
  Future<Res> end(String handle, String requestId, {bool resourcesDone = true});
  Future<Res> beginWrite(String handle, String requestId);
  Future<Res> enterWrite(String permitId, String requestId);
  Future<Res> actualTxnEnd(String permitId, String requestId);

  /// enter 전 permit 취소(Granted → Closed).
  Future<Res> abandonWrite(String permitId, String requestId);

  /// driver 종료(계획 없이). outcome: completed | failure | stopped | incomplete.
  Future<Res> finishDriverWithoutPlanIfStillLive(
    String handle,
    String outcome,
    String eventId,
    String dbUuid, {
    bool resourcesDone = true,
    Object? proof,
  });
}

class CampaignControlLedger implements CampaignControlPort {
  CampaignControlLedger._(this._db, this.env, this.config, this.health);

  Database? _db;
  final ControlEnv env;
  final ControlConfig config;
  ControlHealth health;
  bool _faulted = false;

  ControlHealth get currentHealth => _faulted ? ControlHealth.fault : health;
  Database get database => _db!;

  // ---------------------------------------------------------------- Boot

  /// 수명 lock을 확보하지 못하면 Cold(Unavailable)이며 원장을 건드리지 않는다.
  /// 정상 원장이면 이전 process_epoch의 의무를 실제 종료 증거(lock)로 정리한다.
  /// 원장이 없거나 손상이면 lock 확보 뒤에만 새 ledger_epoch로 만든다.
  static Future<CampaignControlLedger> boot({
    required String path,
    required DatabaseFactory factory,
    required ProcessLifeLock lock,
    required ControlEnv env,
    ControlConfig config = const ControlConfig(),
    bool recoverBoundOnBoot = false,
  }) async {
    try {
      return await _boot(path:path,factory:factory,lock:lock,env:env,config:config,recoverBoundOnBoot:recoverBoundOnBoot);
    } catch (_) {
      // Unknown owner/close/manifest/storage state never creates a fresh ledger.
      return CampaignControlLedger._(null,env,config,ControlHealth.fault).._faulted=true;
    }
  }

  static Future<CampaignControlLedger> _boot({
    required String path,
    required DatabaseFactory factory,
    required ProcessLifeLock lock,
    required ControlEnv env,
    ControlConfig config = const ControlConfig(),
    // Native parity (CampaignLedger.kt init): a NEW process is always Recovering, even with a bound DB,
    // until bootstrapDbVerified. The default keeps the historical reference behavior (bound -> ready).
    bool recoverBoundOnBoot = false,
  }) async {
    if (!await lock.tryAcquire()) {
      return CampaignControlLedger._(null, env, config, ControlHealth.cold);
    }
    await DatabaseQuarantine.beforeOpen(path, owner: lock.tryAcquire);
    Database? db;
    var fresh = false;
    try {
      db = await factory.openDatabase(path);
      final tables = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND name='control'",
      );
      if (tables.isEmpty) {
        fresh = true;
      } else {
        final ctl = await db.query('control');
        if (ctl.length != 1 || ctl.single['schema_version'] != _schemaVersion) {
          throw StateError('ledger_unreadable');
        }
        final ok = await db.rawQuery('PRAGMA integrity_check');
        if (ok.first.values.first != 'ok') throw StateError('ledger_corrupt');
      }
    } catch (_) {
      // 손상: 이전 원장은 격리 보존하고 새 epoch로 만든다 (lock 확보 증거 있음).
      await db?.close();
      await DatabaseQuarantine.quarantine(
        path,
        timestamp: env.wallMs(),
        owner: lock.tryAcquire,
      );
      db = await factory.openDatabase(path);
      fresh = true;
    }
    final ledger = CampaignControlLedger._(db, env, config, ControlHealth.recovering);
    await ledger._recover(fresh: fresh);
    // 최초 DB UUID 생성/조회는 Recovering의 독점 bootstrap이다: 바인딩 전에는
    // 입장·Drained·업무 진입이 없다 (정본 §2.1, T43).
    final bound = (await ledger._db!.query('control')).single['bound_db_uuid'];
    ledger.health = (bound == null || recoverBoundOnBoot)
        ? ControlHealth.recovering
        : ControlHealth.ready;
    return ledger;
  }

  Future<void> _recover({required bool fresh}) async {
    await _db!.transaction((tx) async {
      final epoch = env.newId();
      if (fresh) {
        for (final ddl in _ddl) {
          await tx.execute(ddl);
        }
        await tx.insert('control', {
          'singleton': 1,
          'schema_version': _schemaVersion,
          'ledger_epoch': env.newId(),
          'next_seq': 1,
          'process_epoch': epoch,
          'health': 'ready',
          'reset_state': 'Ready',
          'evaluation_req_seq': 1,
          'evaluation_done_seq': 0,
          'control_retry_count': 0,
          'next_barrier_gen': 1,
          'next_row': 1,
        });
        return;
      }
      final old = (await tx.query('control')).single['process_epoch'];
      // 이전 process의 body 부재는 수명 lock으로 증명됐다.
      await tx.rawUpdate(
        "UPDATE participant SET state='ended', end_reason='process_gone' WHERE state!='ended' AND process_epoch=?",
        [old],
      );
      await tx.rawUpdate(
        "UPDATE permit SET state='closed', result='process_gone' WHERE state!='closed'",
      );
      await tx.rawUpdate("UPDATE barrier SET state='released' WHERE state!='released'");
      await tx.rawUpdate(
        "UPDATE delivery SET state='finished', finish_reason='process_gone' WHERE state='claimed'",
      );
      await tx.rawUpdate(
        'UPDATE control SET process_epoch=?, active_driver_handle=NULL, planner_handle=NULL, '
        'evaluation_req_seq=evaluation_req_seq+1',
        [epoch],
      );
    });
  }

  // ---------------------------------------------------------------- 공통 (G0~G5)

  Future<Res> _op(
    String requestId,
    String kind,
    Future<Res> Function(Transaction tx, Map<String, Object?> ctl) body, {
    bool needReady = true,
    bool receipt = true,
  }) async {
    if (_db == null) return const Res('Unavailable');
    if (requestId.isEmpty) return const Res('Invalid', {'why': 'request_id'});
    if (needReady && currentHealth != ControlHealth.ready) {
      return currentHealth == ControlHealth.recovering
          ? const Res('Recovering')
          : const Res('Fault');
    }
    try {
      return await _db!.transaction((tx) async {
        final ctl = (await tx.query('control')).single;
        if (receipt) {
          final r = await tx.query(
            'operation_receipt',
            where: 'request_id=?',
            whereArgs: [requestId],
          );
          if (r.isNotEmpty) {
            if (r.single['kind'] != kind) return const Res('Invalid', {'why': 'kind'});
            return Res.decode(r.single['result_ref'] as String).withReplay();
          }
        }
        if (receipt &&
            ((await tx.rawQuery('SELECT COUNT(*) c FROM operation_receipt')).first['c'] as int) >=
                config.maxRows) {
          return const Res('CapacityWait'); // 새 입장 거절, 기존 의무는 삭제하지 않는다
        }
        await _expireBarrier(tx);
        final res = await body(tx, ctl);
        if (receipt && res.status != 'Fault') {
          await tx.insert('operation_receipt', {
            'request_id': requestId,
            'kind': kind,
            'process_epoch': ctl['process_epoch'],
            'engine_id': env.engineId,
            'state': 'done',
            'result_ref': res.encode(),
          });
        }
        return res;
      });
    } on _LedgerFailure {
      _faulted = true;
      return const Res('Fault', {'why': 'overflow'});
    } on DatabaseException {
      _faulted = true; // 결과 불명: 성공으로 응답하지 않고 Fault로 고정
      return const Res('Fault');
    }
  }

  Future<Map<String, Object?>> _ctl(DatabaseExecutor tx) async =>
      (await tx.query('control')).single;

  Future<void> _setCtl(DatabaseExecutor tx, Map<String, Object?> v) =>
      tx.update('control', v);

  Future<void> _expireBarrier(DatabaseExecutor tx) async {
    final n = await tx.rawUpdate(
      "UPDATE barrier SET state='stale' WHERE state='held' AND deadline_mono_ms<=?",
      [env.monoMs()],
    );
    if (n > 0) {
      // 실행권을 한 번도 받지 않은(Granted) 보호 permit은 만료와 함께 취소한다 (정본 §3.2).
      // InUse는 실제 종료까지 그대로 두어 Stale가 입장을 계속 막는다.
      await tx.rawUpdate(
        "UPDATE permit SET state='closed', result='expired' WHERE state='granted' "
        "AND barrier_id IN (SELECT id FROM barrier WHERE state='stale')",
      );
    }
  }

  Future<Map<String, Object?>?> _liveBarrier(DatabaseExecutor tx) async {
    final r = await tx.query('barrier', where: "state IN ('held','stale')");
    return r.isEmpty ? null : r.single;
  }

  Future<int> _openPermits(
    DatabaseExecutor tx, {
    String? holder,
    String? barrier,
    List<String>? kinds,
    bool business = false,
  }) async {
    final where = <String>["state!='closed'"];
    final args = <Object?>[];
    if (holder != null) {
      where.add('holder_handle=?');
      args.add(holder);
    }
    if (barrier != null) {
      where.add('barrier_id=?');
      args.add(barrier);
    }
    if (business) where.add("kind='businessWrite'");
    if (kinds != null) {
      where.add('kind IN (${kinds.map((_) => '?').join(',')})');
      args.addAll(kinds);
    }
    final r = await tx.rawQuery(
      'SELECT COUNT(*) c FROM permit WHERE ${where.join(' AND ')}',
      args,
    );
    return r.first['c'] as int;
  }

  /// 입장 허용 조건: Ready(호출자 확인) + barrier 없음 + reset 아님 + 바운드 DB 일치.
  Future<String?> _admission(
    DatabaseExecutor tx,
    Map<String, Object?> ctl,
    String dbUuid,
  ) async {
    if (await _liveBarrier(tx) != null) return 'stopped';
    if (ctl['reset_state'] != 'Ready') return 'reset';
    final bound = ctl['bound_db_uuid'];
    if (bound == null) return 'storage_wait';
    if (bound != dbUuid) return 'db_mismatch';
    return null;
  }

  // ---------------------------------------------------------------- DB 바인딩 / reset (§5)

  /// community DB UUID 관찰. 처음이면 바인딩, 같으면 OK, 다르면(예기치 않은 변경)
  /// 자동 stop을 걸어 covered 참가자를 revoke하고 옛 DB의 의도를 Obsolete로 만든다.
  Future<Res> observeDbUuid(String requestId, String uuid) async {
    if (currentHealth == ControlHealth.fault || currentHealth == ControlHealth.cold) {
      return currentHealth == ControlHealth.cold
          ? const Res('Unavailable')
          : const Res('Fault');
    }
    final r = await _observeDbUuid(requestId, uuid);
    if (r.status == 'Ok' && !_faulted && health == ControlHealth.recovering) {
      health = ControlHealth.ready; // bootstrap 완료: 이 시점부터 입장 가능
    }
    return r;
  }

  Future<Res> _observeDbUuid(String requestId, String uuid) =>
      _op(requestId, 'observeDbUuid', needReady: false, (tx, ctl) async {
        final bound = ctl['bound_db_uuid'];
        if (bound == null) {
          await _setCtl(tx, {'bound_db_uuid': uuid});
          await _requestEval(tx, ctl);
          return const Res('Ok', {'bound': true});
        }
        if (bound == uuid) return const Res('Ok');
        if (ctl['reset_state'] == 'InProgress') {
          // reset 진행 중의 새 UUID는 reset 절차(completeDbReset)가 맡는다.
          return const Res('ResetInProgress');
        }
        await _internalStop(tx, requestId);
        await _obsoleteCurrent(tx, ctl, 'db_changed');
        await _setCtl(tx, {'reset_state': 'InProgress'});
        return const Res('Mismatch');
      });

  /// contract `bootstrapDbVerified`: reset 중이면 저장된 target UUID만 수용한다.
  Future<Res> bootstrapDbVerified(String requestId, String uuid) async {
    final ctl = _db == null ? null : await _ctl(_db!);
    if (ctl != null && ctl['reset_state'] == 'InProgress') {
      final target = ctl['reset_target_uuid'];
      if (target != null && target != uuid) return const Res('Invalid', {'why': 'reset_target'});
      final r = await completeDbReset(requestId, uuid);
      if (r.status == 'Ok' && !_faulted && health == ControlHealth.recovering) {
        health = ControlHealth.ready;
      }
      return r;
    }
    return observeDbUuid(requestId, uuid);
  }

  Future<void> _internalStop(DatabaseExecutor tx, String owner) async {
    if (await _liveBarrier(tx) == null) {
      final c = await _ctl(tx);
      final gen = c['next_barrier_gen'] as int;
      await _setCtl(tx, {'next_barrier_gen': gen + 1});
      await tx.insert('barrier', {
        'id': env.newId(),
        'request_id': 'internal:$owner',
        'owner_id': 'internal',
        'process_epoch': c['process_epoch'],
        'generation': gen,
        'state': 'held',
        'deadline_mono_ms': env.monoMs() + config.barrierTtlMs,
      });
    }
    await _revokeAll(tx);
  }

  Future<void> _revokeAll(DatabaseExecutor tx) async {
    final parts = await tx.query('participant', where: "state!='ended'");
    for (final p in parts) {
      await _revoke(tx, p['handle'] as String);
    }
  }

  Future<void> _revoke(DatabaseExecutor tx, String handle) async {
    final r = await tx.query('participant', where: 'handle=?', whereArgs: [handle]);
    if (r.isEmpty) return;
    final p = r.single;
    final state = p['state'];
    if (state == 'reserved') {
      await _endRow(tx, handle, 'never_entered');
    } else if (state == 'running' && p['covered'] == 1) {
      // 아직 enter되지 않은 business Granted는 실행권이 없으므로 stop과 함께 취소한다.
      await tx.rawUpdate(
        "UPDATE permit SET state='closed', result='revoked' "
        "WHERE holder_handle=? AND kind='businessWrite' AND state='granted'",
        [handle],
      );
      final open = await _openPermits(tx, holder: handle, business: true);
      await tx.update(
        'participant',
        {'state': open == 0 ? 'fenced' : 'revoking'},
        where: 'handle=?',
        whereArgs: [handle],
      );
    }
    // uncovered Running / Revoking / Fenced / Ended: 변화 없음
  }

  Future<void> _endRow(DatabaseExecutor tx, String handle, String reason) async {
    await tx.update(
      'participant',
      {'state': 'ended', 'end_reason': reason},
      where: 'handle=?',
      whereArgs: [handle],
    );
    final c = await _ctl(tx);
    await tx.rawUpdate(
      "UPDATE permit SET state='closed', result=? WHERE holder_handle=? AND state!='closed'",
      [reason, handle],
    );
    final clear = <String, Object?>{};
    if (c['active_driver_handle'] == handle) clear['active_driver_handle'] = null;
    if (c['planner_handle'] == handle) clear['planner_handle'] = null;
    if (clear.isNotEmpty) await _setCtl(tx, clear);
  }

  /// 정상 DbReset 시작 (보호 permit 안에서 호출): reset_state=InProgress, 현 의도 Obsolete.
  Future<Res> beginDbReset(String requestId, String permitId, {String? newUuid}) =>
      _op(requestId, 'beginDbReset', (tx, ctl) async {
        final p = await tx.query('permit', where: 'id=?', whereArgs: [permitId]);
        if (p.isEmpty ||
            p.single['kind'] != 'dbReset' ||
            p.single['state'] != 'inUse') {
          return const Res('InvalidTransition');
        }
        await _setCtl(tx, {'reset_state': 'InProgress', 'reset_target_uuid': newUuid});
        await _obsoleteCurrent(tx, ctl, 'db_reset');
        return const Res('Ok');
      });

  /// reset 완료: 새 UUID로 바인딩, reset_state=Ready, 재평가. (permit 종료·barrier release는 별도)
  Future<Res> completeDbReset(String requestId, String newUuid) =>
      _op(requestId, 'completeDbReset', (tx, ctl) async {
        if (ctl['reset_state'] != 'InProgress') return const Res('InvalidTransition');
        final target = ctl['reset_target_uuid'];
        if (target != null && target != newUuid) return const Res('Invalid', {'why': 'reset_target'});
        await _setCtl(tx, {
          'bound_db_uuid': newUuid,
          'reset_state': 'Ready',
          'reset_target_uuid': null,
        });
        await _requestEval(tx, await _ctl(tx));
        return const Res('Ok');
      });

  // ---------------------------------------------------------------- barrier (§3)

  Future<Res> acquireStop(String owner, String requestId, {int? ttlMs}) =>
      _op(requestId, 'acquireStop', (tx, ctl) async {
        final b = await _liveBarrier(tx);
        if (b != null) {
          if (b['state'] == 'held') {
            if (b['owner_id'] == owner) {
              return Res('Acquired', {'id': b['id'], 'gen': b['generation'], 'existing': true});
            }
            return const Res('Busy');
          }
          // Stale: 열린 보호 permit이 없을 때만 takeover
          if (await _openPermits(tx, barrier: b['id'] as String) > 0) {
            return const Res('Busy');
          }
          await tx.update('barrier', {'state': 'released'}, where: 'id=?', whereArgs: [b['id']]);
        }
        final c = await _ctl(tx);
        final gen = c['next_barrier_gen'] as int;
        await _setCtl(tx, {'next_barrier_gen': gen + 1});
        final id = env.newId();
        await tx.insert('barrier', {
          'id': id,
          'request_id': requestId,
          'owner_id': owner,
          'process_epoch': c['process_epoch'],
          'generation': gen,
          'state': 'held',
          'deadline_mono_ms': env.monoMs() + (ttlMs ?? config.barrierTtlMs),
        });
        await _revokeAll(tx);
        return Res('Acquired', {
          'id': id,
          'gen': gen,
          'deadline': env.monoMs() + (ttlMs ?? config.barrierTtlMs),
        });
      });

  Future<Res> renewStop(String owner, String barrierId, String requestId, {int? ttlMs}) =>
      _op(requestId, 'renewStop', (tx, ctl) async {
        final b = await tx.query('barrier', where: 'id=?', whereArgs: [barrierId]);
        if (b.isEmpty || b.single['owner_id'] != owner) return const Res('Lost');
        if (b.single['state'] != 'held') return const Res('Lost');
        await tx.update(
          'barrier',
          {'deadline_mono_ms': env.monoMs() + (ttlMs ?? config.barrierTtlMs)},
          where: 'id=?',
          whereArgs: [barrierId],
        );
        return const Res('Ok');
      });

  Future<Res> releaseStop(String owner, String barrierId, String requestId) =>
      _op(requestId, 'releaseStop', (tx, ctl) async {
        final b = await tx.query('barrier', where: 'id=?', whereArgs: [barrierId]);
        if (b.isEmpty || b.single['owner_id'] != owner) return const Res('Lost');
        final state = b.single['state'];
        if (state == 'released') return const Res('Ok', {'noop': true});
        if (await _openPermits(tx, barrier: barrierId) > 0) return const Res('Busy');
        await tx.update('barrier', {'state': 'released'}, where: 'id=?', whereArgs: [barrierId]);
        await _requestEval(tx, await _ctl(tx));
        return const Res('Ok');
      });

  Future<BarrierState?> barrierState() async {
    if (_db == null) return null;
    await _db!.transaction((tx) => _expireBarrier(tx));
    final b = await _liveBarrier(_db!);
    if (b == null) return BarrierState.released;
    return b['state'] == 'held' ? BarrierState.held : BarrierState.stale;
  }

  /// 권한 발급이 아니라 상태 관찰 (§3.3).
  Future<Res> drain(String owner, String barrierId) async {
    if (_db == null) return const Res('Unavailable');
    if (currentHealth != ControlHealth.ready) return const Res('Unknown');
    try {
      return await _db!.transaction((tx) async {
        await _expireBarrier(tx);
        final b = await tx.query('barrier', where: 'id=?', whereArgs: [barrierId]);
        if (b.isEmpty || b.single['state'] != 'held' || b.single['owner_id'] != owner) {
          return const Res('NotHeld');
        }
        final live = await tx.query('participant', where: "state!='ended'");
        final active = live.any((p) => const ['reserved', 'running', 'revoking'].contains(p['state']));
        if (active || await _openPermits(tx, business: true) > 0) {
          return const Res('Timeout', {'why': 'active'});
        }
        final info = {'id': barrierId, 'gen': b.single['generation']};
        if (live.isNotEmpty) return Res('DrainedFenced', info);
        return Res('Drained', info);
      });
    } on DatabaseException {
      _faulted = true;
      return const Res('Fault');
    }
  }

  /// 보호 permit (§3.4). 이전 drain 반환값을 허가로 쓰지 않고 같은 tx에서 다시 검사.
  Future<Res> beginProtected(
    String owner,
    String barrierId,
    PermitKind kind,
    String requestId,
  ) => _op(requestId, 'beginProtected', (tx, ctl) async {
    if (kind == PermitKind.businessWrite) return const Res('Invalid');
    final b = await tx.query('barrier', where: 'id=?', whereArgs: [barrierId]);
    if (b.isEmpty || b.single['state'] != 'held' || b.single['owner_id'] != owner) {
      return const Res('Rejected', {'why': 'barrier'});
    }
    final live = await tx.query('participant', where: "state!='ended'");
    final active = live.any((p) => const ['reserved', 'running', 'revoking'].contains(p['state']));
    if (active || await _openPermits(tx, business: true) > 0) {
      return const Res('Rejected', {'why': 'active'});
    }
    if (kind != PermitKind.communityPrepare && live.isNotEmpty) {
      return const Res('Rejected', {'why': 'fenced_not_allowed'});
    }
    final id = env.newId();
    await tx.insert('permit', {
      'id': id,
      'request_id': requestId,
      'holder_handle': null,
      'barrier_id': barrierId,
      'kind': kind.name,
      'db_uuid': (ctl['bound_db_uuid'] ?? '') as String,
      'state': 'granted',
    });
    return Res('Granted', {'permit': id});
  });

  Future<Res> enterProtected(String permitId, String requestId) =>
      _op(requestId, 'enterProtected', (tx, ctl) async {
        final p = await tx.query('permit', where: 'id=?', whereArgs: [permitId]);
        if (p.isEmpty || p.single['barrier_id'] == null) return const Res('Foreign');
        final state = p.single['state'];
        if (state == 'closed') return const Res('Closed');
        if (state == 'inUse') return const Res('AlreadyEntered');
        final b = await tx.query('barrier', where: 'id=?', whereArgs: [p.single['barrier_id']]);
        if (b.isEmpty || b.single['state'] != 'held') {
          await tx.update('permit', {'state': 'closed', 'result': 'denied'},
              where: 'id=?', whereArgs: [permitId]);
          return const Res('Denied');
        }
        await tx.update('permit', {'state': 'inUse'}, where: 'id=?', whereArgs: [permitId]);
        return const Res('FirstExecutionGrant');
      });

  /// 실제 외부 동작이 끝난 뒤에만 호출한다 (Granted 취소 포함).
  Future<Res> closeProtected(String permitId, String requestId, {String result = 'done'}) =>
      _op(requestId, 'closeProtected', (tx, ctl) async {
        final p = await tx.query('permit', where: 'id=?', whereArgs: [permitId]);
        if (p.isEmpty) return const Res('Foreign');
        if (p.single['state'] == 'closed') return const Res('Ok', {'noop': true});
        await tx.update('permit', {'state': 'closed', 'result': result},
            where: 'id=?', whereArgs: [permitId]);
        return const Res('Ok');
      });

  // ---------------------------------------------------------------- 참가자 (§4)

  @override
  Future<Res> reserveUnit({
    required String requestId,
    required String unit,
    required String dbUuid,
    String? parentHandle,
    bool covered = true,
  }) => _op(requestId, 'reserveUnit', (tx, ctl) async {
    final why = await _admission(tx, ctl, dbUuid);
    if (why != null) return Res('Denied', {'why': why});
    return Res('Granted', {
      'handle': await _insertParticipant(tx, ctl, requestId, unit, dbUuid, parentHandle, covered, false),
    });
  });

  Future<String> _insertParticipant(
    DatabaseExecutor tx,
    Map<String, Object?> ctl,
    String requestId,
    String unit,
    String dbUuid,
    String? parent,
    bool covered,
    bool driver,
  ) async {
    final handle = env.newId();
    await tx.insert('participant', {
      'handle': handle,
      'start_request_id': requestId,
      'process_epoch': ctl['process_epoch'],
      'engine_id': env.engineId,
      'db_uuid': dbUuid,
      'parent_handle': parent,
      'unit': unit,
      'state': 'reserved',
      'covered': covered ? 1 : 0,
      'is_driver': driver ? 1 : 0,
    });
    return handle;
  }

  @override
  Future<Res> enterUnit(String handle, String requestId) =>
      _op(requestId, 'enterUnit', (tx, ctl) async {
        final r = await tx.query('participant', where: 'handle=?', whereArgs: [handle]);
        if (r.isEmpty) return const Res('Foreign');
        final p = r.single;
        switch (p['state']) {
          case 'reserved':
            final why = await _admission(tx, ctl, p['db_uuid'] as String);
            if (why != null) {
              await _endRow(tx, handle, 'never_entered');
              return Res('Denied', {'why': why});
            }
            await tx.update('participant', {'state': 'running'},
                where: 'handle=?', whereArgs: [handle]);
            return const Res('FirstExecutionGrant');
          case 'running':
            return const Res('AlreadyEntered');
          case 'ended':
            return const Res('Ended');
          default:
            return const Res('Denied', {'why': 'revoked'});
        }
      });

  Future<Res> revoke(String handle, String requestId) =>
      _op(requestId, 'revoke', (tx, ctl) async {
        await _revoke(tx, handle);
        return const Res('Ok');
      });

  Future<Res> heartbeat(String handle) async {
    if (_db == null) return const Res('Unavailable');
    final r = await _db!.query('participant', where: 'handle=?', whereArgs: [handle]);
    if (r.isEmpty) return const Res('Foreign');
    final s = r.single['state'];
    if (s == 'revoking' || s == 'fenced') return const Res('Cancel');
    if (s == 'ended') return const Res('Ended');
    return const Res('Ok');
  }

  @override
  Future<Res> end(String handle, String requestId, {bool resourcesDone = true}) =>
      _op(requestId, 'end', (tx, ctl) async {
        final r = await tx.query('participant', where: 'handle=?', whereArgs: [handle]);
        if (r.isEmpty) return const Res('Foreign');
        final p = r.single;
        final state = p['state'];
        if (state == 'ended') return const Res('Ok', {'noop': true});
        if (state == 'reserved') {
          await _endRow(tx, handle, 'never_entered');
          return const Res('Ok');
        }
        final children = await tx.rawQuery(
          "SELECT COUNT(*) c FROM participant WHERE parent_handle=? AND state!='ended'",
          [handle],
        );
        final open = await _openPermits(tx, holder: handle, business: true);
        if (!resourcesDone || open > 0 || (children.first['c'] as int) > 0) {
          return const Res('Busy');
        }
        await _endRow(tx, handle, 'ended');
        return const Res('Ok');
      });

  // ---------------------------------------------------------------- 업무 쓰기 permit (§4.3)

  @override
  Future<Res> beginWrite(String handle, String requestId) =>
      _op(requestId, 'beginWrite', (tx, ctl) async {
        final r = await tx.query('participant', where: 'handle=?', whereArgs: [handle]);
        if (r.isEmpty) return const Res('Foreign');
        final p = r.single;
        if (p['state'] != 'running' || p['covered'] != 1) {
          return Res('Denied', {'why': p['state']});
        }
        final why = await _admission(tx, ctl, p['db_uuid'] as String);
        if (why != null) return Res('Denied', {'why': why});
        final id = env.newId();
        await tx.insert('permit', {
          'id': id,
          'request_id': requestId,
          'holder_handle': handle,
          'kind': 'businessWrite',
          'db_uuid': p['db_uuid'],
          'state': 'granted',
        });
        return Res('Granted', {'permit': id});
      });

  @override
  Future<Res> enterWrite(String permitId, String requestId) =>
      _op(requestId, 'enterWrite', (tx, ctl) async {
        final r = await tx.query('permit', where: 'id=?', whereArgs: [permitId]);
        if (r.isEmpty) return const Res('Foreign');
        final state = r.single['state'];
        if (state == 'closed') return const Res('Closed');
        if (state == 'inUse') return const Res('AlreadyEntered');
        final h = await tx.query('participant',
            where: 'handle=?', whereArgs: [r.single['holder_handle']]);
        final ok = h.isNotEmpty &&
            h.single['state'] == 'running' &&
            await _admission(tx, ctl, h.single['db_uuid'] as String) == null;
        if (!ok) {
          await tx.update('permit', {'state': 'closed', 'result': 'denied'},
              where: 'id=?', whereArgs: [permitId]);
          return const Res('Denied');
        }
        await tx.update('permit', {'state': 'inUse'}, where: 'id=?', whereArgs: [permitId]);
        return const Res('FirstExecutionGrant');
      });

  @override
  Future<Res> abandonWrite(String permitId, String requestId) =>
      _op(requestId, 'abandonWrite', (tx, ctl) async {
        final r = await tx.query('permit', where: 'id=?', whereArgs: [permitId]);
        if (r.isEmpty) return const Res('Foreign');
        final state = r.single['state'];
        if (state == 'closed') return const Res('Ok', {'noop': true});
        if (state == 'inUse') return const Res('InvalidTransition');
        await tx.update('permit', {'state': 'closed', 'result': 'abandoned'},
            where: 'id=?', whereArgs: [permitId]);
        return const Res('Ok');
      });

  /// 실제 DB transaction Future가 settled 된 뒤에만 호출.
  @override
  Future<Res> actualTxnEnd(String permitId, String requestId) =>
      _op(requestId, 'actualTxnEnd', (tx, ctl) async {
        final r = await tx.query('permit', where: 'id=?', whereArgs: [permitId]);
        if (r.isEmpty) return const Res('Foreign');
        final state = r.single['state'];
        if (state == 'closed') return const Res('Ok', {'noop': true});
        if (state == 'granted') return const Res('InvalidTransition');
        await tx.update('permit', {'state': 'closed', 'result': 'done'},
            where: 'id=?', whereArgs: [permitId]);
        final h = r.single['holder_handle'];
        final part = await tx.query('participant', where: 'handle=?', whereArgs: [h]);
        if (part.isNotEmpty && part.single['state'] == 'revoking') {
          if (await _openPermits(tx, holder: h as String, business: true) == 0) {
            await tx.update('participant', {'state': 'fenced'}, where: 'handle=?', whereArgs: [h]);
          }
        }
        return const Res('Ok');
      });

  // ---------------------------------------------------------------- 재평가 / 의도 (§6.3, §6.8)

  Future<void> _requestEval(DatabaseExecutor tx, Map<String, Object?> ctl) async {
    final now = env.wallMs();
    final fresh = await _ctl(tx);
    final cand = now + config.evaluationDelayMs;
    final due = fresh['evaluation_due_ms'] as int?;
    await _setCtl(tx, {
      'evaluation_req_seq': (fresh['evaluation_req_seq'] as int) + 1,
      'evaluation_due_ms': due == null || cand < due ? cand : due,
    });
  }

  /// RequestEvaluation(eventId): 같은 event 재생은 receipt로 불변.
  Future<Res> requestEvaluation(String eventId, {required String dbUuid}) =>
      _op(eventId, 'requestEvaluation', (tx, ctl) async {
        await _requestEval(tx, ctl);
        final c = await _ctl(tx);
        // active driver가 있으면 coalesce. 없고 입장 허용이면 고정 due로 의도/delivery 생성.
        if (c['active_driver_handle'] == null &&
            await _admission(tx, c, dbUuid) == null) {
          final due = c['evaluation_due_ms'] as int;
          final cur = await _currentLive(tx, c);
          if (cur == null ||
              cur['semantic'] == 'none' ||
              (cur['state'] == 'current' && (cur['abs_due_ms'] as int?) != null && (cur['abs_due_ms'] as int) > due)) {
            if (cur != null && cur['state'] == 'current') {
              await _obsolete(tx, cur['id'] as String);
            }
            await _newIntent(tx, c, dbUuid, IntentSemantic.at, due, 'evaluation', 'c0');
          }
        }
        return Res('Ok', {'req_seq': (await _ctl(tx))['evaluation_req_seq']});
      });

  Future<Map<String, Object?>?> _currentLive(
    DatabaseExecutor tx,
    Map<String, Object?> ctl,
  ) async {
    final id = ctl['current_intent_id'];
    if (id == null) return null;
    final r = await tx.query('intent', where: 'id=?', whereArgs: [id]);
    if (r.isEmpty) return null;
    return r.single['state'] == 'obsolete' ? null : r.single;
  }

  Future<void> _obsolete(DatabaseExecutor tx, String intentId) async {
    await tx.update('intent', {'state': 'obsolete'}, where: 'id=?', whereArgs: [intentId]);
    await tx.rawUpdate(
      "UPDATE delivery SET state='retired', finish_reason='superseded' "
      "WHERE intent_id=? AND state IN ('pending','applying')",
      [intentId],
    );
  }

  Future<void> _obsoleteCurrent(
    DatabaseExecutor tx,
    Map<String, Object?> ctl,
    String reason,
  ) async {
    final cur = await _currentLive(tx, await _ctl(tx));
    if (cur != null && cur['state'] == 'current') {
      await _obsolete(tx, cur['id'] as String);
    }
    await _requestEval(tx, ctl);
  }

  /// seq 발급 + Pending delivery를 한 tx에서 만든다 (공개 번호 발급 없음).
  Future<String?> _newIntent(
    DatabaseExecutor tx,
    Map<String, Object?> ctl,
    String dbUuid,
    IntentSemantic sem,
    int? due,
    String reason,
    String constraints,
  ) async {
    final id = env.newId();
    await tx.insert('intent', {
      'id': id,
      'semantic': sem.name,
      'abs_due_ms': due,
      'constraints_digest': constraints,
      'db_uuid': dbUuid,
      'state': 'current',
      'creation_reason': reason,
      'canonical_payload_digest': intentDigest(
        dbUuid: dbUuid,
        semantic: sem,
        absDueMs: due,
        constraints: constraints,
      ),
    });
    await _setCtl(tx, {'current_intent_id': id});
    if (sem != IntentSemantic.none) {
      await _newDelivery(tx, id);
    }
    return id;
  }

  Future<int?> _newDelivery(DatabaseExecutor tx, String intentId) async {
    final c = await _ctl(tx);
    final seq = c['next_seq'] as int;
    if (seq >= config.maxSeq) {
      _faulted = true; // overflow는 Fault, 0으로 감지 않는다
      throw const _LedgerFailure('seq_overflow');
    }
    final epoch = c['ledger_epoch'] as String;
    await _setCtl(tx, {'next_seq': seq + 1});
    await tx.insert('delivery', {
      'seq': seq,
      'epoch': epoch,
      'intent_id': intentId,
      'request_uuid': env.newId(),
      'unique_name': 'ccw:${epoch.replaceAll('-', '').padRight(32, '0').substring(0, 32)}:${seq.toRadixString(16)}',
      'state': 'pending',
    });
    return seq;
  }

  /// 계획 게시 규칙 (§6.3 표). 호출자는 같은 tx 안이다.
  Future<void> _publish(
    DatabaseExecutor tx,
    Map<String, Object?> ctl,
    PlanGoal goal,
    int sampleNowMs,
    String dbUuid, {
    bool afterRun = false,
  }) async {
    final c = await _ctl(tx);
    var cur = await _currentLive(tx, c);
    if (cur != null && cur['state'] == 'consumed') {
      if (!afterRun) return; // 실행 중이면 재게시하지 않는다
      cur = null; // 실행 뒤 새 계획은 새 의도
    }
    final sem = goal.semantic;
    if (cur == null) {
      await _newIntent(tx, c, dbUuid, sem, goal.absDueMs, 'plan', goal.constraintsDigest);
      return;
    }
    final curSem = cur['semantic'];
    if (curSem == 'none') {
      if (sem == IntentSemantic.none) return;
      await _newIntent(tx, c, dbUuid, sem, goal.absDueMs, 'plan', goal.constraintsDigest);
      return;
    }
    // Current(예약)
    if (sem == IntentSemantic.none) {
      await _obsolete(tx, cur['id'] as String);
      await _newIntent(tx, c, dbUuid, IntentSemantic.none, null, 'plan', goal.constraintsDigest);
      return;
    }
    final sameConstraints =
        cur['constraints_digest'] == goal.constraintsDigest && cur['db_uuid'] == dbUuid;
    final curDue = cur['abs_due_ms'] as int?;
    final reached = curDue != null && curDue <= sampleNowMs;
    final same = sameConstraints &&
        ((sem == IntentSemantic.ready && reached) ||
            (sem == IntentSemantic.at && curDue == goal.absDueMs));
    if (same) return; // 기존 abs_due 유지 (repair만)
    await _obsolete(tx, cur['id'] as String);
    await _newIntent(tx, c, dbUuid, sem, goal.absDueMs, 'plan', goal.constraintsDigest);
  }

  /// 읽기 전용 관찰 (시험/진단).
  Future<Map<String, Object?>> snapshotControl() async => _ctl(_db!);

  Future<List<Map<String, Object?>>> rows(String table, {String? where, List<Object?>? args}) =>
      _db!.query(table, where: where, whereArgs: args);

  /// pendingEffects 파생 조회 (별도 unresolved 집합 없음).
  Future<List<Map<String, Object?>>> pendingEffects() => _db!.query(
    'delivery',
    where: "state IN ('pending','applying')",
    orderBy: 'seq',
  );

  // ---------------------------------------------------------------- driver / planner (§6.7, §6.8)

  /// foreground/기존 주기 trigger의 driver 입장. 이미 active driver가 있으면 coalesce.
  Future<Res> enterOrCoalesceDriver(String requestId, String dbUuid) =>
      _op(requestId, 'enterDriver', (tx, ctl) async {
        final why = await _admission(tx, ctl, dbUuid);
        if (why != null) {
          await _requestEval(tx, ctl);
          return Res('Denied', {'why': why});
        }
        if (ctl['active_driver_handle'] != null) {
          await _requestEval(tx, ctl);
          return const Res('Coalesced');
        }
        final h = await _insertParticipant(tx, ctl, requestId, 'driver', dbUuid, null, true, true);
        await _setCtl(tx, {'active_driver_handle': h});
        return Res('Granted', {'handle': h});
      });

  /// WorkManager worker 입구, Flutter engine 생성 **전** (§6.7).
  Future<Res> claimDelivery({
    required String epoch,
    required int seq,
    required String requestUuid,
    required String dbUuid,
    required String requestId,
  }) => _op(requestId, 'claimDelivery', (tx, ctl) async {
    if (epoch != ctl['ledger_epoch']) return const Res('RejectedObsolete', {'why': 'epoch'});
    final rows = await tx.query('delivery',
        where: 'epoch=? AND seq=?', whereArgs: [epoch, seq]);
    if (rows.isEmpty) return const Res('RejectedObsolete', {'why': 'unknown'});
    final d = rows.single;
    if (d['request_uuid'] != requestUuid) return const Res('RejectedObsolete', {'why': 'uuid'});
    switch (d['state']) {
      case 'claimed':
        return const Res('AlreadyClaimed');
      case 'finished':
        return const Res('AlreadyFinished');
      case 'retired':
        return const Res('RejectedObsolete');
    }
    final it = await tx.query('intent', where: 'id=?', whereArgs: [d['intent_id']]);
    if (it.isEmpty || it.single['state'] != 'current' || it.single['semantic'] == 'none') {
      await tx.update('delivery', {'state': 'retired', 'finish_reason': 'obsolete'},
          where: 'epoch=? AND seq=?', whereArgs: [epoch, seq]);
      return const Res('RejectedObsolete', {'why': 'intent'});
    }
    final why = await _admission(tx, ctl, dbUuid);
    if (why != null) {
      await tx.update('delivery', {'state': 'finished', 'finish_reason': 'blocked'},
          where: 'epoch=? AND seq=?', whereArgs: [epoch, seq]);
      await tx.update('intent', {'state': 'consumed'}, where: 'id=?', whereArgs: [d['intent_id']]);
      await _requestEval(tx, ctl);
      return Res('Blocked', {'why': why});
    }
    if (ctl['active_driver_handle'] != null) {
      await tx.update('delivery', {'state': 'finished', 'finish_reason': 'coalesced'},
          where: 'epoch=? AND seq=?', whereArgs: [epoch, seq]);
      await tx.update('intent', {'state': 'consumed'}, where: 'id=?', whereArgs: [d['intent_id']]);
      await _requestEval(tx, ctl);
      return const Res('Coalesced');
    }
    final h = await _insertParticipant(tx, ctl, requestId, 'driver', dbUuid, null, true, true);
    await tx.update('delivery', {'state': 'claimed', 'driver_handle': h},
        where: 'epoch=? AND seq=?', whereArgs: [epoch, seq]);
    await tx.update('intent', {'state': 'consumed'}, where: 'id=?', whereArgs: [d['intent_id']]);
    await _setCtl(tx, {'active_driver_handle': h});
    return Res('Claimed', {'handle': h});
  });

  /// engine 생성 실패(실행권 발급 전) → Reserved Ended(never_entered), delivery Finished, 재평가.
  Future<Res> claimFailedBeforeEnter(String handle, String requestId) =>
      _op(requestId, 'claimFailed', (tx, ctl) async {
        final r = await tx.query('participant', where: 'handle=?', whereArgs: [handle]);
        if (r.isEmpty || r.single['state'] != 'reserved') return const Res('InvalidTransition');
        await _endRow(tx, handle, 'never_entered');
        await tx.update('delivery', {'state': 'finished', 'finish_reason': 'engine_failed'},
            where: 'driver_handle=? AND state=?', whereArgs: [handle, 'claimed']);
        await _requestEval(tx, ctl);
        return const Res('Ok');
      });

  /// 단독 게시(driver 종료 없이). 같은 handle의 planner만.
  Future<Res> publishPlan({
    required String handle,
    required PlanGoal goal,
    required int sampleNowMs,
    required String requestId,
  }) => _op(requestId, 'publishPlan', (tx, ctl) async {
    final r = await tx.query('participant', where: 'handle=?', whereArgs: [handle]);
    if (r.isEmpty) return const Res('Foreign');
    if (r.single['state'] != 'running' || ctl['planner_handle'] != handle) {
      return const Res('Revoked');
    }
    final before = ctl['next_seq'] as int;
    await _publish(tx, ctl, goal, sampleNowMs, r.single['db_uuid'] as String);
    final c = await _ctl(tx);
    final intent = c['current_intent_id'];
    Map<String, Object?>? d;
    if ((c['next_seq'] as int) > before) {
      d = (await tx.query('delivery',
              where: 'epoch=? AND seq=?', whereArgs: [c['ledger_epoch'], before]))
          .single;
    }
    return Res('Published', {
      'intent': intent,
      if (d != null) ...{
        'seq': d['seq'],
        'epoch': d['epoch'],
        'request_uuid': d['request_uuid'],
        'unique_name': d['unique_name'],
      },
    });
  });

  Future<Res> releasePlanner(String handle, String requestId) =>
      _op(requestId, 'releasePlanner', (tx, ctl) async {
        if (ctl['planner_handle'] == handle) {
          await _setCtl(tx, {'planner_handle': null});
        }
        return const Res('Ok');
      });

  Future<Res> acquirePlanner(String handle, String requestId) =>
      _op(requestId, 'acquirePlanner', (tx, ctl) async {
        final r = await tx.query('participant', where: 'handle=?', whereArgs: [handle]);
        if (r.isEmpty || r.single['state'] != 'running') return const Res('Revoked');
        final cur = ctl['planner_handle'];
        if (cur != null && cur != handle) {
          final o = await tx.query('participant', where: 'handle=?', whereArgs: [cur]);
          final alive = o.isNotEmpty && o.single['state'] != 'ended';
          if (alive && o.single['state'] != 'fenced') return const Res('Busy');
        }
        await _setCtl(tx, {'planner_handle': handle});
        return Res('Ok', {'req_seq': ctl['evaluation_req_seq']});
      });

  /// 최종 계획 확정 + 현재 delivery Finished + driver Ended + 슬롯 해제를 한 tx에서 (§6.8).
  Future<Res> finishDriverWithPlan({
    required String handle,
    required int sampleReqSeq,
    required PlanGoal goal,
    required int sampleNowMs,
    required String requestId,
    required int attempt,
    bool resourcesDone = true,
  }) => _op(requestId, 'finishPlan', (tx, ctl) async {
    final r = await tx.query('participant', where: 'handle=?', whereArgs: [handle]);
    if (r.isEmpty) return const Res('Foreign');
    final p = r.single;
    if (p['state'] == 'ended') return const Res('Ok', {'noop': true});
    if (p['state'] != 'running') return const Res('Revoked');
    if (ctl['planner_handle'] != handle) return const Res('Revoked', {'why': 'planner'});
    final children = await tx.rawQuery(
      "SELECT COUNT(*) c FROM participant WHERE parent_handle=? AND state!='ended'",
      [handle],
    );
    if (!resourcesDone ||
        (children.first['c'] as int) > 0 ||
        await _openPermits(tx, holder: handle, business: true) > 0) {
      return const Res('Busy');
    }
    final dbUuid = p['db_uuid'] as String;
    final req = ctl['evaluation_req_seq'] as int;
    if (req != sampleReqSeq) {
      if (attempt < config.maxPlanRetries) return const Res('RetryPlan');
      // 3회 소진: req_seq 미소비, 고정 evaluation_due로 후속 예약
      final cand = env.wallMs() + config.evaluationDelayMs;
      final due = ctl['evaluation_due_ms'] as int?;
      final fixed = due ?? cand;
      await _setCtl(tx, {'evaluation_due_ms': fixed});
      await _finishDriverRows(tx, handle);
      final c2 = await _ctl(tx);
      final cur = await _currentLive(tx, c2);
      if (cur == null || cur['state'] == 'consumed' || cur['semantic'] == 'none') {
        await _newIntent(tx, c2, dbUuid, IntentSemantic.at, fixed, 'evaluation', 'c0');
      }
      return const Res('Finished', {'exhausted': true});
    }
    await _finishDriverRows(tx, handle);
    await _publish(tx, ctl, goal, sampleNowMs, dbUuid, afterRun: true);
    await _setCtl(tx, {
      'evaluation_done_seq': req,
      'evaluation_due_ms': null,
      'control_retry_count': 0,
    });
    return const Res('Finished');
  });

  Future<void> _finishDriverRows(DatabaseExecutor tx, String handle) async {
    await tx.update('delivery', {'state': 'finished', 'finish_reason': 'driver_done'},
        where: 'driver_handle=? AND state=?', whereArgs: [handle, 'claimed']);
    await _endRow(tx, handle, 'ended');
  }

  /// body/storage 실패 뒤 (자원은 실제 종료): retry_count+1, 고정 retry due로 재평가.
  Future<Res> finishDriverFailure(String handle, String eventId, String dbUuid,
      {bool resourcesDone = true}) =>
      _op(eventId, 'finishFailure', (tx, ctl) async {
        if (!resourcesDone) return const Res('Busy');
        final k = (ctl['control_retry_count'] as int) + 1;
        final due = backoffAt(env.wallMs(), k, config);
        final oldDue = ctl['evaluation_due_ms'] as int?;
        await _setCtl(tx, {
          'control_retry_count': k,
          'evaluation_req_seq': (ctl['evaluation_req_seq'] as int) + 1,
          'evaluation_due_ms': oldDue == null || due < oldDue ? due : oldDue,
        });
        await _finishDriverRows(tx, handle);
        final c = await _ctl(tx);
        final cur = await _currentLive(tx, c);
        if (cur == null || cur['state'] == 'consumed' || cur['semantic'] == 'none') {
          await _newIntent(tx, c, dbUuid, IntentSemantic.at, c['evaluation_due_ms'] as int, 'retry', 'c0');
        }
        return Res('Finished', {'retry_count': k});
      });

  /// withReservedUnit finally의 driver 종료 (§4.4): 계획으로 이미 끝났으면 no-op,
  /// 아니면 outcome에 따라 §6.8 해당 행. outcome: completed | failure | stopped | incomplete.
  @override
  Future<Res> finishDriverWithoutPlanIfStillLive(
    String handle,
    String outcome,
    String eventId,
    String dbUuid, {
    bool resourcesDone = true,
    Object? proof,
  }) async {
    if (_db == null) return const Res('Unavailable');
    final r = await _db!.query('participant', where: 'handle=?', whereArgs: [handle]);
    if (r.isEmpty) return const Res('Foreign');
    if (r.single['state'] == 'ended') return const Res('Ok', {'noop': true});
    if (outcome == 'failure') {
      return finishDriverFailure(handle, eventId, dbUuid, resourcesDone: resourcesDone);
    }
    if (!resourcesDone) return const Res('Busy');
    return finishDriverStopped(handle, eventId);
  }

  /// Stop/LostScope로 종료: 재평가 의무 보존, Held/Stale/reset 동안 새 Apply 0.
  Future<Res> finishDriverStopped(String handle, String eventId) =>
      _op(eventId, 'finishStopped', (tx, ctl) async {
        await _requestEval(tx, ctl);
        await _finishDriverRows(tx, handle);
        return const Res('Finished');
      });

  // ---------------------------------------------------------------- 적용 / WM 관측 (§6.5, §6.6)

  Future<Res> beginApply(String epoch, int seq, String requestId) =>
      _op(requestId, 'beginApply', (tx, ctl) async {
        final rows = await tx.query('delivery',
            where: 'epoch=? AND seq=?', whereArgs: [epoch, seq]);
        if (epoch != ctl['ledger_epoch'] || rows.isEmpty) {
          return const Res('RejectedObsolete');
        }
        final d = rows.single;
        if (await _liveBarrier(tx) != null || ctl['reset_state'] != 'Ready') {
          return const Res('Suspended');
        }
        final st = d['state'];
        if (st != 'pending' && st != 'applying' && st != 'applied') {
          return Res('NotEligible', {'state': st});
        }
        final gate = d['retry_at_ms'] as int?;
        if (gate != null && gate > env.wallMs()) {
          return Res('GateWait', {'at': gate});
        }
        final it = await tx.query('intent', where: 'id=?', whereArgs: [d['intent_id']]);
        if (it.isEmpty || it.single['state'] != 'current') {
          await tx.update('delivery', {'state': 'retired', 'finish_reason': 'obsolete'},
              where: 'epoch=? AND seq=?', whereArgs: [epoch, seq]);
          return const Res('RejectedObsolete');
        }
        if (st == 'pending') {
          await tx.update('delivery', {'state': 'applying'},
              where: 'epoch=? AND seq=?', whereArgs: [epoch, seq]);
        }
        return Res('ApplyGrant', {
          'epoch': epoch,
          'seq': seq,
          'request_uuid': d['request_uuid'],
          'unique_name': d['unique_name'],
          'abs_due_ms': it.single['abs_due_ms'],
          'intent_id': d['intent_id'],
        });
      });

  /// enqueue가 실제로 끝난 뒤. Claimed/Finished/Retired는 후퇴시키지 않는다 (I13).
  Future<Res> recordApplied(String epoch, int seq, String requestId) =>
      _op(requestId, 'recordApplied', (tx, ctl) async {
        final n = await tx.rawUpdate(
          "UPDATE delivery SET state='applied', wm_completed_ms=? WHERE epoch=? AND seq=? "
          "AND state IN ('pending','applying')",
          [env.wallMs(), epoch, seq],
        );
        return Res(n == 1 ? 'Applied' : 'NoEffect');
      });

  /// 실패 사건 때 gate를 한 번만 기록한다 (조기 조회로 연장하지 않음).
  Future<Res> recordApplyFailure(String epoch, int seq, String requestId) =>
      _op(requestId, 'applyFailure', (tx, ctl) async {
        final rows = await tx.query('delivery',
            where: 'epoch=? AND seq=?', whereArgs: [epoch, seq]);
        if (rows.isEmpty) return const Res('Foreign');
        final gate = rows.single['retry_at_ms'] as int?;
        final now = env.wallMs();
        if (gate == null || gate <= now) {
          await tx.update('delivery', {'retry_at_ms': now + config.applyBackoffMs},
              where: 'epoch=? AND seq=?', whereArgs: [epoch, seq]);
        }
        return const Res('ScheduleWait');
      });

  /// §6.6 하위 표. 반환 'EnqueueNeeded'면 호출자가 같은 UUID로 KEEP enqueue 한다.
  Future<Res> reconcileObserved(String epoch, int seq, WorkObs obs, String requestId) =>
      _op(requestId, 'reconcile', (tx, ctl) async {
        final rows = await tx.query('delivery',
            where: 'epoch=? AND seq=?', whereArgs: [epoch, seq]);
        if (epoch != ctl['ledger_epoch'] || rows.isEmpty) return const Res('RejectedObsolete');
        final d = rows.single;
        final st = d['state'];
        if (st == 'claimed' || st == 'finished' || st == 'retired') {
          return const Res('NoEffect'); // 이미 Claim된 요청은 OS 존재 여부로 재생하지 않음
        }
        switch (obs) {
          case WorkObs.absent:
            return const Res('EnqueueNeeded');
          case WorkObs.enqueued:
          case WorkObs.blocked:
          case WorkObs.running:
            await tx.update('delivery', {'state': 'applied', 'wm_completed_ms': env.wallMs()},
                where: 'epoch=? AND seq=?', whereArgs: [epoch, seq]);
            return const Res('Applied');
          case WorkObs.succeeded:
          case WorkObs.failed:
          case WorkObs.cancelled:
            await tx.update('delivery', {'state': 'finished', 'finish_reason': 'not_delivered'},
                where: 'epoch=? AND seq=?', whereArgs: [epoch, seq]);
            final it = await tx.query('intent', where: 'id=?', whereArgs: [d['intent_id']]);
            if (it.isNotEmpty && it.single['state'] == 'current' && it.single['semantic'] != 'none') {
              final ns = await _newDelivery(tx, d['intent_id'] as String);
              return Res('NewDelivery', {'seq': ns});
            }
            return const Res('Ok');
          case WorkObs.queryFailed:
            final gate = d['retry_at_ms'] as int?;
            final now = env.wallMs();
            if (gate == null || gate <= now) {
              await tx.update('delivery', {'retry_at_ms': now + config.applyBackoffMs},
                  where: 'epoch=? AND seq=?', whereArgs: [epoch, seq]);
            }
            return const Res('ScheduleWait');
          case WorkObs.corrupt:
            await tx.update('delivery', {'state': 'retired', 'finish_reason': 'corrupt'},
                where: 'epoch=? AND seq=?', whereArgs: [epoch, seq]);
            await _requestEval(tx, ctl);
            return const Res('Corrupt');
        }
      });

  // ---------------------------------------------------------------- unit_retry (§6.1)

  /// 실제 결과 하나당 outcome ID 하나. 같은 ID 재생은 카운터/시각을 다시 올리지 않는다.
  Future<Res> recordUnitOutcome({
    required String dbUuid,
    required String unit,
    required String workIdentity,
    required String outcomeId,
    required String kind, // progress | yield | noProgress
    required String requestId,
  }) => _op(requestId, 'unitOutcome', (tx, ctl) async {
    return _recordOutcomeIn(tx, dbUuid, unit, workIdentity, outcomeId, kind);
  });

  Future<Res> _recordOutcomeIn(
    DatabaseExecutor tx,
    String dbUuid,
    String unit,
    String workIdentity,
    String outcomeId,
    String kind,
  ) async {
    final r = await tx.query('unit_retry',
        where: 'db_uuid=? AND unit=? AND work_identity=?',
        whereArgs: [dbUuid, unit, workIdentity]);
    if (r.isNotEmpty && r.single['last_outcome_id'] == outcomeId) {
      return Res('Ok', {'retry_at': r.single['retry_at_ms'], 'dup': true});
    }
    final now = env.wallMs();
    var count = r.isEmpty ? 0 : r.single['no_progress_count'] as int;
    int? retryAt;
    switch (kind) {
      case 'progress':
        count = 0;
        retryAt = null;
      case 'yield':
        count = 0;
        retryAt = now + config.evaluationDelayMs; // 결과 시점+30초 고정
      default:
        count += 1;
        retryAt = backoffAt(now, count, config);
    }
    await tx.insert('unit_retry', {
      'db_uuid': dbUuid,
      'unit': unit,
      'work_identity': workIdentity,
      'no_progress_count': count,
      'retry_at_ms': retryAt,
      'last_outcome_id': outcomeId,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    return Res('Ok', {'retry_at': retryAt});
  }

  /// 계약 r1 `recordUnitOutcome(handle, …)`. [handle]은 **원 자식 유닛의 handle**이며
  /// 실제 End 완료(Ended, end_reason=ended) 뒤에만 받는다. Reserved/Running/Revoking/Fenced,
  /// driver handle 대체, 옛 process/DB/부모 결과는 거절한다. 새 body/쓰기 권한은 발급하지
  /// 않는다. 키의 unit은 원 자식의 값으로 고정되고 실제 결과 ID별 1회만 갱신한다.
  /// kind: progress | yield | noProgress | waitExternal | blocked
  /// (WaitExternal/Blocked는 새 retry를 만들지 않고 이미 고정된 하한을 줄이지 않는다).
  Future<Res> recordUnitOutcomeForHandle({
    required String handle,
    required String workIdentity,
    required String outcomeId,
    required String kind,
    required String requestId,
  }) => _op(requestId, 'unitOutcomeH', (tx, ctl) async {
    final r = await tx.query('participant', where: 'handle=?', whereArgs: [handle]);
    if (r.isEmpty) return const Res('Foreign');
    final p = r.single;
    if (p['is_driver'] == 1) return const Res('Invalid', {'why': 'driver_handle'});
    if (p['process_epoch'] != ctl['process_epoch']) return const Res('Stale');
    if (p['db_uuid'] != ctl['bound_db_uuid']) return const Res('Stale', {'why': 'db'});
    if (p['state'] != 'ended' || p['end_reason'] != 'ended') {
      return const Res('InvalidTransition', {'why': 'child_not_actually_ended'});
    }
    final parent = p['parent_handle'];
    if (parent == null) return const Res('InvalidTransition', {'why': 'no_parent'});
    final pr = await tx.query('participant', where: 'handle=?', whereArgs: [parent]);
    if (pr.isEmpty || pr.single['state'] != 'running') {
      return const Res('InvalidTransition', {'why': 'parent_not_running'});
    }
    final db = p['db_uuid'] as String;
    final unit = p['unit'] as String;
    if (kind == 'waitExternal' || kind == 'blocked') {
      final cur = await tx.query('unit_retry',
          where: 'db_uuid=? AND unit=? AND work_identity=?',
          whereArgs: [db, unit, workIdentity]);
      return Res('Ok', {'retry_at': cur.isEmpty ? null : cur.single['retry_at_ms']});
    }
    return _recordOutcomeIn(tx, db, unit, workIdentity, outcomeId, kind);
  });

  /// 계약 r1 `dbResetObserved(handle, observedDbUuid|null)`: 현재 Running handle의 원 binding만
  /// 자동 내부 stop/revoke/reset 대기로 보낸다. terminal/old handle은 현재 상태를 바꾸지 않는다.
  Future<Res> dbResetObservedBy(String requestId, String handle, String? observedUuid) =>
      _op(requestId, 'dbResetObserved', (tx, ctl) async {
        final r = await tx.query('participant', where: 'handle=?', whereArgs: [handle]);
        if (r.isEmpty) return const Res('Foreign');
        final p = r.single;
        if (p['state'] != 'running' || p['db_uuid'] != ctl['bound_db_uuid']) {
          return const Res('Ok', {'noop': true});
        }
        if (observedUuid != null && observedUuid == ctl['bound_db_uuid']) {
          return const Res('Ok');
        }
        if (ctl['reset_state'] == 'InProgress') return const Res('ResetInProgress');
        await _internalStop(tx, requestId);
        await _obsoleteCurrent(tx, ctl, 'db_changed');
        await _setCtl(tx, {'reset_state': 'InProgress'});
        return const Res('Mismatch');
      });

  Future<int?> unitLowerBound(String dbUuid, String unit, String workIdentity) async {
    final r = await _db!.query('unit_retry',
        where: 'db_uuid=? AND unit=? AND work_identity=?',
        whereArgs: [dbUuid, unit, workIdentity]);
    return r.isEmpty ? null : r.single['retry_at_ms'] as int?;
  }

  // ---------------------------------------------------------------- 폐기된 공개 API (T13)

  Future<Res> wakeIssue() async => const Res('Unsupported');
  Future<Res> wakeSubmit() async => const Res('Unsupported');
  Future<Res> wakeAck() async => const Res('Unsupported');

  Future<void> close() async {
    await _db?.close();
    _db = null;
  }
}
