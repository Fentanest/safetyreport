import '../services/native_work_scheduler.dart';
// 업로드 일시 중지(서버 점검) — CLIENT-RULES 5절(2-9).
//
// 서버가 본체다: 중지 중이면 업로드·manifest·진행 보고가 DB 쓰기 전에 503 `maintenance` 로 끝난다.
// 이 앱은 그 판정을 미리 알고 덜 두드린다.
// - 받는 곳: status 의 `ingest.paused`·`pause_message`·`resume_at`(키가 없으면 저장값 유지), 업로드·manifest 의 503 maintenance.
// - 저장: community.db `meta.upload_pause`(백그라운드 isolate 도 같은 파일을 읽는다). 앱 재시작·백그라운드에서도 지킨다.
// - 중지 동안: 업로더·1회 전송·진행 보고를 멈춘다(업로드 시도 0회). 재개 시각이 있으면 그 시각 + 0~120초에
//   WorkManager 1회 작업으로 한 번만 깨워 status 를 확인한다. 재개 시각이 없으면 평소 status 확인을 기다린다.
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:workmanager/workmanager.dart';

import 'community_store.dart';
import 'diagnostics/runtime_diagnostics.dart';

/// 재개 확인 1회 작업(WorkManager). `background_login_check.dart` 의 디스패처가 업로드 작업과 같은 경로로 처리한다.
const String uploadResumeTaskName = 'community-upload-resume';
const String uploadResumeUniqueName = 'community-upload-resume-v1';

/// 재개 시각 뒤 무작위로 더 기다리는 상한(모든 기기가 같은 초에 몰리지 않게).
const int uploadResumeJitterMaxSeconds = 120;

/// 재개 시각이 없는 503 의 기본 Retry-After(초). 이 값으로 타이머를 걸지는 않는다(평소 status 를 기다림).
const int uploadPauseDefaultRetrySeconds = 600;

class UploadPause {
  const UploadPause({
    required this.paused,
    required this.source,
    required this.savedAt,
    this.resumeAt,
    this.wakeAt,
    this.message,
  });

  final bool paused;

  /// 재개 시각(UTC epoch 초). null 이면 운영자가 올릴 때까지.
  final int? resumeAt;

  /// 재개 확인을 깨울 시각 = 재개 시각 + 0~120초(epoch 초). 같은 재개 시각이면 처음 뽑은 값을 유지한다.
  final int? wakeAt;

  /// 운영자 문구(평문). 화면에서 HTML 로 해석하지 않는다.
  final String? message;

  /// 'status' | '503' | [unreadableSource]
  final String source;
  final int savedAt;

  static const metaKey = 'upload_pause';

  /// 이 isolate 의 화면 표시용(상단 배너). 저장·읽기 때마다 갱신한다.
  static final ValueNotifier<UploadPause?> current = ValueNotifier(null);

  /// 시험용 무작위 주입.
  @visibleForTesting
  static Random random = Random.secure();

  Map<String, Object?> toJson() => {
    'paused': paused,
    'resume_at': resumeAt,
    'wake_at': wakeAt,
    'message': message,
    'source': source,
    'saved_at': savedAt,
  };

  static UploadPause? fromJson(Object? raw) {
    if (raw is! Map || raw['paused'] != true) return null;
    int? asInt(Object? v) => v is num ? v.toInt() : null;
    final message = raw['message'];
    final source = raw['source'];
    return UploadPause(
      paused: true,
      resumeAt: asInt(raw['resume_at']),
      wakeAt: asInt(raw['wake_at']),
      message: message is String && message.trim().isNotEmpty ? message : null,
      source: source is String ? source : 'status',
      savedAt: asInt(raw['saved_at']) ?? 0,
    );
  }

