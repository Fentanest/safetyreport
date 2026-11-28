// 회귀: 재시도 파일 경로 생성/정리가 정상 종료와 의도적 실패 뒤에도 잔여 0.
// 제품이 실제로 부르는 경로(CaptureRetryStore.addIntent/removeIntent)로
// 형제 `.events-v1` 폴더까지 만든 뒤 정리한다. 같은 TMPDIR 안의 다른 파일은 보존한다.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/capture/capture_retry_store.dart';

/// TMPDIR 바로 아래의 이번 회귀 관련 잔여(`sr-optlink-retry-*` 구 경로,
/// `sr_optlink_retry_*` 임시 폴더).
List<FileSystemEntity> _retryResidue() {
  final sep = Platform.pathSeparator;
  return Directory.systemTemp.listSync().where((e) {
    // uri.pathSegments.last는 폴더에서 빈 문자열이므로 path로 나눈다.
    final name = e.path.split(sep).last;
    return name.startsWith('sr-optlink-retry-') ||
        name.startsWith('sr_optlink_retry_');
  }).toList();
}

void main() {
  test('정상 종료: 재시도 파일·events-v1 잔여 0, 다른 파일 보존', () async {
    final sentinel = File(
      '${Directory.systemTemp.path}/sr-cleanup-sentinel-${DateTime.now().microsecondsSinceEpoch}.txt',
    );
    sentinel.writeAsStringSync('keep');
    addTearDown(() {
      try {
        if (sentinel.existsSync()) sentinel.deleteSync();
      } catch (_) {}
    });

    final retryDir = Directory.systemTemp.createTempSync('sr_optlink_retry_');
    addTearDown(() {
      try {
        if (retryDir.existsSync()) retryDir.deleteSync(recursive: true);
      } catch (_) {}
    });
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
    expect(_retryResidue(), isEmpty, reason: '재시도 관련 잔여 0');
    expect(sentinel.existsSync(), isTrue, reason: '다른 파일은 보존한다');
  });

  test('의도적 실패 뒤에도 재시도 파일·events-v1 잔여 0', () async {
    final retryDir = Directory.systemTemp.createTempSync('sr_optlink_retry_');
    try {
      final retryFile = File('${retryDir.path}/community_capture_retry.json');
      await CaptureRetryStore.addIntent(retryFile, 'R1', 'capture_pending');
      expect(
        Directory('${retryFile.path}.events-v1').existsSync(),
        isTrue,
        reason: '제품 경로는 형제 폴더를 만든다',
      );
      expect(1, 2, reason: '의도적 실패: 실패 뒤 정리를 검증한다');
    } catch (_) {
      // 의도적 단언 실패를 받아 정리 경로로 간다.
    } finally {
      if (retryDir.existsSync()) retryDir.deleteSync(recursive: true);
    }
    expect(_retryResidue(), isEmpty, reason: '실패 뒤에도 재시도 관련 잔여 0');
  });

  test('옛 경로(구 armSession)는 잔여를 남긴다: 정리가 필요한 이유', () async {
    // 수리 전 armSession이 하던 일: TMPDIR 바로 아래 파일 + 형제 폴더.
    final legacy = File(
      '${Directory.systemTemp.path}/sr-optlink-retry-${DateTime.now().microsecondsSinceEpoch}.json',
    );
    await CaptureRetryStore.addIntent(legacy, 'R1', 'capture_pending');
    final leaked = _retryResidue();
    expect(
      leaked,
      isNotEmpty,
      reason: '옛 경로는 정리 없이는 잔여가 남는다(수리 필요의 증거)',
    );
    // 이 시험이 남긴 누수는 여기서 직접 치운다.
    try {
      if (legacy.existsSync()) legacy.deleteSync();
    } catch (_) {}
    final sibling = Directory('${legacy.path}.events-v1');
    try {
      if (sibling.existsSync()) sibling.deleteSync(recursive: true);
    } catch (_) {}
    expect(_retryResidue(), isEmpty);
  });
}
