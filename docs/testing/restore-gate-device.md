# Android DB 백업·복원 실기기 관문

제품의 백업·복원·교환 복구 코드를 합성 DB로 확인하는 수동 시험이다. DB 스키마나 백업·복원 경로를 바꾼 뒤, 출시 전 기기 담당자가 돌린다. 예전 버전에서 통과한 결과는 새 스키마의 통과 결과가 아니다.

## 시작 전에

- 총괄에게 시험 기기를 배정받고 다른 작업자가 사용하지 않는 시간에 실행한다. 이 문서가 기기 사용 승인을 대신하지 않는다.
- **시험 동안 화면을 켜고 잠금을 푼 상태를 유지한다.** 삼성 기기는 화면이 꺼지면 시험 앱을 동결할 수 있다. runner는 시작 전과 매 판정 회차에 `dumpsys power`의 전역 `mWakefulness=Awake`를 확인한다. **runner가 자동 확인하는 것은 화면 켜짐뿐이며 잠금 해제 여부는 확인하지 않는다.** 잠금 해제는 담당자가 직접 확인하는 실행 전제다. 화면이 Awake여도 잠금이 앱을 가릴 수 있다. 이번 S20에는 보안 잠금이 없어 보안 잠금 상태 실행은 NOT_RUN이며, 기기 설정을 바꿔 잠금을 만들지는 않았다. 꺼짐은 `screen-off`, 판독 불가는 `screen-unknown`으로 바로 실패한다. 이는 전체 실행 `timeout`과 다르다. runner는 설정을 바꾸거나 자동으로 화면을 깨우지 않는다. 실패하면 담당자가 화면을 켜고 원인을 확인한다. 꺼진 상태에서는 종료용 force-stop도 생략하므로, 다시 실행하기 전에 화면이 켜진 상태에서 시험 앱 상태를 확인한다.
- Flutter는 `/home/better0101/development/flutter-3.47.5/bin/flutter`를 사용한다. Linux 호스트의 **Python 3.14**, Android SDK의 `apkanalyzer`, adb가 필요하다.
- 허용 패키지는 `com.fentanest.mysafetyreport.restoregate`(현재 코드)와 `com.fentanest.mysafetyreport.restorebase`(비교 코드) 두 개뿐이다. 운영 앱과 `…v3stagingprobe`에는 설치·종료·삭제·초기화를 하지 않는다.
- 스크립트는 APK manifest의 실제 applicationId를 읽고 허용 목록 및 요청 패키지와 모두 일치해야 설치한다. APK 없음·추출 실패·불일치는 설치 전에 실패한다. `SR_GATE_APKANALYZER`로 SDK 실행 파일 경로를 지정할 수 있다.
- 실계정·개인 DB를 넣지 않는다. 로그인 관문은 합성 카카오 번호로 주입하며 실제 로그인·서버 동기화·별점 제출은 하지 않는다.

## 기기 없이 보호 로직부터 확인

먼저 `python3 --version`으로 버전을 확인한다. 검증 워크플로 기준은 Python 3.14 계열이다. 여러 버전이 있으면 원하는 Python의 bin 디렉터리를 PATH 앞에 둔다. 호스트 시험의 부모만 python3.14로 실행해도 셸 진입점은 PATH의 python3를 쓰므로, 부모와 하위 runner 모두 같은 버전인지 확인한다. 작업 공간 안의 Python을 사용할 수 있으며 전역 설치는 필요 없다.

입력 전달은 익명 임시 파일의 UTF-8 바이트를 사용한다. 시간 초과 뒤 communicate를 이어서 기다릴 때도 stdin 전송 상태에 의존하지 않으며, 취소 가능한 communicate 대기는 출력에만 쓴다. 빈 입력/EOF와 원래 640KB 지연 입력도 같은 계약으로 검사한다.

> **주의: `flutter test`에 `integration_test/` 아래 파일을 넘기면 Gradle 빌드와 기기 조회가 시작된다.** 수리 중 실제로 발생한 일이다. 기기 없이 검증할 때는 아래 `test/integration_support/`의 Flutter 호스트 시험과 Python 시험만 실행한다. `integration_test/` 경로를 `flutter test`에 넘기지 않는다.

```sh
python3 -m unittest discover -s integration_test/support/tests -v
/home/better0101/development/flutter-3.47.5/bin/flutter test \
  test/integration_support/restore_gate_data_host_test.dart \
  test/integration_support/restore_gate_protocol_host_test.dart --concurrency=1
```

