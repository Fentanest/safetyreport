// 회귀: 재시도 파일 경로 생성/정리가 정상 종료와 의도적 실패 뒤에도 잔여 0.
// 제품이 실제로 부르는 경로(CaptureRetryStore.addIntent/removeIntent)로
// 형제 `.events-v1` 폴더까지 만든 뒤 정리한다. 모든 단언은 시험별 상위 임시 폴더
// 안에서만 하여 병렬 실행(--concurrency=4)에서도 서로 간섭하지 않는다.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/capture/capture_retry_store.dart';

/// 시험별 상위 폴더. addTearDown에서 통째로 지운다.
Directory _probeRoot() {
  final root = Directory.systemTemp.createTempSync('sr_retry_probe_');
  addTearDown(() {
    if (root.existsSync()) root.deleteSync(recursive: true);
  });
  return root;
}

/// [root] 안의 재시도 관련 잔여(재시도 파일·형제 `.events-v1`·구 경로 파일/폴더).
List<FileSystemEntity> _retryResidue(Directory root) =>
    root.listSync(recursive: true).where((e) {
      final name = e.path.split(Platform.pathSeparator).last;
      return name == 'community_capture_retry.json' ||
          name == 'community_capture_retry.json.events-v1' ||
          name.startsWith('sr-optlink-retry-');
    }).toList();

void main() {
  test('정상 종료: 재시도 파일·events-v1 잔여 0, 다른 파일 보존', () async {
    final root = _probeRoot();
    final sentinel = File('${root.path}/sentinel.txt');
    sentinel.writeAsStringSync('keep');

    final retryDir = Directory('${root.path}/retry')..createSync();
    final retryFile = File('${retryDir.path}/community_capture_retry.json');
    // 제품 경로 그대로: 의도 기록이 형제 `.events-v1` 폴더를 만든다.
    await CaptureRetryStore.addIntent(retryFile, 'R1', 'capture_pending');
    expect(
      Directory('${retryFile.path}.events-v1').existsSync(),
      isTrue,
      reason: '제품 경로는 형제 폴더를 만든다',
    );
    await CaptureRetryStore.removeIntent(retryFile, 'R1');

    // 정리(시험 종료 시 addTearDown이 하는 일과 같음) 뒤 잔여 확인.
    retryDir.deleteSync(recursive: true);
    expect(_retryResidue(root), isEmpty, reason: '재시도 관련 잔여 0');
    expect(sentinel.existsSync(), isTrue, reason: '같은 폴더의 다른 파일은 보존한다');
  });

  test('의도적 실패 뒤에도 재시도 파일·events-v1 잔여 0', () async {
    final root = _probeRoot();
    final retryDir = Directory('${root.path}/retry')..createSync();
    Object? caught;
    try {
      final retryFile = File('${retryDir.path}/community_capture_retry.json');
      await CaptureRetryStore.addIntent(retryFile, 'R1', 'capture_pending');
      expect(
        Directory('${retryFile.path}.events-v1').existsSync(),
        isTrue,
        reason: '제품 경로는 형제 폴더를 만든다',
      );
      expect(1, 2, reason: '의도적 실패: 실패 뒤 정리를 검증한다');
    } on TestFailure catch (e) {
      caught = e;
    } finally {
      if (retryDir.existsSync()) retryDir.deleteSync(recursive: true);
    }
    expect(caught, isNotNull, reason: '의도적 실패가 실제로 발생해야 한다');
    expect(_retryResidue(root), isEmpty, reason: '실패 뒤에도 재시도 관련 잔여 0');
  });

  test('옛 경로(구 armSession)는 잔여를 남긴다: 정리가 필요한 이유', () async {
    final root = _probeRoot();
    // 수리 전 armSession이 하던 일: TMPDIR 바로 아래 파일 + 형제 폴더.
    // 여기서는 시험별 상위 폴더 안에 재현한다.
    final legacy = File(
      '${root.path}/sr-optlink-retry-${DateTime.now().microsecondsSinceEpoch}.json',
    );
    await CaptureRetryStore.addIntent(legacy, 'R1', 'capture_pending');
    expect(
      _retryResidue(root),
      isNotEmpty,
      reason: '옛 경로는 정리 없이는 잔여가 남는다(수리 필요의 증거)',
    );
    // 이 시험이 만든 누수는 여기서 직접 치운다(root 정리의 대조).
    if (legacy.existsSync()) legacy.deleteSync();
    final sibling = Directory('${legacy.path}.events-v1');
    if (sibling.existsSync()) sibling.deleteSync(recursive: true);
    expect(_retryResidue(root), isEmpty);
  });
}
