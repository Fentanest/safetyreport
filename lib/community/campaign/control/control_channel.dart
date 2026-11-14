// M1f Dart 쪽 platform channel 클라이언트 (native 계약: status/sol-m1c.md 'M1f native 계약').
//
// 채널 `com.fentanest.mysafetyreport/campaign_control_v1`, StandardMethodCodec.
// 모든 호출은 `protocol:1`, 변경 호출은 재사용하지 않는 UUID requestId를 싣는다.
// 응답 `{code, grant, replayed, ...}`에서 `grant:true`만 최초 body/transaction 실행권이다.
// PlatformException 코드는 [ControlError]로 올린다.
library;

import 'package:flutter/services.dart';

import '../../diagnostics/runtime_diagnostics.dart';

import 'control_ledger.dart' show CampaignControlPort;
import 'control_types.dart';
import 'control_ports.dart' show CampaignRequestPort;
import 'control_v2_transport.dart';
import 'ownership.dart';

const campaignControlChannelName =
    'com.fentanest.mysafetyreport/campaign_control_v1';

/// 호출 경계: 실제는 MethodChannel.invokeMethod, 시험은 fake native.
typedef ControlInvoker =
    Future<Map<Object?, Object?>?> Function(
      String method,
      Map<String, Object?> args,
    );

ControlInvoker methodChannelInvoker([MethodChannel? channel]) {
  final ch = channel ?? const MethodChannel(campaignControlChannelName);
  return (method, args) {
    // A background isolate cannot create an independent owner registry for this engine.
    // Until a root-broker proxy is attached it must wait without native mutations.
    if (RootIsolateToken.instance == null) {
      throw ControlError('Unavailable', 'root_broker_unavailable');
    }
    return ch.invokeMapMethod<Object?, Object?>(method, args);
  };
}

/// 정상 응답 code (Astra 사전 대조 반영: Held·Released·InProgress 포함).
/// `grant:false`인 제어 호출의 정상 성공을 실패로 해석하지 않는다.
const controlNormalCodes = {
  'Ready',
  'Recovering',
  'Reserved',
  'Running',
  'Granted',
  'InUse',
  'Closed',
  'Ended',
  'Fenced',
  'Revoking',
  'Stopped',
  'Busy',
  'AlreadyEntered',
  'Coalesced',
  'Drained',
  'DrainedFenced',
  'Timeout',
  'NotHeld',
  'Lost',
  'RetryPlan',
  'Published',
  'Applied',
  'ScheduleWait',
  'Suspended',
  'RejectedObsolete',
  'AlreadyClaimed',
  'AlreadyFinished',
  'Held',
  'Released',
  'InProgress',
};

/// PlatformException 코드: Invalid, Unsupported, UnsupportedProcess, Unavailable,
/// Fault, StorageWait, Stale, Foreign, InvalidTransition, CapacityWait.
class ControlError implements Exception {
  ControlError(this.code, [this.message]);
  final String code;
  final String? message;
  @override
  String toString() =>
      'ControlError($code${message == null ? '' : ': $message'})';
}

class ControlReply {
  ControlReply(this.code, this.grant, this.replayed, this.data);
  final String code;
  final bool grant;
  final bool replayed;
  final Map<String, Object?> data;

  Res toRes() => Res(code, Map<String, Object?>.from(data));
}