Python 시험은 `tool/verify_refactoring.sh`에 포함되어 러너 234의 `verify.yml`에서도 실행된다. 관문 코드를 고칠 때는 위 명령으로 먼저 확인한다. Python 시험의 adb·manifest 도구는 가짜 실행 파일이다. Flutter 호스트 시험은 `test/` 경로에 있다. `integration_test/` 아래 파일을 `flutter test`로 실행하면 기기 시험으로 해석되므로 호스트 시험 경로를 바꾸지 않는다.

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

무선 adb 설치는 APK 크기와 전송 상태에 따라 오래 걸린다. 실제 약 185MB APK에 61.6초가 걸렸다. 설치에는 공통 30초 완료 상한을 적용하지 않으며 **adb 종료 코드 0과 최종 `Success`**가 모두 있어야 성공이다. `Failure`, 비0 종료, `Success` 없는 종료는 실패다. 설치 완료 전에 같은 설치를 재시도하거나 직접 adb로 우회하지 않는다.

설치 중에는 호스트 adb 클라이언트의 `/proc/<pid>/io`와 출력 변화를 별도로 관측한다. 30초간 관측된 변화가 없으면 `INSTALL_NO_OBSERVABLE_PROGRESS`에 경과 시간·마지막 활동 이후 시간·관측값을 보고한다. 이 30초는 기존 짧은 명령 응답 창을 쓴 **상태 알림 주기**이며 설치 실패 상한이 아니다. 출력 없는 원격 패키지 관리자가 실제로 멈췄는지는 호스트 I/O만으로 판정할 수 없다. 따라서 관측 불가를 성공이나 실패로 바꾸지 않고 명시적 adb 결과를 계속 기다린다. 응답 없는 설치의 중단 방법은 아래와 같다. runner는 자신이 만든 adb 클라이언트만 정리하며 공유 adb 서버는 건드리지 않는다. 전체 실행 시간만 늘린 구현이 아니다.

설치 시작의 `INSTALL_CLIENT` 줄에는 runner PID와 그 실행이 만든 클라이언트 PID가 나온다. 터미널 앞에서는 Ctrl-C로 끝낸다(종료 130). 백그라운드 작업자는 **runner PID에 SIGTERM**을 보낸다(종료 143). runner가 자기 클라이언트에 SIGTERM을 보내고, 5초 안에 끝나지 않으면 그 클라이언트만 SIGKILL한 뒤 회수한다. 아래는 설치를 백그라운드에서 실행·중단하는 예다.

```sh
bash integration_test/support/restore_gate_device.sh install \
  build/app/outputs/flutter-apk/app-debug.apk "$SR_TEST_APPLICATION_ID" > /tmp/gate-install.log 2>&1 &
runner_pid=$!
# INSTALL_CLIENT 줄의 runner_pid와 같은지 확인한 뒤, 중단이 필요할 때만
kill -TERM "$runner_pid"
wait "$runner_pid"
```

신호 처리는 install의 adb 대기뿐 아니라 **run·collect·uninstall의 adb 호출에도 적용된다.** 해당 runner PID에 SIGTERM을 보내면 실행 중인 자기 adb 클라이언트만 종료·회수하고 `RUNNER_CANCELLED command=…` 및 종료 143을 낸다(SIGINT는 130). 짧은 adb 호출의 기존 30초 응답 제한은 그대로이며, 중간 communicate 대기에서 취소를 확인한다. 표준 입력을 보내는 요청도 같은 클라이언트에서 이어 보내며 명령을 재실행하지 않는다.

run 취소 시 확보된 로그와 cleanup JSON에 `cancelled` 및 앱의 계속 실행 가능성을 남긴다. collect 취소는 `collection-cancelled-<nonce>.json`에 `collection_complete=false`를 남기고 최종 수집으로 처리하지 않는다. **취소 뒤 새로운 adb 명령을 띄워 앱 종료·로그 수집을 계속하지 않는다.** 기기의 시험 앱은 계속 돌 수 있으므로 화면을 켜고 앞 절차의 collect --stop으로 정리한다. --stop 확인에서 앱이 여전히 running이거나 확인값이 없으면 최종 수집 파일을 만들지 않고 실패한다.

