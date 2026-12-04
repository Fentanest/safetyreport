import '../gate/access_evidence.dart';
import '../gate/status_verification.dart';
import '../update_requirement.dart';
import '../upload_pause.dart';
import '../client_notice.dart';
import '../cloud_availability.dart';
import '../../services/native_work_scheduler.dart';
import '../notify/user_action_notifier.dart';
import '../diagnostics/runtime_diagnostics.dart';
// 자정 업로드 스케줄 (contracts/community-ingest/schedule.md).
//
// 기준 Asia/Seoul 00:00. 한국은 DST 가 없어 KST = UTC+9 고정으로 계산한다.
// dueKey(t) = "midnight:" + kst_date(t) — t 시점에 이미 지난 가장 최근 KST 자정.
// nextDueAt(t) = t 보다 엄격히 늦은 다음 KST 자정.
// shouldRun: runs[dueKey] 가 succeeded 면 false, running+lease 유효면 false, 그 밖 true.
// 이전 날짜 누락은 따로 실행하지 않는다(최신 키 하나만 — 미ACK 전체를 보내므로).
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart' show PlatformException;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';
import 'package:workmanager/workmanager.dart';

import '../community_store.dart';
import '../community_store.dart' as community_store;
import '../../services/community_auth_config.dart';
import 'community_uploader.dart';

const String communityPeriodicUniqueName = 'community-upload-periodic';
const String communityPeriodicTaskName = 'community-upload-periodic';
const String communityMidnightUniqueName = 'community-midnight';
const String communityMidnightTaskName = 'community-midnight';

/// (t + 9h) 의 UTC 날짜 → due key.
String dueKey(DateTime nowUtc) {
  final kst = nowUtc.toUtc().add(const Duration(hours: 9));
  final date =
      '${kst.year.toString().padLeft(4, '0')}-${kst.month.toString().padLeft(2, '0')}-${kst.day.toString().padLeft(2, '0')}';
  return 'midnight:$date';
}

/// due key → 그 KST 날짜 00:00 = UTC 전날 15:00.
DateTime dueAtUtc(String key) {
  final date = key.substring('midnight:'.length);
  final parts = date.split('-');
  final day = DateTime.utc(
    int.parse(parts[0]),
    int.parse(parts[1]),
    int.parse(parts[2]),
  );
  return day.subtract(const Duration(hours: 9));
}

/// t 보다 엄격히 늦은 다음 KST 자정 (UTC).
DateTime nextDueAt(DateTime nowUtc) {
  final t = nowUtc.toUtc();
  var candidate = dueAtUtc(dueKey(t));
  if (!candidate.isAfter(t)) {
    candidate = candidate.add(const Duration(days: 1));
  }
  // 자정 정확히는 다음 날 키의 due 이다.
  final nextDayKey = dueKey(candidate.add(const Duration(seconds: 1)));
  return dueAtUtc(nextDayKey);
}

/// [runs] = schedule_key → {state, lease_until?}.
bool shouldRun(DateTime nowUtc, Map<String, Map<String, Object?>>? runs) {
  final key = dueKey(nowUtc);
  final run = (runs ?? {})[key];
  if (run == null) return true;
  if (run['state'] == 'succeeded') return false;
  if (run['state'] == 'running') {
    final until = run['lease_until']?.toString();
    if (until != null && until.compareTo(isoUtc(nowUtc)) > 0) return false;
    return true;
  }
  return true;
}

/// 1시간 periodic + 자정 one-off. 주기는 native KEEP/정의 변경 UPDATE로 실행 시각을 보존한다.
const communityRecoveryTaskName = 'community-cloud-recovery';
const communityRecoveryUniqueName = 'community-cloud-recovery-v1';

/// 과거(또는 지금) 마감을 받았을 때 대신 쓰는 최소 지연 — 결함 2: probe 가 아직 진행 중인 채로 지난
/// `nextAttemptAt` 을 그대로 넘기면 delay=0 REPLACE 로 즉시 재등록해 같은 자리에서 로컬 재실행
/// 루프가 생긴다. 남은 probe lease(최대 45초)보다 여유 있게 30초를 둔다.
const Duration cloudRecoveryMinDelay = Duration(seconds: 30);

