// native 계약(status/sol-m1c.md 'M1f native 계약')을 Dart 참조 원장 위에 올린 가짜 native.
// 실제 native(Kotlin, sol-m1c)가 나오기 전까지 Dart 클라이언트·실행기의 대역이다.
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:safetyreport/community/campaign/control/control_executor.dart';
import 'package:safetyreport/community/campaign/control/control_ledger.dart';
import 'package:safetyreport/community/campaign/control/control_types.dart';

import 'control_harness.dart';

class FakeNative {
  FakeNative(this.h, {this.engineId = 'engine-fake-1'});
  final CH h;
  final String engineId;
  final calls = <String>[];
  final _seen = <String, String>{}; // requestId -> method|args

  CampaignControlLedger get l => h.l;

  Future<Map<Object?, Object?>?> invoke(String method, Map<String, Object?> args) async {
    calls.add(method);
    const known = {
      'processIncarnation', 'status', 'beginBootstrap', 'bootstrapDbVerified', 'bootstrapActualEnd',
      'enterOrCoalesceDriver', 'reserveUnit', 'enterUnit', 'heartbeat', 'revoke', 'end',
      'beginWrite', 'enterWrite', 'abandonWrite', 'actualTxnEnd', 'acquireStop', 'renewStop',
      'releaseStop', 'drain', 'beginProtected', 'enterProtected', 'closeProtected',
      'dbResetBegin', 'dbResetComplete', 'dbResetObserved', 'requestEvaluation',
      'acquirePlanner', 'releasePlanner', 'publishPlan', 'finishDriverWithPlan',
      'finishDriverWithoutPlan', 'repairPendingDeliveries', 'recordUnitOutcome', 'unitRetry',
    };
    if (!known.contains(method)) throw PlatformException(code: 'Unsupported', message: method);
    // 실제 native 입력 검증: 식별자 필드는 UUID여야 한다 (그렇지 않으면 Invalid).
    const uuidFields = ['requestId', 'outcomeId', 'eventId', 'handle', 'permitId', 'barrierId', 'parentHandle', 'capability'];
    final uuid = RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$');
    for (final k in uuidFields) {
      final v = args[k];
      if (v != null && (v is! String || !uuid.hasMatch(v))) {
        throw PlatformException(code: 'Invalid', message: '$k is not a UUID');
      }
    }
    if (args['protocol'] != 1) throw PlatformException(code: 'Invalid', message: 'protocol');
    const open = {'processIncarnation', 'status', 'beginBootstrap'};
    final mutating = !const {'processIncarnation', 'status', 'unitRetry'}.contains(method);
    final rid = args['requestId'] as String?;
    if (mutating) {
      if (rid == null || rid.isEmpty) throw PlatformException(code: 'Invalid', message: 'requestId');
      final sig = '$method|${jsonEncode({...args}..remove('requestId'))}';
      final prev = _seen[rid];
      if (prev != null && prev != sig) {
        throw PlatformException(code: 'Invalid', message: 'requestId reuse');
      }
      _seen[rid] = sig;
    }
    if (!open.contains(method)) {
      final c = await l.snapshotControl();
      if (args['ledgerEpoch'] != c['ledger_epoch'] || args['processEpoch'] != c['process_epoch']) {
        throw PlatformException(code: 'Stale', message: 'epoch');
      }
    }
    switch (l.currentHealth) {
      case ControlHealth.fault:
        if (method != 'status' && method != 'processIncarnation') {
          throw PlatformException(code: 'Fault');
        }
      case ControlHealth.cold:
        throw PlatformException(code: 'Unavailable');
      default:
    }
    final r = await _dispatch(method, args, rid ?? '');
    return r;
  }

  Map<Object?, Object?> _ok(String code, {bool grant = false, bool replay = false, Map<String, Object?> extra = const {}}) =>
      {'code': code, 'grant': grant && !replay, 'replayed': replay, ...extra};

  Never _err(String code, [String? m]) => throw PlatformException(code: code, message: m);

  Map<Object?, Object?> _fromRes(Res r, Map<String, String> codes,
      {Map<String, Object?> extra = const {}, bool grantOn = false}) {
    final replay = r.data['replay'] == true;
    final code = codes[r.status];
    if (code == null) {
      switch (r.status) {
        case 'Foreign':
          _err('Foreign');
        case 'InvalidTransition':
          _err('InvalidTransition');
        case 'Invalid':
          _err('Invalid');
        case 'Fault':
          _err('Fault');
        case 'Unavailable':
          _err('Unavailable');
        case 'CapacityWait':
          _err('CapacityWait');
        case 'Recovering':
          return _ok('Recovering', replay: replay);
        default:
          _err('Invalid', 'unmapped ${r.status}');
      }
    }
    return _ok(code, grant: grantOn, replay: replay, extra: extra);
  }