  /// 저장된 중지 판정(없으면 null). 깨진 값은 없는 것으로 본다(중지로 오인해 업로드를 영원히 막지 않는다).
  /// 저장소를 읽지 못한 것은 값이 아니다: 중지 여부를 모르므로 보내기 쪽에는 중지로 돌려
  /// 막고(`source: 'unreadable'`), 화면 배너는 마지막 실제 판독을 그대로 둔다(서버가 중지했다고
  /// 보이지 않게). 둘 다 진단을 남긴다.
  static Future<UploadPause?> read(CommunityStore store) async {
    final String? text;
    try {
      text = await store.meta(metaKey);
    } catch (error) {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.backgroundCheck,
        RuntimeDiagStage.error,
        code: 'upload_pause_unreadable',
        error: error,
      );
      return UploadPause(paused: true, source: unreadableSource, savedAt: 0);
    }
    UploadPause? value;
    if (text != null) {
      try {
        value = fromJson(jsonDecode(text));
      } on FormatException catch (error) {
        RuntimeDiagnostics.emit(
          RuntimeDiagEvent.backgroundCheck,
          RuntimeDiagStage.error,
          code: 'upload_pause_malformed',
          error: error,
        );
        value = null;
      }
    }
    _publish(value);
    return value;
  }

  /// [read]가 저장소를 읽지 못했을 때의 출처(서버 판정 아님).
  static const unreadableSource = 'unreadable';

  static Future<bool> isPaused(CommunityStore store) async =>
      (await read(store)) != null;

  static void _publish(UploadPause? value) {
    final before = current.value;
    if (before?.paused == value?.paused &&
        before?.resumeAt == value?.resumeAt &&
        before?.message == value?.message) {
      return;
    }
    current.value = value;
  }

  static int? _epoch(Object? iso) {
    if (iso is! String || iso.isEmpty) return null;
    final parsed = DateTime.tryParse(iso);
    return parsed == null
        ? null
        : parsed.toUtc().millisecondsSinceEpoch ~/ 1000;
  }

  static String? _text(Object? value) =>
      value is String && value.trim().isNotEmpty ? value : null;

  /// status 응답 반영. 반환: 'paused'(중지 저장·갱신) | 'resumed'(중지가 풀림) | 'unchanged'.
  /// `ingest.paused` 키가 없거나 bool 이 아니면(서버가 설정을 읽지 못함) 저장값을 그대로 둔다.
  static Future<String> applyStatus(
    CommunityStore store,
    Map<String, Object?> status, {
    DateTime? now,
  }) async {
    final ingest = status['ingest'];
    if (ingest is! Map || !ingest.containsKey('paused')) return 'unchanged';
    final paused = ingest['paused'];
    if (paused is! bool) return 'unchanged';
    final before = await read(store);
    if (!paused) {
      // 운영자가 재개했다(예정보다 일찍이어도): 503 maintenance 로 미뤄 둔 행을 곧바로 다시 올릴 수 있게 한다(D4).
      final released = await releaseMaintenanceRows(store, now: now);
      if (before == null) return released > 0 ? 'resumed' : 'unchanged';
      await clear(store);
      return 'resumed';
    }
    await _save(
      store,
      before,
      resumeAt: _epoch(ingest['resume_at']),
      message: _text(ingest['pause_message']),
      source: 'status',
      now: now,
    );
    return before == null ? 'paused' : 'unchanged';
  }

  /// 업로드·manifest·진행 보고가 받은 503 `maintenance`. [error] 는 응답 본문의 `error` 객체.
  /// 503 쪽 문구가 없으면 저장된 운영자 문구(status 로 받은 것)를 지우지 않는다(R1-10).
  static Future<UploadPause> applyMaintenance(
    CommunityStore store,
    Map<String, Object?>? error, {
    DateTime? now,
  }) async {
    final before = await read(store);
    return _save(
      store,
      before,
      resumeAt: _epoch(error?['resume_at']),
      message: _text(error?['pause_message']) ?? before?.message,
      source: '503',
      now: now,
    );
  }

  /// 503 maintenance 로 `retry_wait` 에 둔 행의 다음 시도 시각을 지금으로 되돌린다(재개 확인 뒤, D4).
  /// 바꾼 행 수를 돌려준다. 실패해도 던지지 않는다(행은 원래 시각에 다시 올라간다).
  static Future<int> releaseMaintenanceRows(
    CommunityStore store, {
    DateTime? now,
  }) async {
    try {
      final at = isoUtc((now ?? DateTime.now()).toUtc());
      return await store.db.rawUpdate(
        "UPDATE outbox SET next_retry_at=? WHERE state='retry_wait'"
        " AND last_error_code='maintenance' AND (next_retry_at IS NULL OR next_retry_at>?)",
        [at, at],
      );
    } catch (_) {
      return 0;
    }
  }

  /// 재개 확인 status 를 한 번 부르는 곳(포그라운드는 게이트 갱신). 백그라운드 isolate 에서는 null.
  static Future<void> Function()? statusProbe;

  /// 재개 확인을 다시 부르기 전 최소 간격(D4: 지연 0 반복 금지).
  static const probeGap = Duration(seconds: 60);

  static int? _lastProbeAt;

  @visibleForTesting
  static void resetProbeForTest() => _lastProbeAt = null;

  /// 재개 시각(+지터)이 지났는데 아직 중지로 남아 있으면 status 를 한 번 불러 본다(60초에 한 번까지, D4).
  /// 풀렸으면 true. 부르지 않았거나(간격·확인할 곳 없음) 실패했거나 아직 중지면 false — 그때 호출자는
  /// 다음 시도를 지금 + [probeGap] 이상으로 둔다.
  static Future<bool> probeResume(CommunityStore store, {DateTime? now}) async {
    final t = (now ?? DateTime.now()).toUtc().millisecondsSinceEpoch ~/ 1000;
    final probe = statusProbe;
    final last = _lastProbeAt;
    if (probe == null || (last != null && t - last < probeGap.inSeconds)) {
      return false;
    }
    _lastProbeAt = t;
    try {
      await probe();
    } catch (_) {
      return false;
    }
    return await read(store) == null;
  }

  /// 응답 본문(바이트·문자열·디코드된 값)에서 503 maintenance 의 `error` 객체를 꺼낸다. 아니면 null.
  static Map<String, Object?>? maintenanceError(Object? body) {
    Object? decoded = body;
    try {
      if (body is List<int>) decoded = jsonDecode(utf8.decode(body));
      if (body is String) decoded = jsonDecode(body);
    } catch (_) {
      return null;
    }
    if (decoded is! Map) return null;
    final error = decoded['error'];
    if (error is! Map || error['code'] != 'maintenance') return null;
    return error.cast<String, Object?>();
  }

  static Future<UploadPause> _save(
    CommunityStore store,
    UploadPause? before, {
    required int? resumeAt,
    required String? message,
    required String source,
    DateTime? now,
  }) async {
    final t = (now ?? DateTime.now()).toUtc();
    final wakeAt = resumeAt == null
        ? null
        : (before?.resumeAt == resumeAt && before?.wakeAt != null)
        ? before!.wakeAt
        : resumeAt + random.nextInt(uploadResumeJitterMaxSeconds + 1);
    final value = UploadPause(
      paused: true,
      resumeAt: resumeAt,
      wakeAt: wakeAt,
      message: message,
      source: source,
      savedAt: t.millisecondsSinceEpoch ~/ 1000,
    );
    await store.setMeta(metaKey, jsonEncode(value.toJson()));
    _publish(value);
    if (wakeAt != null && wakeAt != before?.wakeAt) {
      await scheduleResumeWake(value, now: t);
    } else if (wakeAt == null && before?.wakeAt != null) {
      await cancelResumeWake();
    }
    return value;
  }

  static Future<void> clear(CommunityStore store) async {
    try {
      await store.db.delete('meta', where: 'key=?', whereArgs: [metaKey]);
    } catch (_) {}
    _publish(null);
    await cancelResumeWake();
  }

  /// 재개 확인까지 남은 시간(재개 시각이 없으면 null — 타이머를 걸지 않는다).
  Duration? wakeDelay(DateTime now) {
    final at = wakeAt;
    if (at == null) return null;
    final left = at - now.toUtc().millisecondsSinceEpoch ~/ 1000;
    return Duration(seconds: left < 0 ? 0 : left);
  }

  /// 시험에서 WorkManager 대신 쓴다.
  @visibleForTesting
  static Future<void> Function(Duration delay)? scheduleForTest;

  /// 재개 확인 1회 작업(초기 지연 = 남은 시간 + 지터). 연장되면 새 시각으로 바꾼다(replace).
  static Future<void> scheduleResumeWake(
    UploadPause pause, {
    DateTime? now,
  }) async {
    final delay = pause.wakeDelay(now ?? DateTime.now());
    // 재개 시각이 이미 지났는데도 중지로 남아 있으면(서버가 판정을 못 줌) 곧바로 다시 깨우지 않는다 —
    // 평소 status 확인(주기 작업·앱 복귀)이 풀어 준다. 같은 자리에서 도는 재예약을 막는다.
    if (delay == null || delay == Duration.zero) return;
    final hook = scheduleForTest;
    if (hook != null) {
      await hook(delay);
      return;
    }
    try {
      await const NativeWorkScheduler().registerOneOffTask(
        uploadResumeUniqueName,
        uploadResumeTaskName,
        initialDelay: delay,
        constraints: Constraints(networkType: NetworkType.connected),
        existingWorkPolicy: ExistingWorkPolicy.replace,
      );
    } catch (_) {}
  }

  static Future<void> cancelResumeWake() async {
    if (scheduleForTest != null) return;
    try {
      await const NativeWorkScheduler().cancelByUniqueName(
        uploadResumeUniqueName,
      );
    } catch (_) {}
  }
}

