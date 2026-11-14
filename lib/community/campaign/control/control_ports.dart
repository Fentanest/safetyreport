// native가 구현할 경계 (Kotlin 단계). Dart 참조 구현과 시험 대역이 같은 계약을 쓴다.
library;

import 'dart:io';
import '../../../services/file_storage.dart';

import 'control_types.dart';
import 'control_v2_transport.dart';

/// Production v2 calls carry the original typed intent and synchronous consumer.
/// Resource UUIDs, work tickets and business outcome IDs remain separate types
/// of identity; no string request ID can be remapped into a fresh sequence.
abstract interface class CampaignRequestPort {
  ControlRequestIntent request({
    required String method,
    required Map<String, Object?> payload,
    required String consumerOwner,
    required ControlV2Reducer consume,
    void Function(ControlRequestIntent)? onCancelled,
  });
  Future<ControlV2Result> executeRequest(ControlRequestIntent request);
}

/// 프로세스 수명 전체 exclusive lock (원문 §1.1). 해제는 프로세스 종료뿐이다.
abstract class ProcessLifeLock {
  /// 획득했으면 true. 실패/불명은 false (우회 초기화 금지).
  Future<bool> tryAcquire();
}

/// dart:io 파일 lock. 다른 프로세스가 잡고 있으면 실패한다.
/// (같은 프로세스 안의 여러 engine 직렬화는 native singleton의 몫.)
class FileProcessLifeLock implements ProcessLifeLock {
  FileProcessLifeLock(this.path);
  final String path;
  RandomAccessFile? _held;

  @override
  Future<bool> tryAcquire() async {
    if (_held != null) return true;
    final file = await DatabaseFiles.processLifeLock(path);
    if (file == null) return false;
    _held = file;
    return true;
  }
}

/// WorkManager 어댑터 경계. campaign 경로에는 REPLACE/cancel이 존재하지 않는다.
abstract class CampaignWorkPort {
  Future<WorkObs> getWorkInfo(String requestUuid);

  /// 고유 이름 + 고정 UUID + KEEP. 실제 완료까지 await.
  Future<void> enqueueKeep({
    required String requestUuid,
    required String uniqueName,
    required int delayMs,
    required Map<String, Object?> input,
  });
}