  Future<Map<Object?, Object?>> _dispatch(String m, Map<String, Object?> a, String rid) async {
    switch (m) {
      case 'status':
      case 'processIncarnation':
        final c = await l.snapshotControl();
        final b = await l.barrierState();
        return _ok(l.currentHealth == ControlHealth.ready ? 'Ready' : 'Recovering', extra: {
          'health': l.currentHealth.name,
          'ledgerEpoch': c['ledger_epoch'],
          'processEpoch': c['process_epoch'],
          'processIncarnation': c['process_epoch'],
          'engineId': engineId,
          'boundDbUuid': c['bound_db_uuid'],
          'resetState': c['reset_state'],
          'needsEvaluation': (c['evaluation_req_seq'] as int) > (c['evaluation_done_seq'] as int),
          'pendingEffects': (await l.pendingEffects()).length,
          'barrier': b?.name,
        });
      case 'beginBootstrap':
        if (l.currentHealth != ControlHealth.recovering) {
          throw PlatformException(code: 'InvalidTransition');
        }
        // Kotlin control.bootstrap lifetime: one capability at a time until bootstrapDbVerified succeeds,
        // bootstrapActualEnd (owner engine) or a new process. An unfinished one answers Busy.
        if (h.bootstrapCapability != null) return _ok('Busy');
        h.bootstrapCapability = rid;
        h.bootstrapEngine = engineId;
        return _ok('Granted', grant: true, extra: {'capability': rid});
      case 'bootstrapDbVerified':
        if (h.bootstrapCapability != a['capability'] || h.bootstrapEngine != engineId) {
          throw PlatformException(code: 'Foreign');
        }
        final r = await l.bootstrapDbVerified(rid, a['dbUuid'] as String);
        if (r.status == 'Ok') {
          h.bootstrapCapability = null;
          h.bootstrapEngine = null;
        }
        return _fromRes(r, {'Ok': 'Ready'});
      case 'bootstrapActualEnd':
        // Kotlin contract: carries the ORIGINAL capability (+ original epochs, checked above like identity()).
        // Reply 'Ended' = that capability no longer exists. Only the owning engine's CURRENT matching capability
        // is removed (Recovering only); anything else changes nothing and still confirms ours is gone.
        final cap = a['capability'];
        if (cap is! String) throw PlatformException(code: 'Invalid', message: 'capability');
        if (l.currentHealth == ControlHealth.recovering &&
            h.bootstrapEngine == engineId &&
            h.bootstrapCapability == cap) {
          h.bootstrapCapability = null;
          h.bootstrapEngine = null;
        }
        return _ok('Ended');
      case 'enterOrCoalesceDriver':
        final r = await l.enterOrCoalesceDriver(rid, a['dbUuid'] as String);
        if (r.status == 'Denied') return _denied(r);
        return _fromRes(r, {'Granted': 'Reserved', 'Coalesced': 'Coalesced'},
            extra: {'handle': r.data['handle']});
      case 'reserveUnit':
        if (a['parentHandle'] == null) _err('Invalid', 'parent_required'); // 계약 r3
        final r = await l.reserveUnit(
            requestId: rid, unit: a['unit'] as String, dbUuid: a['dbUuid'] as String,
            parentHandle: a['parentHandle'] as String?, covered: a['covered'] != false);
        if (r.status == 'Denied') return _denied(r);
        return _fromRes(r, {'Granted': 'Reserved'}, extra: {'handle': r.data['handle']});
      case 'enterUnit':
        final r = await l.enterUnit(a['handle'] as String, rid);
        if (r.status == 'Denied') return _denied(r);
        return _fromRes(r, {
          'FirstExecutionGrant': 'Running',
          'AlreadyEntered': 'AlreadyEntered',
          'Ended': 'Ended',
        }, grantOn: r.status == 'FirstExecutionGrant');
      case 'heartbeat':
        final r = await l.heartbeat(a['handle'] as String);
        return _fromRes(r, {'Ok': 'Running', 'Cancel': 'Revoking', 'Ended': 'Ended'});
      case 'revoke':
        final r = await l.revoke(a['handle'] as String, rid);
        final st = await h.pstate(a['handle'] as String);
        return _fromRes(r, {'Ok': switch (st) { 'ended' => 'Ended', 'fenced' => 'Fenced', 'revoking' => 'Revoking', _ => 'Running' }});
      case 'end':
        final r = await l.end(a['handle'] as String, rid);
        return _fromRes(r, {'Ok': 'Ended', 'Busy': 'Busy'});
      case 'beginWrite':
        final r = await l.beginWrite(a['handle'] as String, rid);
        if (r.status == 'Denied') return _denied(r);
        return _fromRes(r, {'Granted': 'Granted'}, extra: {'permitId': r.data['permit']});
      case 'enterWrite':
        final r = await l.enterWrite(a['permitId'] as String, rid);
        return _fromRes(r, {
          'FirstExecutionGrant': 'InUse',
          'AlreadyEntered': 'AlreadyEntered',
          'Closed': 'Closed',
          'Denied': 'Closed',
        }, grantOn: r.status == 'FirstExecutionGrant');
      case 'abandonWrite':
        return _fromRes(await l.abandonWrite(a['permitId'] as String, rid), {'Ok': 'Closed'});
      case 'actualTxnEnd':
        return _fromRes(await l.actualTxnEnd(a['permitId'] as String, rid), {'Ok': 'Closed'});
      case 'acquireStop':
        final ttl = a['ttlMs'] as int?;
        if (ttl == null || ttl < 1000 || ttl > 300000) _err('Invalid', 'ttlMs');
        final r = await l.acquireStop(a['ownerId'] as String, rid, ttlMs: ttl);
        return _fromRes(r, {'Acquired': 'Held', 'Busy': 'Busy'}, extra: {
          'barrierId': r.data['id'],
          'generation': r.data['gen'],
          'deadlineElapsedMs': r.data['deadline'],
        });
      case 'renewStop':
        final r = await l.renewStop(a['ownerId'] as String, a['barrierId'] as String, rid,
            ttlMs: a['ttlMs'] as int?);
        return _fromRes(r, {'Ok': 'Held', 'Lost': 'Lost'});
      case 'releaseStop':
        final r = await l.releaseStop(a['ownerId'] as String, a['barrierId'] as String, rid);
        return _fromRes(r, {'Ok': 'Released', 'Busy': 'Busy', 'Lost': 'Lost'});
      case 'drain':
        final r = await l.drain(a['ownerId'] as String, a['barrierId'] as String);
        if (r.status == 'Unknown') _err('StorageWait');
        return _fromRes(r, {
          'Drained': 'Drained',
          'DrainedFenced': 'DrainedFenced',
          'Timeout': 'Timeout',
          'NotHeld': 'NotHeld',
        }, extra: {'barrierId': a['barrierId'], 'generation': r.data['gen']});
      case 'beginProtected':
        final kind = switch (a['kind']) {
          'community_prepare' => PermitKind.communityPrepare,
          'personal_destructive' => PermitKind.personalDestructive,
          'db_reset' => PermitKind.dbReset,
          _ => _err('Invalid', 'kind'),
        };
        final r = await l.beginProtected(a['ownerId'] as String, a['barrierId'] as String, kind, rid);
        if (r.status == 'Rejected') {
          return _ok(r.data['why'] == 'barrier' ? 'NotHeld' : 'Busy');
        }
        return _fromRes(r, {'Granted': 'Granted'}, extra: {'permitId': r.data['permit']});
      case 'enterProtected':
        final r = await l.enterProtected(a['permitId'] as String, rid);
        return _fromRes(r, {
          'FirstExecutionGrant': 'InUse',
          'AlreadyEntered': 'AlreadyEntered',
          'Closed': 'Closed',
          'Denied': 'Closed',
        }, grantOn: r.status == 'FirstExecutionGrant');
      case 'closeProtected':
        return _fromRes(await l.closeProtected(a['permitId'] as String, rid), {'Ok': 'Closed'});
      case 'dbResetBegin':
        final r = await l.beginDbReset(rid, a['permitId'] as String, newUuid: a['newDbUuid'] as String);
        return _fromRes(r, {'Ok': 'InProgress'});
      case 'dbResetComplete':
        final r = await l.completeDbReset(rid, a['newDbUuid'] as String);
        return _fromRes(r, {'Ok': 'Ready'});
      case 'dbResetObserved':
        final r = await l.dbResetObservedBy(rid, a['handle'] as String, a['observedDbUuid'] as String?);
        return _fromRes(r, {'Ok': 'Ready', 'Mismatch': 'Stopped', 'ResetInProgress': 'Suspended'});
      case 'requestEvaluation':
        final r = await l.requestEvaluation(a['eventId'] as String, dbUuid: a['dbUuid'] as String);
        final c = await l.snapshotControl();
        return _fromRes(r, {'Ok': 'Ready'},
            extra: {'evaluationReqSeq': c['evaluation_req_seq'], 'evaluationDueMs': c['evaluation_due_ms']});
      case 'acquirePlanner':
        final r = await l.acquirePlanner(a['handle'] as String, rid);
        // 실제 native r1: Granted(grant:false) + plannerHandle/sampleRevision, Busy, Stopped
        if (r.status == 'Revoked') return _ok('Stopped');
        return _fromRes(r, {'Ok': 'Granted', 'Busy': 'Busy'},
            extra: {'plannerHandle': a['handle'], 'sampleRevision': r.data['req_seq']});
      case 'releasePlanner':
        return _fromRes(await l.releasePlanner(a['handle'] as String, rid), {'Ok': 'Released'});
      case 'publishPlan':
        final r = await l.publishPlan(
            handle: a['handle'] as String, goal: _goal(a), sampleNowMs: a['sampleNowMs'] as int,
            requestId: rid);
        return _fromRes(r, {'Published': 'Published', 'Revoked': 'Revoking'}, extra: {
          'intentId': r.data['intent'],
          'ticket': r.data['seq'] == null ? null : {'ledgerEpoch': r.data['epoch'], 'seq': r.data['seq']},
          'requestUuid': r.data['request_uuid'],
          'uniqueName': r.data['unique_name'],
        });
      case 'finishDriverWithPlan':
        final r = await l.finishDriverWithPlan(
            handle: a['handle'] as String, sampleReqSeq: a['sampleRevision'] as int,
            goal: _goal(a), sampleNowMs: a['sampleNowMs'] as int, requestId: rid, attempt: 1,
            resourcesDone: a['resourcesEnded'] == true);
        return _fromRes(r, {'Finished': 'Published', 'RetryPlan': 'RetryPlan', 'Revoked': 'Stopped', 'Busy': 'Busy'});
      case 'finishDriverWithoutPlan':
        final outcome = a['outcome'];
        final mapped = switch (outcome) {
          'failed' => 'failure',
          'stopped' => 'stopped',
          'yield' => 'completed',
          _ => _err('Invalid', 'outcome'),
        };
        final handle = a['handle'] as String;
        final dbUuid = (await l.rows('participant', where: 'handle=?', args: [handle])).first['db_uuid'] as String;
        final r = await l.finishDriverWithoutPlanIfStillLive(handle, mapped, rid, dbUuid,
            resourcesDone: a['resourcesEnded'] == true);
        return _fromRes(r, {'Ok': 'Ended', 'Finished': 'Ended', 'Busy': 'Busy'});
      case 'unitRetry':
        final at = await l.unitLowerBound(
            a['dbUuid'] as String, a['unit'] as String, a['workIdentity'] as String);
        return _ok('Ready', extra: {'retryAtMs': at});
      case 'recordUnitOutcome':
        final kind = switch (a['outcome']) {
          'Progress' => 'progress',
          'Yield' => 'yield',
          'NoProgress' => 'noProgress',
          'WaitExternal' => 'waitExternal',
          'Blocked' => 'blocked',
          _ => _err('Invalid', 'outcome'),
        };
        final r = await l.recordUnitOutcomeForHandle(
            handle: a['handle'] as String, workIdentity: a['workIdentity'] as String,
            outcomeId: a['outcomeId'] as String, kind: kind, requestId: rid);
        if (r.status == 'Stale') _err('Stale');
        return _fromRes(r, {'Ok': 'Ready'},
            extra: {'retryAtMs': r.data['retry_at']});
      case 'repairPendingDeliveries':
        final limit = (a['limit'] as int).clamp(1, 20);
        var applied = 0;
        for (final d in (await l.pendingEffects()).take(limit)) {
          final r = await repairDelivery(
              ledger: l, wm: h.wm, epoch: d['epoch'] as String, seq: d['seq'] as int,
              newRequestId: h.req, wallMs: () => h.wall);
          if (r.status == 'Applied') applied++;
        }
        return _ok('Applied', extra: {'applied': applied});
      default:
        _err('Unsupported', m);
    }
  }

  Map<Object?, Object?> _denied(Res r) {
    switch (r.data['why']) {
      case 'stopped':
      case 'revoked':
        return _ok('Stopped');
      case 'reset':
      case 'storage_wait':
        return _ok('Recovering');
      case 'db_mismatch':
        _err('Stale', 'db');
      default:
        return _ok(r.data['why'] == 'fenced' ? 'Fenced' : (r.data['why'] == 'revoking' ? 'Revoking' : 'Stopped'));
    }
  }

  PlanGoal _goal(Map<String, Object?> a) {
    final sem = switch (a['semantic']) {
      'Ready' => IntentSemantic.ready,
      'At' => IntentSemantic.at,
      'None' => IntentSemantic.none,
      _ => _err('Invalid', 'semantic'),
    };
    final due = sem == IntentSemantic.ready ? a['sampleNowMs'] as int : a['absDueMs'] as int?;
    final bat = ((a['constraints'] as Map?)?['batteryNotLow'] == true) ? 'battery' : 'c0';
    return PlanGoal(sem, due, bat);
  }
}
