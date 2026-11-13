# Android DB 백업·복원 실기기 관문

제품의 백업·복원·교환 복구 코드를 합성 DB로 확인하는 수동 시험이다. DB 스키마나 백업·복원 경로를 바꾼 뒤, 출시 전 기기 담당자가 돌린다. 예전 버전에서 통과한 결과는 새 스키마의 통과 결과가 아니다.

## 시작 전에

- 총괄에게 시험 기기를 배정받고 다른 작업자가 사용하지 않는 시간에 실행한다. 이 문서가 기기 사용 승인을 대신하지 않는다.
- Flutter는 `/home/better0101/development/flutter-3.47.5/bin/flutter`를 사용한다. Python 3, Android SDK의 `apkanalyzer`, adb가 필요하다.
- 허용 패키지는 `com.fentanest.mysafetyreport.restoregate`(현재 코드)와 `com.fentanest.mysafetyreport.restorebase`(비교 코드) 두 개뿐이다. 운영 앱과 `…v3stagingprobe`에는 설치·종료·삭제·초기화를 하지 않는다.
- 스크립트는 APK manifest의 실제 applicationId를 읽고 허용 목록 및 요청 패키지와 모두 일치해야 설치한다. APK 없음·추출 실패·불일치는 설치 전에 실패한다. `SR_GATE_APKANALYZER`로 SDK 실행 파일 경로를 지정할 수 있다.
- 실계정·개인 DB를 넣지 않는다. 로그인 관문은 합성 카카오 번호로 주입하며 실제 로그인·서버 동기화·별점 제출은 하지 않는다.

## 기기 없이 보호 로직부터 확인

> **주의: `flutter test`에 `integration_test/` 아래 파일을 넘기면 Gradle 빌드와 기기 조회가 시작된다.** 수리 중 실제로 발생한 일이다. 기기 없이 검증할 때는 아래 `test/integration_support/`의 Flutter 호스트 시험과 Python 시험만 실행한다. `integration_test/` 경로를 `flutter test`에 넘기지 않는다.

```sh
python3 -m unittest discover -s integration_test/support/tests -v
/home/better0101/development/flutter-3.47.5/bin/flutter test \
  test/integration_support/restore_gate_data_host_test.dart \
  test/integration_support/restore_gate_protocol_host_test.dart --concurrency=1
```

Python 시험은 `tool/verify_refactoring.sh`에 포함되어 러너 235의 `verify.yml`에서도 실행된다. 관문 코드를 고칠 때는 위 명령으로 먼저 확인한다. Python 시험의 adb·manifest 도구는 가짜 실행 파일이다. Flutter 호스트 시험은 `test/` 경로에 있다. `integration_test/` 아래 파일을 `flutter test`로 실행하면 기기 시험으로 해석되므로 호스트 시험 경로를 바꾸지 않는다.

## APK 만들기와 설치

```sh
export SR_GATE_SERIAL='배정받은 기기의 adb serial'
export SR_TEST_APPLICATION_ID=com.fentanest.mysafetyreport.restoregate
export ADB="$HOME/Android/Sdk/platform-tools/adb"
export SR_GATE_APKANALYZER="$HOME/Android/Sdk/cmdline-tools/latest/bin/apkanalyzer"
/home/better0101/development/flutter-3.47.5/bin/flutter build apk --debug \
  -t integration_test/restore_gate_device_test.dart
bash integration_test/support/restore_gate_device.sh install \
  build/app/outputs/flutter-apk/app-debug.apk "$SR_TEST_APPLICATION_ID"
```

비교 버전은 총괄이 고정한 커밋의 별도 worktree에서 같은 시험 코드를 사용하고 `…restorebase`로 빌드한다. 스키마 18 비교도 지원한다. 스키마 19보다 새 변환이 생기면 기대 변환을 명시적으로 추가해야 한다.

## 왕복 → 단계 기록 → 강제 종료 → 복구 확인

```sh
runner=integration_test/support/restore_gate_device.sh
pkg=com.fentanest.mysafetyreport.restoregate
out=/tmp/restore-gate-current
bash "$runner" run "$pkg" suite "$out/suite" 1200 --clear
bash "$runner" run "$pkg" trace "$out/trace" 1200 --clear
```

