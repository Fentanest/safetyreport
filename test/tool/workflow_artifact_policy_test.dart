import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// PROJECT_RULES.md "GitHub Actions artifact" (2026-10-30 사용자 지시): 계정 artifact 용량 한도에 걸려
// alpha 업로드가 실패했다. 모든 artifact 는 보존 1일, 같은 워크플로 안에서 받아 쓰는 artifact 는 다 쓴 뒤 지운다.
void main() {
  final workflows = Directory('.github/workflows')
      .listSync()
      .whereType<File>()
      .where((f) => f.path.endsWith('.yml') || f.path.endsWith('.yaml'))
      .toList();

  test('workflow files are found', () {
    expect(workflows, isNotEmpty);
  });

  for (final file in workflows) {
    final name = file.uri.pathSegments.last;
    final lines = file.readAsLinesSync();

    test('$name: every upload-artifact keeps artifacts for 1 day', () {
      for (var i = 0; i < lines.length; i++) {
        if (!lines[i].contains('actions/upload-artifact')) continue;
        final indent = lines[i].indexOf('uses:');
        // 같은 step(다음 `- ` 항목 전)의 with: 블록에서 retention-days 를 찾는다.
        String? retention;
        for (var j = i + 1; j < lines.length; j++) {
          final line = lines[j];
          final trimmed = line.trimLeft();
          if (trimmed.isEmpty || trimmed.startsWith('#')) continue;
          final lineIndent = line.length - trimmed.length;
          if (lineIndent < indent) break;
          final m = RegExp(r'^retention-days:\s*(\S+)').firstMatch(trimmed);
          if (m != null) retention = m.group(1);
        }
        expect(
          retention,
          '1',
          reason: '$name:${i + 1} upload-artifact 에 retention-days: 1 이 없습니다',
        );
      }
    });

    test('$name: dist/ uploads exclude the signed AAB/APK copies', () {
      // build_android_release.sh 가 dist/ 에 AAB·APK 를 복사한다. mapping artifact 에 섞이면 AAB 가 두 번 올라간다.
      for (var i = 0; i < lines.length; i++) {
        if (!RegExp(r'^\s+dist/\s*$|path:\s*dist/?\s*$').hasMatch(lines[i])) {
          continue;
        }
        final block = lines.skip(i).take(4).join('\n');
        expect(
          block,
          allOf(contains('!dist/**/*.aab'), contains('!dist/**/*.apk')),
          reason: '$name:${i + 1} dist/ 를 올릴 때 AAB·APK 를 빼야 합니다',
        );
      }
    });

    test('$name: artifacts downloaded in the same workflow are deleted', () {
      final text = lines.join('\n');
      if (!text.contains('actions/download-artifact')) return;
      expect(
        text,
        contains('cleanup-artifacts:'),
        reason:
            '$name 은 artifact 를 받아 쓰므로 다 쓴 뒤 지우는 cleanup-artifacts job 이 있어야 합니다',
      );
      expect(text, contains('actions: write'));
      expect(text, contains('-X DELETE "repos/\$REPO/actions/artifacts/\$id"'));
    });

    test('$name: staging recovery reads the AAB from a separate artifact', () {
      final text = lines.join('\n');
      if (!text.contains('recover_staging_internal.py')) return;
      // mapping artifact에는 AAB가 없다(main 3758c2a7). 회수 경로는 별도 -aab artifact를 받아 --aab로 넘겨야 한다.
      expect(
        text,
        contains('--aab'),
        reason: '$name 의 recover_staging_internal.py 호출에 --aab 이 없습니다',
      );
      expect(
        text,
        contains('-aab'),
        reason: '$name 의 recover 경로는 별도 -aab artifact 를 내려받아야 합니다',
      );
    });

    test('$name: release builds pass the Integrity project number', () {
      // M1b P1-A: 정식 proof 필수화에 따라 production/alpha 빌드도 승인된 public
      // project number를 환경변수(PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER)로 받아야
      // 한다. staging 전용 값을 하드코딩하거나 staging flavor로 우회하지 않는다.
      final text = lines.join('\n');
      if (!text.contains('build_android_release.sh')) return;
      expect(
        text,
        contains('PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER'),
        reason: '$name 은 build_android_release.sh 에 project number 를 넘겨야 합니다',
      );
    });
  }

  test('build_android_release.sh: production validates and injects the project number',
      () {
    // M1b P1-A: production 분기는 staging과 같은 환경변수 경로로 검증·주입하고,
    // 없으면 빌드 단계에서 실패한다.
    final text = File('build_android_release.sh').readAsStringSync();
    final prodStart = text.indexOf('production)');
    final stagingStart = text.indexOf('staging)', prodStart);
    expect(stagingStart, greaterThan(prodStart));
    final prodBranch = text.substring(prodStart, stagingStart);
    expect(prodBranch, contains('PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER'));
    expect(
      prodBranch,
      contains('--dart-define=PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER='),
    );
    expect(prodBranch, contains('exit 1'));
  });
}