/// [scheduleCloudRecovery] 의 지연 계산을 바로 시험할 수 있게 뺀 순수 함수.
Duration cloudRecoveryDelay(DateTime deadline, DateTime now) {
  final delay = deadline.difference(now);
  return delay > Duration.zero ? delay : cloudRecoveryMinDelay;
}

/// Best effort: Android may defer this for Doze/battery constraints. The durable
/// deadline is authoritative; an early OS invocation still cannot send HTTP.
Future<bool> scheduleCloudRecovery(
  DateTime deadline, {
  DateTime Function()? now,
}) async {
  try {
    final delay = cloudRecoveryDelay(deadline, (now ?? DateTime.now)());
    await const NativeWorkScheduler().registerOneOffTask(
      communityRecoveryUniqueName,
      communityRecoveryTaskName,
      initialDelay: delay,
      constraints: Constraints(networkType: NetworkType.connected),
      // A running recovery task can request its successor without cancelling
      // its own engine or mistaking KEEP of itself for a future reservation.
      existingWorkPolicy: ExistingWorkPolicy.replace,
    );
    return true;
  } catch (_) {
    return false;
  }
}

/// Collection finishes its own work before a fresh upload worker sends.
Future<void> reserveCommunityUploadWake() =>
    const NativeWorkScheduler().registerOneOffTask(
      'community-upload-wake-v3',
      communityPeriodicTaskName,
      constraints: Constraints(networkType: NetworkType.connected),
      existingWorkPolicy: ExistingWorkPolicy.keep,
    );

Future<void> registerBackgroundJobs() async {
  try {
    await const NativeWorkScheduler().registerPeriodicTask(
      communityPeriodicUniqueName,
      communityPeriodicTaskName,
      frequency: const Duration(hours: 1),
      constraints: Constraints(networkType: NetworkType.connected),
      existingWorkPolicy: ExistingPeriodicWorkPolicy.keep,
    );
  } catch (_) {
    // 플러그인이 없는 환경(테스트 등)에서는 조용히 넘어간다.
  }
  await registerMidnightTask();
}

/// 기기(설치)별 자정 분산 오프셋 영속 키. PC `community_schedule.py` 의 `CronTrigger(00:00 Asia/Seoul)`
/// 은 모든 PC 가 같은 순간 기동한다 — 모바일도 다음 KST 자정 one-off 가 정확히 00:00:00 에 몰리던 것을
/// 설치마다 한 번 뽑아 영속 저장한 오프셋(0~1800초)만큼 늦춰 분산한다(공용 원칙).
@visibleForTesting
const String communityMidnightOffsetPrefsKey =
    'community_midnight_offset_seconds_v1';

/// 오프셋 상한(초) — 30분.
const int communityMidnightOffsetMaxSeconds = 1800;

/// 이 기기의 자정 분산 오프셋(초). 처음 한 번만 무작위로 뽑고 이후에는 영속 저장된 값을 그대로 쓴다
/// (앱·백그라운드 isolate 가 SharedPreferences 로 같은 값을 본다).
@visibleForTesting
Future<int> midnightOffsetSeconds({Random? random}) async {
  final prefs = await SharedPreferences.getInstance();
  final existing = prefs.getInt(communityMidnightOffsetPrefsKey);
  if (existing != null) return existing;
  final offset = (random ?? Random()).nextInt(
    communityMidnightOffsetMaxSeconds + 1,
  );
  await prefs.setInt(communityMidnightOffsetPrefsKey, offset);
  return offset;
}

/// [registerMidnightTask] 의 지연 계산을 바로 시험할 수 있게 뺀 순수 함수 — 다음 KST 자정까지
/// 남은 시간 + 이 기기의 분산 오프셋(0~1800초). 음수가 되지 않게 0 으로 바닥을 둔다.
Duration midnightTaskDelay(DateTime nowUtc, int offsetSeconds) {
  final delay =
      nextDueAt(nowUtc).difference(nowUtc) + Duration(seconds: offsetSeconds);
  return delay.isNegative ? Duration.zero : delay;
}