class CampaignControlClient
    implements CampaignControlPort, CampaignRequestPort {
  CampaignControlClient(
    this._invoke, {
    required this.newRequestId,
    OwnershipBroker? broker,
    ControlV2Invoker? v2Invoke,
  }) : broker = broker ?? OwnershipBroker.engine,
       _v2Invoke = v2Invoke;
  final OwnershipBroker broker;
  final ControlV2Invoker? _v2Invoke;

  ControlV2Transport get transport =>
      broker.controlTransport(invoke: _v2Invoke);

  @override
  ControlRequestIntent request({
    required String method,
    required Map<String, Object?> payload,
    required String consumerOwner,
    required ControlV2Reducer consume,
    void Function(ControlRequestIntent)? onCancelled,
  }) => transport.intent(
    method: method,
    payload: payload,
    consumerOwner: consumerOwner,
    consume: consume,
    onCancelled: onCancelled,
  );

  @override
  Future<ControlV2Result> executeRequest(ControlRequestIntent request) =>
      transport.execute(request);

  static const executionCodes = {
    'beginBootstrap': 'Granted',
    'enterUnit': 'Running',
    'enterWrite': 'InUse',
    'enterProtected': 'InUse',
  };
  static const allowedCodes = <String, Set<String>>{
    'status': {'Ready', 'Recovering'},
    'processIncarnation': {'Ready', 'Recovering'},
    'beginBootstrap': {'Granted', 'Busy'},
    'bootstrapDbVerified': {'Ready'},
    'bootstrapActualEnd': {'Ended'},
    'enterOrCoalesceDriver': {'Reserved', 'Coalesced', 'Stopped'},
    'reserveUnit': {'Reserved', 'Stopped'},
    'enterUnit': {
      'Running',
      'AlreadyEntered',
      'Stopped',
      'Revoking',
      'Fenced',
      'Ended',
    },
    'heartbeat': {'Reserved', 'Running', 'Revoking', 'Fenced', 'Ended'},
    'revoke': {'Reserved', 'Running', 'Revoking', 'Fenced', 'Ended'},
    'end': {'Ended', 'Busy'},
    'beginWrite': {'Granted', 'Stopped'},
    'enterWrite': {'InUse', 'AlreadyEntered', 'Closed'},
    'abandonWrite': {'Closed'},
    'actualTxnEnd': {'Closed'},
    'acquireStop': {'Held', 'Busy'},
    'renewStop': {'Held', 'Lost'},
    'releaseStop': {'Released', 'Busy'},
    'drain': {'Drained', 'DrainedFenced', 'Timeout', 'NotHeld'},
    'beginProtected': {'Granted', 'Busy'},
    'enterProtected': {'InUse', 'AlreadyEntered', 'Closed'},
    'closeProtected': {'Closed'},
    'dbResetBegin': {'InProgress', 'Ready'},
    'dbResetComplete': {'Ready'},
    'dbResetObserved': {
      'Reserved',
      'Running',
      'Revoking',
      'Fenced',
      'Ended',
      'Stopped',
    },
    'requestEvaluation': {'Ready', 'Suspended'},
    'acquirePlanner': {'Granted', 'Busy', 'Stopped'},
    'releasePlanner': {'Released'},
    'publishPlan': {'Published', 'RetryPlan', 'ScheduleWait'},
    'finishDriverWithPlan': {'Published', 'RetryPlan', 'ScheduleWait', 'Busy'},
    'finishDriverWithoutPlan': {'Ended', 'Busy'},
    'recordUnitOutcome': {'Ready'},
    'unitRetry': {'Ready'},
    'repairPendingDeliveries': {'Applied', 'Ready', 'ScheduleWait'},
  };

  final ControlInvoker _invoke;
  final String Function() newRequestId;

  String? ledgerEpoch;
  String? processEpoch;
  String? engineId;

  Future<ControlReply> _call(
    String method,
    Map<String, Object?> args, {
    bool identity = true,
    bool mutating = true,
    String? requestId,
  }) async {
    if (broker.admissionsSealed &&
        (executionCodes.containsKey(method) ||
            const {
              'reserveUnit',
              'enterOrCoalesceDriver',
              'beginWrite',
              'beginProtected',
            }.contains(method))) {
      throw ControlError('Unavailable', 'completion_sealed');
    }
    final full = <String, Object?>{
      'protocol': 1,
      if (mutating) 'requestId': requestId ?? newRequestId(),
      if (identity && ledgerEpoch != null) 'ledgerEpoch': ledgerEpoch,
      if (identity && processEpoch != null) 'processEpoch': processEpoch,
      ...args,
    };
    final diagnosticCall = RuntimeDiagnostics.nextCall();
    try {
      if (mutating) {
        try {
          broker.recordRequest(method, full['requestId'] as String, {
            ...full,
            if (method != 'beginBootstrap') '_engineId': engineId,
          });
        } on StateError {
          throw ControlError('Invalid', 'request_identity_changed');
        }
      }
      RuntimeDiagnostics.control(
        RuntimeDiagStage.call,
        diagnosticCall,
        method,
        full,
      );
      final raw = await _invoke(method, full);
      if (raw == null || raw.keys.any((k) => k is! String)) {
        RuntimeDiagnostics.control(
          RuntimeDiagStage.reply,
          diagnosticCall,
          method,
          full,
          code: 'ProtocolUnknown',
          grant: false,
          replayed: false,
        );
        return ControlReply('ProtocolUnknown', false, false, const {});
      }
      final m = raw.cast<String, Object?>();
      final code = m['code'], grant = m['grant'];
      final replay = m.containsKey('replayed') ? m['replayed'] : false;
      if (code is! String ||
          grant is! bool ||
          replay is! bool ||
          (grant && replay) ||
          !(allowedCodes[method]?.contains(code) ?? false) ||
          (grant && executionCodes[method] != code)) {
        // Keep malformed wire fields intact for diagnostics; never normalize them into a grant.
        RuntimeDiagnostics.control(
          RuntimeDiagStage.reply,
          diagnosticCall,
          method,
          full,
          code: 'ProtocolUnknown',
          grant: false,
          replayed: false,
        );
        return ControlReply('ProtocolUnknown', false, false, m);
      }
      if (mutating) broker.confirmRequest(full['requestId'] as String);
      RuntimeDiagnostics.control(
        RuntimeDiagStage.reply,
        diagnosticCall,
        method,
        full,
        code: code,
        grant: grant,
        replayed: replay,
      );
      return ControlReply(code, grant, replay, m);
    } on PlatformException catch (e) {
      RuntimeDiagnostics.control(
        RuntimeDiagStage.error,
        diagnosticCall,
        method,
        full,
        code: e.code,
        error: e,
      );
      throw ControlError(e.code, e.message);
    } on ControlError catch (e) {
      RuntimeDiagnostics.control(
        RuntimeDiagStage.error,
        diagnosticCall,
        method,
        full,
        code: e.code,
        error: e,
      );
      rethrow;
    } catch (e) {
      RuntimeDiagnostics.control(
        RuntimeDiagStage.error,
        diagnosticCall,
        method,
        full,
        error: e,
      );
      rethrow;
    }
  }

  /// status/processIncarnation으로 epoch를 확보한다. Unknown은 empty가 아니다.
  Future<ControlReply> status() async {
    final r = await _call('status', const {}, identity: false, mutating: false);
    if (r.code != 'Ready' && r.code != 'Recovering') return r;
    ledgerEpoch = r.data['ledgerEpoch'] as String? ?? ledgerEpoch;
    processEpoch = r.data['processEpoch'] as String? ?? processEpoch;
    engineId = r.data['engineId'] as String? ?? engineId;
    broker.nativeIdentity = Map.unmodifiable({
      'ledgerEpoch': ledgerEpoch,
      'processEpoch': processEpoch,
      'engineId': engineId,
    });
    RuntimeDiagnostics.nativeSnapshot(r.data);
    return r;
  }

  Future<ControlReply> processIncarnation() =>
      _call('processIncarnation', const {}, identity: false, mutating: false);

  Future<ControlReply> beginBootstrap({String? requestId}) =>
      _call('beginBootstrap', const {}, identity: false, requestId: requestId);

  Future<ControlReply> bootstrapDbVerified({
    required String capability,
    required String dbUuid,
  }) => _call('bootstrapDbVerified', {
    'capability': capability,
    'dbUuid': dbUuid,
  });

  /// The foreground bootstrap owner ended its own bootstrap I/O WITHOUT a verified DB. [capability] is the one
  /// native granted, [requestId] and the original [ledgerEpoch]/[processEpoch] are fixed by the owner's bootstrap
  /// record, so a re-send after a lost reply is the SAME request. A reply code `Ended` means: that capability no
  /// longer exists. Never binds or creates anything.
  Future<ControlReply> bootstrapActualEnd({
    required String capability,
    required String requestId,
    required String ledgerEpoch,
    required String processEpoch,
  }) => _call('bootstrapActualEnd', {
    'capability': capability,
    'ledgerEpoch': ledgerEpoch,
    'processEpoch': processEpoch,
  }, requestId: requestId);

  Future<ControlReply> enterOrCoalesceDriver(
    String dbUuid, {
    String? requestId,
  }) =>
      _call('enterOrCoalesceDriver', {'dbUuid': dbUuid}, requestId: requestId);

  @override
  Future<Res> reserveUnit({
    required String requestId,
    required String unit,
    required String dbUuid,
    String? parentHandle,
    bool covered = true,
  }) async {
    // native 계약 r3: parentHandle은 같은 engine/process/DB의 Running driver UUID **필수**이고
    // null은 Invalid(참가자 생성 0)다. native를 부르기 전에 같은 결과로 거절한다.
    if (parentHandle == null || parentHandle.isEmpty) {
      throw ControlError('Invalid', 'parent_required');
    }
    return (await _call('reserveUnit', {
      'dbUuid': dbUuid,
      'parentHandle': parentHandle,
      'unit': unit,
      'covered': covered,
    }, requestId: requestId)).toRes();
  }

  @override
  Future<Res> enterUnit(String handle, String requestId) async => (await _call(
    'enterUnit',
    {'handle': handle},
    requestId: requestId,
  )).toRes();

  Future<ControlReply> heartbeat(String handle) =>
      _call('heartbeat', {'handle': handle});

  Future<ControlReply> revoke(String handle) =>
      _call('revoke', {'handle': handle});

  @override
  Future<Res> end(
    String handle,
    String requestId, {
    bool resourcesDone = true,
  }) async {
    if (!resourcesDone) return const Res('Busy'); // End는 자원 종료 뒤에만 호출한다
    return (await _call('end', {
      'handle': handle,
    }, requestId: requestId)).toRes();
  }

  @override
  Future<Res> beginWrite(String handle, String requestId) async => (await _call(
    'beginWrite',
    {'handle': handle, 'dbUuid': await _bound()},
    requestId: requestId,
  )).toRes();

  /// 현재 bound DB는 **매번 native 응답(status)에서** 읽는다. 캐시하지 않는다: DB reset
  /// (dbResetComplete)·새 driver 뒤에도 같은 client가 쓰이므로 옛 dbUuid를 보내면 native가 Stale로
  /// 거절한다(계약: 새 업무 허가는 요청 dbUuid와 현재 bound를 비교).
  Future<String?> _bound() async {
    final r = await status();
    return r.data['boundDbUuid'] as String?;
  }

  @override
  Future<Res> enterWrite(String permitId, String requestId) async =>
      (await _call('enterWrite', {
        'permitId': permitId,
      }, requestId: requestId)).toRes();

  @override
  Future<Res> abandonWrite(String permitId, String requestId) async =>
      (await _call('abandonWrite', {
        'permitId': permitId,
      }, requestId: requestId)).toRes();

  @override
  Future<Res> actualTxnEnd(String permitId, String requestId) async =>
      (await _call('actualTxnEnd', {
        'permitId': permitId,
      }, requestId: requestId)).toRes();

  Future<ControlReply> acquireStop({
    required String ownerId,
    required int ttlMs,
  }) => _call('acquireStop', {'ownerId': ownerId, 'ttlMs': ttlMs});

  Future<ControlReply> renewStop({
    required String barrierId,
    required String ownerId,
    required int generation,
    required int ttlMs,
  }) => _call('renewStop', {
    'barrierId': barrierId,
    'ownerId': ownerId,
    'generation': generation,
    'ttlMs': ttlMs,
  });

  Future<ControlReply> releaseStop({
    required String barrierId,
    required String ownerId,
    required int generation,
  }) => _call('releaseStop', {
    'barrierId': barrierId,
    'ownerId': ownerId,
    'generation': generation,
  });

  /// 단일 관찰. deadline까지의 재호출은 호출자(Dart) 몫이다.
  Future<ControlReply> drain({
    required String barrierId,
    required String ownerId,
    required int generation,
  }) => _call('drain', {
    'barrierId': barrierId,
    'ownerId': ownerId,
    'generation': generation,
  });

  Future<ControlReply> beginProtected({
    required String barrierId,
    required String ownerId,
    required int generation,
    required String dbUuid,
    required String kind, // community_prepare | personal_destructive | db_reset
  }) => _call('beginProtected', {
    'barrierId': barrierId,
    'ownerId': ownerId,
    'generation': generation,
    'dbUuid': dbUuid,
    'kind': kind,
  });

  Future<ControlReply> enterProtected(String permitId, {String? requestId}) =>
      _call('enterProtected', {'permitId': permitId}, requestId: requestId);

  Future<ControlReply> closeProtected(String permitId) =>
      _call('closeProtected', {'permitId': permitId});

  Future<ControlReply> dbResetBegin(String permitId, String newDbUuid) =>
      _call('dbResetBegin', {'permitId': permitId, 'newDbUuid': newDbUuid});

  Future<ControlReply> dbResetComplete(String permitId, String newDbUuid) =>
      _call('dbResetComplete', {'permitId': permitId, 'newDbUuid': newDbUuid});

  /// observedDbUuid null = 파일 유실/UUID 불명 (r1).
  Future<ControlReply> dbResetObserved(String handle, String? observedDbUuid) =>
      _call('dbResetObserved', {
        'handle': handle,
        'observedDbUuid': observedDbUuid,
      });

  Future<ControlReply> requestEvaluation({
    required String dbUuid,
    required String eventId,
  }) => _call('requestEvaluation', {'dbUuid': dbUuid, 'eventId': eventId});

  Future<ControlReply> acquirePlanner(String handle) =>
      _call('acquirePlanner', {'handle': handle});

  Future<ControlReply> releasePlanner(String handle) =>
      _call('releasePlanner', {'handle': handle});

  Map<String, Object?> _planArgs({
    required String handle,
    required String dbUuid,
    required IntentSemantic semantic,
    int? absDueMs,
    required int sampleNowMs,
    bool batteryNotLow = false,
  }) => {
    'handle': handle,
    'dbUuid': dbUuid,
    'semantic': switch (semantic) {
      IntentSemantic.ready => 'Ready',
      IntentSemantic.at => 'At',
      IntentSemantic.none => 'None',
    },
    if (semantic == IntentSemantic.at) 'absDueMs': absDueMs,
    'sampleNowMs': sampleNowMs,
    'constraints': {'batteryNotLow': batteryNotLow},
  };

  Future<ControlReply> publishPlan({
    required String handle,
    required String dbUuid,
    required IntentSemantic semantic,
    int? absDueMs,
    required int sampleNowMs,
    bool batteryNotLow = false,
  }) => _call(
    'publishPlan',
    _planArgs(
      handle: handle,
      dbUuid: dbUuid,
      semantic: semantic,
      absDueMs: absDueMs,
      sampleNowMs: sampleNowMs,
      batteryNotLow: batteryNotLow,
    ),
  );

  Future<ControlReply> finishDriverWithPlan({
    required String handle,
    required String dbUuid,
    required IntentSemantic semantic,
    int? absDueMs,
    required int sampleNowMs,
    required int sampleRevision,
    required WorkQuiescentProof proof,
    bool batteryNotLow = false,
  }) {
    _requireDriverProof(proof, handle, dbUuid: dbUuid);
    return _call('finishDriverWithPlan', {
      ..._planArgs(
        handle: handle,
        dbUuid: dbUuid,
        semantic: semantic,
        absDueMs: absDueMs,
        sampleNowMs: sampleNowMs,
        batteryNotLow: batteryNotLow,
      ),
      'sampleRevision': sampleRevision,
      'resourcesEnded': true,
    });
  }

  void _requireDriverProof(Object proof, String handle, {String? dbUuid}) {
    if (!broker.validatesDriverProof(
      proof,
      handle,
      dbUuid: dbUuid,
      identity: {
        'ledgerEpoch': ledgerEpoch,
        'processEpoch': processEpoch,
        'engineId': engineId,
      },
    )) {
      throw ControlError('Invalid', 'finish_proof_target_or_phase');
    }
  }

  /// 계약 outcome: stopped | failed | yield.
  ///
  /// [proof]는 driver의 업무 phase가 끝났음([WorkQuiescentProof]) 또는 자기 예약의 미실행 봉인
  /// ([NeverStartedOwnedProof])이다. `resourcesEnded:true`는 이 전용 encoder에서만 만든다.
  Future<ControlReply> finishDriverWithoutPlan(
    String handle,
    String outcome, {
    required Object proof,
  }) {
    if (proof is! WorkQuiescentProof && proof is! NeverStartedOwnedProof) {
      throw ControlError('Invalid', 'finish_proof_required');
    }
    _requireDriverProof(proof, handle);
    return _call('finishDriverWithoutPlan', {
      'handle': handle,
      'resourcesEnded': true,
      'outcome': outcome,
    });
  }

  @override
  Future<Res> finishDriverWithoutPlanIfStillLive(
    String handle,
    String outcome,
    String eventId,
    String dbUuid, {
    bool resourcesDone = true,
    Object? proof,
  }) async {
    // 전용 encoder: 정당한 driver proof 없이는 resourcesEnded:true를 만들지 않는다(public bool 우회 없음).
    if (proof is! WorkQuiescentProof && proof is! NeverStartedOwnedProof) {
      return const Res('Busy');
    }
    _requireDriverProof(proof!, handle, dbUuid: dbUuid);
    // Dart outcome → 계약 outcome. completed(계획 없는 정상 종료)에 대응하는 계약 값이
    // 없어 yield로 보낸다 (status 보고의 계약 차이 항목).
    final mapped = switch (outcome) {
      'failure' => 'failed',
      'stopped' || 'incomplete' => 'stopped',
      _ => 'yield',
    };
    return (await _call('finishDriverWithoutPlan', {
      'handle': handle,
      'resourcesEnded': true,
      'outcome': mapped,
    }, requestId: eventId)).toRes();
  }

  /// [handle]은 원 자식 유닛의 handle(실제 End 완료 뒤).
  /// outcome: Progress | Yield | NoProgress | WaitExternal | Blocked.
  Future<ControlReply> recordUnitOutcome({
    required String handle,
    required String workIdentity,
    required String outcomeId,
    required String outcome,
    required int nowMs,
  }) => _call('recordUnitOutcome', {
    'handle': handle,
    'workIdentity': workIdentity,
    'outcomeId': outcomeId,
    'outcome': outcome,
    'nowMs': nowMs,
  });

  /// r1 `unitRetry(dbUuid, unit, workIdentity)`: 고정 noProgressCount/retryAtMs 조회.
  /// 조회·재시작은 시각을 이동하지 않는다.
  Future<ControlReply> unitRetry({
    required String dbUuid,
    required String unit,
    required String workIdentity,
  }) => _call('unitRetry', {
    'dbUuid': dbUuid,
    'unit': unit,
    'workIdentity': workIdentity,
  }, mutating: false);

  Future<ControlReply> repairPendingDeliveries({int limit = 20}) =>
      _call('repairPendingDeliveries', {'limit': limit.clamp(1, 20)});
}