셸의 `&` 실행은 SIGINT를 무시하는 상태를 물려줄 수 있다. 새 runner는 위 명령들의 adb 실행에서 SIGINT·SIGTERM을 명시적으로 처리하지만, 백그라운드 중단은 위 SIGTERM 방법을 쓴다. 이전 runner를 쓰고 있어 runner 신호로 정리되지 않으면, `INSTALL_CLIENT`에서 확인한 **자기 클라이언트 PID에만** SIGTERM을 보낸다. 이 경우 adb 비0 종료로 runner는 종료 2를 낸다. 광범위한 pgrep/pkill이나 `adb kill-server`를 쓰지 않는다. 중단 뒤에는 runner와 자기 클라이언트가 끝났는지 확인하고 무진행 기록을 보고한다. Ctrl-C에서 실제 5.6초 정리가 관측됐지만 5초는 클라이언트 회수 유예이며 설치 전체 상한이 아니다.

비교 버전은 총괄이 고정한 커밋의 별도 worktree에서 같은 시험 코드를 사용하고 `…restorebase`로 빌드한다. 스키마 18 비교도 지원한다. 스키마 19보다 새 변환이 생기면 기대 변환을 명시적으로 추가해야 한다.

## 긴 실행에서 화면을 켜 두는 방법

배정받은 기기를 독점하는 담당자가 **각 suite·trace·kill·verify 호출 직전**, 앱이 실행되기 전에 아래 입력을 보낸다. 기기 설정이나 화면 꺼짐 시간을 바꾸지 않는다.

```sh
# 처음 화면이 꺼져 있을 때 켜고, 잠금은 담당자가 직접 해제한다.
"$ADB" -s "$SR_GATE_SERIAL" shell input keyevent KEYCODE_WAKEUP
# 각 호출 직전 사용자 활동 시각을 갱신한다.
"$ADB" -s "$SR_GATE_SERIAL" shell input keyevent KEYCODE_SHIFT_LEFT
# 그 뒤 해당 runner run 명령을 실행한다.
```

이번 S20 실측에서 KEYCODE_WAKEUP은 이미 켜진 화면의 lastUserActivityTime을 바꾸지 않았고 SHIFT_LEFT는 바꿨다. Opus는 화면 꺼짐 시간 600초를 그대로 두고, 30분짜리 여러 단계 실행에서 각 호출 직전 SHIFT_LEFT를 사용했다. 앱 실행 중에는 입력하지 않았다. 한 호출 자체가 화면 꺼짐 시간보다 길면 이 사전 입력만으로 화면 유지가 보장되지 않는다. 담당자가 전제를 유지해야 하며, 화면이 꺼지면 runner는 실패로 기록한다. runner가 입력을 자동으로 대신 보내거나 기기 설정을 변경하지 않는다.

## 왕복 → 단계 기록 → 강제 종료 → 복구 확인

```sh
runner=integration_test/support/restore_gate_device.sh
pkg=com.fentanest.mysafetyreport.restoregate
out=/tmp/restore-gate-current
bash "$runner" run "$pkg" suite "$out/suite" 1200 --clear
bash "$runner" run "$pkg" trace "$out/trace" 1200 --clear
```

`suite`는 400건 합성 자료를 만들고 현재 모든 표·모든 칸에 NULL 아닌 값이 있는지 검사한다. 첨부 두 칸에는 NULL·빈 문자열·한글·줄바꿈·긴 JSON이 들어간다. 공개 폴더 백업, 현재 스키마 왕복·연속 복원·되돌리기, 손상 파일 거절, v2.6.4의 v18 및 같은 DDL의 v17 변환을 확인한다. 옛 백업은 별도 기대 DB에 설계된 변경(상세 원본 빈 표, NULL인 TEXT 첨부 두 칸, 버전)만 적용한 결과와 모든 기존 값을 대조한다.