/// 다음 KST 자정 one-off 를 (다시) 예약한다. 자정 작업이 끝날 때마다 백그라운드에서도 불러 다음 날이 끊기지 않게 한다.
/// [offsetSecondsOverride] 는 시험 전용(기기별 영속 오프셋을 거치지 않고 바로 지정).
Future<void> registerMidnightTask({
  DateTime? now,
  @visibleForTesting int? offsetSecondsOverride,
}) async {
  try {
    final t = (now ?? DateTime.now()).toUtc();
    final offset = offsetSecondsOverride ?? await midnightOffsetSeconds();
    await const NativeWorkScheduler().registerOneOffTask(
      communityMidnightUniqueName,
      communityMidnightTaskName,
      initialDelay: midnightTaskDelay(t, offset),
      constraints: Constraints(networkType: NetworkType.connected),
      existingWorkPolicy: ExistingWorkPolicy.replace,
    );
  } catch (_) {}
}

/// Client 전환·로그아웃 시 해제.
Future<void> cancelBackgroundJobs() async {
  try {
    await const NativeWorkScheduler().cancelByUniqueName(
      communityRecoveryUniqueName,
    );
    await const NativeWorkScheduler().cancelByUniqueName(
      communityPeriodicUniqueName,
    );
    await const NativeWorkScheduler().cancelByUniqueName(
      communityMidnightUniqueName,
    );
  } catch (error) {
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.channel,
      RuntimeDiagStage.error,
      code: error is PlatformException && error.code == 'shared_work_fenced'
          ? 'cancel_background_jobs_fenced'
          : 'cancel_background_jobs_failed',
      error: error,
    );
  }
}

typedef UploadRunner = Future<UploadRunResult> Function(String trigger);