/// 상단 배너 문구(2-13). 시각은 기기 시간대 KST "오전/오후 h시 m분", 오늘이 아니면 "10월 23일 오전 9시".
String uploadPauseBannerText(UploadPause pause, {DateTime? now}) {
  final at = pause.resumeAt;
  if (at == null) {
    return '서버 점검 중이라 신고 공유를 잠시 멈췄어요. 점검이 끝나면 자동으로 다시 공유해요.';
  }
  return '서버 점검 중이라 신고 공유를 잠시 멈췄어요. ${kstClockLabel(at, now: now)}에 자동으로 다시 공유해요.';
}

/// epoch 초 → KST "오후 3시 30분" / 날짜가 오늘(KST)이 아니면 "10월 23일 오전 9시". 0분이면 분을 뺀다.
String kstClockLabel(int epochSeconds, {DateTime? now}) {
  const kst = Duration(hours: 9);
  final t = DateTime.fromMillisecondsSinceEpoch(
    epochSeconds * 1000,
    isUtc: true,
  ).add(kst);
  final today = (now ?? DateTime.now()).toUtc().add(kst);
  final sameDay =
      t.year == today.year && t.month == today.month && t.day == today.day;
  final half = t.hour < 12 ? '오전' : '오후';
  final hour12 = t.hour % 12 == 0 ? 12 : t.hour % 12;
  final clock = t.minute == 0
      ? '$half $hour12시'
      : '$half $hour12시 ${t.minute}분';
  return sameDay ? clock : '${t.month}월 ${t.day}일 $clock';
}