`suite`는 400건 합성 자료를 만들고 현재 모든 표·모든 칸에 NULL 아닌 값이 있는지 검사한다. 첨부 두 칸에는 NULL·빈 문자열·한글·줄바꿈·긴 JSON이 들어간다. 공개 폴더 백업, 현재 스키마 왕복·연속 복원·되돌리기, 손상 파일 거절, v2.6.4의 v18 및 같은 DDL의 v17 변환을 확인한다. 옛 백업은 별도 기대 DB에 설계된 변경(상세 원본 빈 표, NULL인 TEXT 첨부 두 칸, 버전)만 적용한 결과와 모든 기존 값을 대조한다.

`trace` 로그의 JSON `message`에서 `trace <순서> <point> <경로> #<횟수>`를 찾는다. 현재 코드에서 실제 관측된 point·경로의 고유 부분·횟수로 `kill:<point>:<경로 일부>:<횟수>`를 만든다. 예전 18개 지점을 무조건 재사용하지 말고 교환 기록 전·교환 중·교환 직후 경계를 다시 선정한다. 예시는 실제 trace에 같은 지점이 있을 때만 쓴다.

```sh
# trace에 after-copy / exchange-good / 첫 번째 일치가 있을 때의 예
bash "$runner" run "$pkg" 'kill:after-copy:exchange-good:1' "$out/K01" 1200 --clear
bash "$runner" run "$pkg" verify "$out/K01" 1200
```

- suite·trace·kill은 매번 `--clear`가 필수다. 시험 패키지 안 합성 자료만 비운다. 재실행도 같은 방법이다.
- verify에는 `--clear`를 쓰면 안 된다. 중단된 DB를 그대로 열어야 한다.
- kill과 verify에는 **같은 결과 폴더·패키지·기기**를 쓴다. 지점마다 K01, K02처럼 다른 폴더를 쓴다.
- 매 실행의 새 nonce·단계·실제 PID가 일치하는 로그만 판정한다. 정상 단계는 Flutter 바인딩의 최종 성공이 있어야 `done`이다. 실패·프로세스 죽음·시간 초과는 종료 코드가 0이 아니다.
- kill은 이번 지점 도달 로그, 이번 marker, 해당 PID의 `/proc` 소멸을 모두 확인해야 `killed` 및 종료 0이다. 마지막 정리용 force-stop은 종료 증거가 될 수 없다. 지점 미도달·복원 예외·프로세스 생존은 실패다.
- verify는 호스트가 쓴 이번 kill 영수증과 앱 안 state·marker가 같은 실행·지점·PID인지 먼저 확인한다. 없거나 오래된 증거면 실패한다. 온전한 옛 상태 또는 새 상태인지, 버전·칸 정의·무결성·데이터셋 회전, 이후 재복원까지 확인한다. 성공한 영수증은 재사용하지 않는다.

## 결과와 비교 기준

결과 폴더에는 nonce별 `.log`(이번 실행 JSON), `.log.full`(시작 시각 이후 시험 패키지 PID 및 시작 기록의 logcat), 성공한 kill의 `kill-<패키지>.json`이 남는다. 다른 앱 PID의 로그는 결과 파일에 저장하지 않는다. 보고에는 시험 앱에 해당하는 줄만 쓴다. 스크립트가 공유 logcat을 지우지 않는다.

모든 칸은 NULL·빈 문자열·정수·실수·문자열·BLOB을 구분해 비교한다. 복원이 재생성하는 중복군/멤버 `updated_at`, 두 `sr_duplicate_*` 계산 캐시, 삭제하는 `map_backfill_state`만 기존 계약대로 제외하며 그 외 값을 빼지 않는다. 스키마·버전·무결성·표별 행 수와 값, 공개 백업 바이트, 교환 뒤 임시 파일을 함께 본다. `done`/`killed` 한 번만으로 전체 관문 통과라고 보고하지 않는다. 각 변형과 각 kill→verify 쌍의 종료 코드와 로그를 모으고 미실행 항목은 NOT_RUN으로 적는다.

## 정리

suite 로그의 `published` 줄에 기록된 **이번 시험의 정확한 파일명만** 확인해 `Documents/mysafetyreport/`에서 지운다. 기존 백업 전체나 파일명 패턴 전체를 지우지 않는다. 이 공개 파일 정리는 자동화되어 있지 않으며 기기 담당자가 시험 파일만 골라 정리한다.

```sh
bash "$runner" uninstall com.fentanest.mysafetyreport.restoregate
# 비교 버전까지 시험했을 때만
bash "$runner" uninstall com.fentanest.mysafetyreport.restorebase
```

시험 결과를 회수한 뒤 호스트 결과 폴더를 정리한다. 운영 앱 두 개의 버전·설치 시각이 전후 그대로인지 확인해 보고한다. adb 서버 재시작·네트워크 설정 변경은 하지 않는다.