/// OS·resume 경로 보충 실행(PC `community_schedule.run_midnight` 와 같은 순서). 그날 key 를 한 트랜잭션에서 확인·선점하고
/// (실행별 고유 owner, 10분 lease), 업로드 뒤 **그 owner 일 때만** 결과를 적는다 — 다른 isolate 의 같은 이유 실행이
/// 동시에 돌거나 늦게 끝난 쪽이 앞선 결과를 덮지 않는다. 반환: succeeded(이미 끝남 포함) | deferred | failed.
Future<String> catchUp(
  String reason, {
  required CommunityStore store,
  required UploadRunner runUpload,
  DateTime? now,
  String? namespace,
}) async {
  final t = (now ?? DateTime.now()).toUtc();
  final key = dueKey(t);
  final context = await store.activeContext();
  if (context == null) return 'deferred';
  // context 표에는 namespace 열이 없다 — capture·uploader 와 같은 규칙(공개 설정 URL)으로 계산한다.
  final projectNamespace =
      namespace ??
      community_store.projectNamespace(
        CommunityAuthConfig.fromEnvironment.supabaseUrl,
      );
  final fingerprint = context['contributor_fingerprint']?.toString() ?? '';
  final localDatasetId = await store.localDatasetId();
  final epoch = int.tryParse('${context['writer_epoch']}') ?? 0;
  final keyArgs = [projectNamespace, fingerprint, localDatasetId, epoch, key];
  const keyWhere =
      'project_namespace=? AND contributor_fingerprint=? AND local_dataset_id=? AND writer_epoch=? AND schedule_key=?';
  final owner = 'scheduler:$reason:${newUuidV4()}';
  final claimed = await store.transaction((tx) async {
    final rows = await tx.rawQuery(
      'SELECT state, lease_until, attempts FROM schedule_runs WHERE $keyWhere',
      keyArgs,
    );
    final runs = rows.isEmpty
        ? null
        : {
            key: <String, Object?>{
              'state': rows.first['state'],
              'lease_until': rows.first['lease_until'],
            },
          };
    if (!shouldRun(t, runs)) {
      return rows.first['state'] == 'succeeded' ? 'succeeded' : 'deferred';
    }
    await tx.insert('schedule_runs', {
      'project_namespace': projectNamespace,
      'contributor_fingerprint': fingerprint,
      'local_dataset_id': localDatasetId,
      'writer_epoch': epoch,
      'schedule_key': key,
      'scheduled_date_kst': key.substring('midnight:'.length),
      'due_at_utc': isoUtc(dueAtUtc(key)),
      'state': 'running',
      'attempts':
          (rows.isEmpty ? 0 : int.tryParse('${rows.first['attempts']}') ?? 0) +
          1,
      'last_attempt_at': isoUtc(t),
      'lease_owner': owner,
      'lease_until': isoUtc(t.add(const Duration(minutes: 10))),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    return null;
  });
  if (claimed != null) return claimed;
  UploadRunResult result;
  try {
    result = await runUpload('midnight');
  } catch (e) {
    // 예외여도 key 를 lease 만료까지 running 으로 두지 않는다(내 owner 일 때만 failed 기록 — PC run_midnight 와 같음)
    result = UploadRunResult(
      runId: '',
      result: 'failed',
      errorCode: e.runtimeType.toString(),
    );
  }
  final state = midnightState(result.result);
  // PC run_midnight 와 같다: 보류·실패 사유는 오류 코드, 없으면 결과 코드. 다른 실행이 이어받았으면(lease 만료 뒤) 덮지 않는다.
  await store.db.rawUpdate(
    'UPDATE schedule_runs SET state=?, finished_at=?, deferred_reason=?, lease_owner=NULL, lease_until=NULL, run_id=? '
    'WHERE $keyWhere AND lease_owner=?',
    [
      state,
      isoUtc(DateTime.now().toUtc()),
      state == 'succeeded' ? null : (result.errorCode ?? result.result),
      result.runId.isEmpty ? null : result.runId,
      ...keyArgs,
      owner,
    ],
  );
  return state;
}

/// 자정 실행 결과. 보낼 자료가 없거나 해당 전송이 끝났으면 그날 실행을 마친다.
/// 대기·cooldown·다른 실행·인증/동의·게이트·예산 초과는 다음 기회로 넘긴다.
String midnightState(String result) {
  switch (result) {
    case 'sent':
    case 'server_superseded':
    case 'no_pending':
      return 'succeeded';
    case 'not_due':
    case 'cooldown':
    case 'busy_other_run':
    case 'needs_auth':
    case 'needs_consent':
    case 'blocked_gate':
    case 'more_pending':
      return 'deferred';
    default:
      return 'failed';
  }
}

/// 게이트 캐시(600초 이내 성공) 기반 판정. T5 의 CommunityGate 가 닿지 않는
/// 경로(지도 패널·백그라운드)에서 uploader 의 requireFresh 를 만족한다.
class CacheGateCheck
    implements
        CommunityGateCheck,
        CommunityScopeFence,
        BackgroundUploadGateCheck {
  CacheGateCheck({
    this.store,
    this.background = false,
    DateTime Function()? now,
    Future<AccessBinding?> Function()? readBinding,
  }) : clock = now ?? DateTime.now,
       _readBinding = readBinding;
  final CommunityStore? store;
  final bool background;
  final DateTime Function() clock;
  final Future<AccessBinding?> Function()? _readBinding;
  String? _fingerprint;
  bool _denied = false;
  AccessAttempt? _attempt;
  String? _boundIdentity;
  @override
  String? get contributorFingerprint => _fingerprint;
  @override
  Future<bool> requireFresh() async {
    if (_denied) {
      await flush();
      _fingerprint = null;
      return false;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final proof = AccessEvidence.decode(
        prefs.getString(processingIdentityKey),
      );
      if (proof != null &&
          proof['access_revision'] !=
              (prefs.getString(accessRevisionKey) ?? '0')) {
        _fingerprint = null;
        _blocked = 'gate_invalidated';
        return false;
      }
      if (prefs.getBool(UserActionNotifier.prefsWriterSuperseded) == true) {
        _fingerprint = null;
        _blocked = 'writer_superseded';
        return false;
      }
      if (store != null &&
          await AccessEvidence(store!, prefs).rejection() != null) {
        _blocked = 'gate_invalidated';
        _fingerprint = null;
        return false;
      }
      if (background && store != null) {
        final binding =
            await (_readBinding?.call() ??
                AccessBinding.current(store!, prefs));
        if (binding == null ||
            await AccessEvidence(
                  store!,
                  prefs,
                ).valid(binding, clock(), upload: true) ==
                null ||
            (await UpdateRequirement.load(prefs)).locked ||
            await UploadPause.read(store!) != null) {
          _blocked = 'gate_not_fresh';
          _fingerprint = null;
          return false;
        }
        await ClientNotice.load(store!);
        if (ClientNotice.current.value?['level'] == 'required') {
          _blocked = 'client_upgrade_required';
          _fingerprint = null;
          return false;
        }
        if (binding.context['state'] != 'active') {
          _blocked = 'gate_not_fresh';
          _fingerprint = null;
          return false;
        }
        _attempt = await AccessEvidence(store!, prefs).begin();
        _boundIdentity = binding.identity;
        _fingerprint = binding.owner;
        _blocked = null;
        return true;
      }
      final fresh = await isGateCacheFresh(prefs, clock());
      final raw = jsonDecode(
        prefs.getString('community_gate_cache_v1') ?? '{}',
      );
      _fingerprint = fresh && raw is Map ? raw['owner'] as String? : null;
      _blocked = fresh ? null : _cachedState(prefs) ?? 'gate_not_fresh';
      return fresh;
    } catch (_) {
      _fingerprint = null;
      _blocked = 'gate_not_fresh';
      return false;
    }
  }

  @override
  Future<bool> allowStatusFailure() async =>
      background &&
      !(await CloudAvailability.shared?.coolingDown() ?? false) &&
      await requireFresh();

  @override
  Future<bool> permitsV3() async {
    if (!background) return true;
    if (store != null && await hasPendingStatusVerification(store!.db)) {
      return false;
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final cache = AccessEvidence.decode(
      prefs.getString('community_gate_cache_v1'),
    );
    return cache?['owner'] == _fingerprint &&
        await isGateCacheFresh(prefs, clock());
  }

  String? _blocked;
  Future<void>? _pendingWrite;

  @override
  String? get blockedState => _blocked;

  /// 무효화 기록이 끝날 때까지 기다린다 — 백그라운드 작업은 isolate 가 끝나기 전에 부른다(기록이 사라지지 않게).
  Future<void> flush() => _pendingWrite ?? Future<void>.value();

  /// 403·철회 수신: 캐시를 무효로 기록해 다른 isolate(앱·다음 백그라운드 작업)도 보게 한다.
  /// 앱 게이트는 다음 확인(60초 poll·requireFresh)에서 중앙 상태로 다시 쓴다.
  @override
  void invalidate(String reason) {
    _blocked = 'invalidated:$reason';
    _denied = true;
    final ownerAtRequest = _fingerprint;
    final previous = _pendingWrite;
    _pendingWrite = () async {
      if (previous != null) await previous;
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      if (store != null && _attempt != null) {
        final current =
            await (_readBinding?.call() ??
                AccessBinding.current(store!, prefs));
        if (current?.identity != _boundIdentity ||
            !await AccessEvidence(store!, prefs).attemptCurrent(_attempt!)) {
          return;
        }
      }
      if (store != null) {
        await AccessEvidence(store!, prefs).reject(
          explicitAccessDenial(reason) ? reason : 'needs_foreground',
          expectedWorkGeneration: _attempt?.work,
          expectedLocal: _attempt?.local,
        );
      }
      if (store == null) {
        final currentCache = AccessEvidence.decode(
          prefs.getString('community_gate_cache_v1'),
        );
        if (ownerAtRequest != null && currentCache?['owner'] != ownerAtRequest) {
          return;
        }
        await prefs.setString(accessRevisionKey, newUuidV4());
      }
      final proof = AccessEvidence.decode(
        prefs.getString(processingIdentityKey),
      );
      await prefs.setString(
        'community_gate_cache_v1',
        jsonEncode({
          'state': 'invalidated:$reason',
          'verified_at': clock().millisecondsSinceEpoch,
          'owner': proof?['owner'],
          'last_success_at': proof?['last_success_at'],
        }),
      );
    }().then<void>((_) {}, onError: (_) {});
  }
}

String? _cachedState(SharedPreferences prefs) {
  try {
    final decoded = jsonDecode(
      prefs.getString('community_gate_cache_v1') ?? '',
    );
    final state = decoded is Map ? decoded['state'] : null;
    return state is String && state != 'ok' ? state : null;
  } catch (_) {
    return null;
  }
}

/// 게이트 캐시 읽기 (T5 가 쓰는 키 — REQUESTS.md 참조).
///
/// `community_gate_cache_v1` = {state, verified_at(ms epoch)}. state=ok 이고
/// 600초 이내일 때만 true.
Future<bool> isGateCacheFresh(SharedPreferences prefs, DateTime now) async {
  try {
    final raw = prefs.getString('community_gate_cache_v1');
    if (raw == null) return false;
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return false;
    if (decoded['state'] != 'ok') return false;
    final verifiedAt = int.tryParse('${decoded['verified_at']}');
    if (verifiedAt == null) return false;
    final age = now.millisecondsSinceEpoch - verifiedAt;
    return age >= 0 && age <= 600 * 1000;
  } catch (_) {
    return false;
  }
}