기기 suite의 v2.6.4 항목은 과거 스키마의 호환성을 확인한다. 닫은 WAL DB 본체만 복사한 옛 백업(헤더 2/2)은 `test/storage/single_backup_input_test.dart`에서 별도로 재현해 원본 바이트와 18→19 변환 결과를 비교한다. `test/storage/server_import_test.dart`는 서버 형식과 혼합 형식을 거절한 뒤 입력 파일·현재 DB·되돌리기 사본이 보존되는지 확인한다. 실제 파일 선택기와 플랫폼별 확인은 [지연 시험 목록](deferred-real-device-tests.md#5-db-백업복원-관문-도구)에 있다.

`trace` 로그의 JSON `message`에서 `trace <순서> <point> <경로> #<횟수>`를 찾는다. 현재 코드에서 실제 관측된 point·경로의 고유 부분·횟수로 `kill:<point>:<경로 일부>:<횟수>`를 만든다. 지점 수를 고정하지 말고 교환 기록 전·교환 중·교환 직후 경계를 다시 선정한다. 이번 스키마19 실기기 trace에서는 22개 지점을 골랐다. 예전 18개나 이번 22개 목록을 새 코드에 그대로 승계하지 않는다. 예시는 실제 trace에 같은 지점이 있을 때만 쓴다.

```sh
# trace에 published / exchange-good / 첫 번째 일치가 있을 때의 예
bash "$runner" run "$pkg" 'kill:published:exchange-good:1' "$out/K01" 1200 --clear
bash "$runner" run "$pkg" verify "$out/K01" 1200
```

- suite·trace·kill은 매번 `--clear`가 필수다. 시험 패키지 안 합성 자료만 비운다. 재실행도 같은 방법이다.
- verify에는 `--clear`를 쓰면 안 된다. 중단된 DB를 그대로 열어야 한다.
- kill과 verify에는 **같은 결과 폴더·패키지·기기**를 쓴다. 지점마다 K01, K02처럼 다른 폴더를 쓴다.
- 매 실행의 새 nonce·단계·실제 PID가 일치하는 로그만 판정한다. 정상 단계는 Flutter 바인딩의 최종 성공이 있어야 `done`이다. 실패·프로세스 죽음·시간 초과는 종료 코드가 0이 아니다.
- kill 판정용 logcat은 `/proc` 소멸 확인 뒤에 새로 읽는다. 첫 덤프와 종료 확인 사이에 기록된 지점도 포함하며, 도달 기록 없이 죽은 경우는 실패다. kill은 이번 지점 도달 로그, 이번 marker, 해당 PID의 `/proc` 소멸을 모두 확인해야 `killed` 및 종료 0이다. 마지막 정리용 force-stop은 종료 증거가 될 수 없다. 지점 미도달·복원 예외·프로세스 생존은 실패다.
- verify는 호스트가 쓴 이번 kill 영수증과 앱 안 state·marker가 같은 실행·지점·PID인지 먼저 확인한다. 없거나 오래된 증거면 실패한다. 온전한 옛 상태 또는 새 상태인지, 버전·칸 정의·무결성·데이터셋 회전, 이후 재복원까지 확인한다. 성공한 영수증은 재사용하지 않는다. 결과 폴더 밖 `${XDG_STATE_HOME:-$HOME/.local/state}/safetyreport/restore-gate/consumed-runs/`에 기기·패키지·kill 실행 식별자별 소비 기록을 fsync하여 남기므로, 영수증 사본을 같은 폴더나 새 폴더로 되돌려도 기기 접근 전에 거절한다. 같은 실행의 동시 verify도 잠금으로 막는다. 앱 역시 성공한 kill 실행 식별자를 state에 남겨 재검증을 거절한다. 호스트 소비 기록은 verify를 `done`으로 판정할 때만 추가한다. failed·timeout에는 호스트 소비 기록을 추가하지 않고 영수증을 남긴다. 이것이 이미 변경된 DB를 같은 중단 상태로 다시 시험할 수 있다는 보장은 아니다. `XDG_STATE_HOME`을 바꾸거나 consumed-runs 폴더를 지우면 호스트 쪽 사본 거절은 비켜 갈 수 있다. 그때 **앱의 `sr_gate_state.json.verifiedRun`이 두 번째 방어선**으로 같은 kill run을 DB 열기 전에 거절한다. Opus가 S20에서 빈 XDG_STATE_HOME으로 호스트 기록을 비켜 갔을 때도 이 앱 쪽 거절을 확인했다. 호스트 기록을 운영자가 보존한다는 전제와 앱의 별도 표식을 구분한다.

## 결과와 비교 기준

결과 폴더에는 nonce별 `.log`(이번 실행 JSON), `.log.full`(시작 시각 이후 시험 패키지 PID 및 시작 기록의 logcat), 성공한 kill의 `kill-<패키지>.json`이 남는다. 다른 앱 PID의 로그는 결과 파일에 저장하지 않는다. 보고에는 시험 앱에 해당하는 줄만 쓴다. 스크립트가 공유 logcat을 지우지 않는다.

모든 칸은 NULL·빈 문자열·정수·실수·문자열·BLOB을 구분해 비교한다. 복원이 재생성하는 중복군/멤버 `updated_at`, 두 `sr_duplicate_*` 계산 캐시, 삭제하는 `map_backfill_state`만 기존 계약대로 제외하며 그 외 값을 빼지 않는다. 스키마·버전·무결성·표별 행 수와 값, 공개 백업 바이트, 교환 뒤 임시 파일을 함께 본다. `done`/`killed` 한 번만으로 전체 관문 통과라고 보고하지 않는다. 각 변형과 각 kill→verify 쌍의 종료 코드와 로그를 모으고 미실행 항목은 NOT_RUN으로 적는다.

## 정리

정상 suite는 `published` 줄의 **이번 시험의 정확한 파일명만** 확인해 `Documents/mysafetyreport/`에서 지운다. 새 시험 APK의 공개 파일 이름은 `backup_data_gate_<실행 nonce>.db`라서, 공개 직후 로그를 못 읽고 runner가 중단되어도 실행 번호로 찾을 수 있다. 이름 충돌 시 Android가 붙인 번호도 같은 nonce를 가진다.

**screen-off로 runner가 끝나도 앱은 계속 돌거나, 화면을 켠 뒤 이어서 공개 백업을 만들 수 있다.** runner는 꺼진 기기에서 막힐 수 있는 force-stop을 자동으로 걸지 않는다. 중단 시 stderr의 `RUN_CLEANUP` 및 `<실행 로그>.cleanup.json`에 nonce·예정 파일명·현재까지 읽은 published 이름·`app_may_continue`·회수 명령을 남긴다. timeout 등에서는 시험 패키지 종료 후 로그를 한 번 더 회수한다. 늦게 읽은 done이 있어도 원래 실패 판정을 바꾸지 않는다.

화면을 켜고 앱 상태를 확인한 뒤, 출력된 회수 명령을 실행한다. 예시는 다음과 같다(실제 nonce로 바꾼다).

```sh
bash "$runner" collect "$pkg" '<32자리 실행 nonce>' suite "$out/suite" --stop
```

`--stop`은 화면 켜짐을 확인한 뒤 **허용된 시험 패키지만** force-stop하고 종료를 확인한다. 이후 해당 nonce의 logcat 및 공개 폴더 파일명을 읽어 `collected-<nonce>.json`에 남긴다. `published`는 로그 증거, `files_seen`은 nonce를 포함하는 실제 파일 목록이다. 이 명령은 파일을 삭제하지 않는다. 같은 결과 폴더의 이전 기록도 합치므로 로그 버퍼에서 줄이 사라져도 보존된 이름을 잃지 않는다. `--stop` 없이 모으면 앱이 아직 파일을 만들 수 있어 `app_may_continue=true`이며 최종 정리가 아니다.

확인된 **정확한 파일만** 지운다. 기존 백업 전체나 파일명 패턴 전체를 지우지 않는다. 새 nonce 파일명은 수정한 시험 APK에만 적용되며, 과거 timestamp 이름의 APK는 남은 nonce logcat/기존 결과에 있는 published 이름을 확인해야 한다. 증거가 없으면 추측해서 지우지 않는다.

```sh
bash "$runner" uninstall com.fentanest.mysafetyreport.restoregate
# 비교 버전까지 시험했을 때만
bash "$runner" uninstall com.fentanest.mysafetyreport.restorebase
```

uninstall은 adb의 `Success`를 출력한 뒤 `pm list packages --user 0`에서 시험 패키지의 정확한 이름이 없음을 확인해야 `UNINSTALL_CONFIRMED … user=0`과 종료 0을 낸다. Samsung 기기에서 `--user 0`을 생략하지 않는다. Success가 없거나 목록이 판독되지 않거나 패키지가 남으면 실패다. 운영·프로브 패키지는 기존 허용 목록 검사에서 기기에 닿기 전에 거절한다.

여러 지점을 `while read`로 실행할 때는 각 runner 호출에 `</dev/null`을 붙여 adb가 지점 목록의 표준 입력을 소비하지 않게 한다.

시험 결과를 회수한 뒤 호스트 결과 폴더를 정리한다. 위 consumed-runs 기록은 결과 폴더와 함께 지우거나 되돌리지 않는다(영수증 사본의 재사용 방지 기록이다). 운영 앱 두 개의 버전·설치 시각이 전후 그대로인지 확인해 보고한다. adb 서버 재시작·네트워크 설정 변경은 하지 않는다.
