# SafetyReport 모바일 러너 디스크 관리

Ubuntu 26.04의 234에서 모바일 사전 검사와 Android 빌드를 실행한다. 타이머는 10분마다 파일시스템의 가용 바이트와 inode를 확인하고, 생성 파일과 하위 항목의 변경 시각이 모두 48시간보다 오래된 모바일 테스트 임시 디렉터리를 정리한다. 48시간은 현재 워크플로의 기본 job 한도 6시간의 8배다. 시작 훅은 checkout과 빌드 전에 파일시스템별 여유를 검사하며, 공간이 부족하면 모바일 전용 임시 디렉터리를 정리한 뒤 다시 검사한다. [GitHub job 시간 한도](https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-syntax) · [GitHub 러너 훅](https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/run-scripts)

## 호스트 서비스와 타이머

이 디렉터리에서 호스트 설치를 실행한다. 러너 계정은 두 호스트 모두 `better0101`이다.

```sh
sudo install -d -m 0755 /usr/local/libexec/safetyreport-ci /var/lib/safetyreport-ci
sudo install -m 0644 clean_tmp.py check_disk.py workflow_scratch.py /usr/local/libexec/safetyreport-ci/
sudo install -m 0755 job_started.sh /usr/local/libexec/safetyreport-ci/
sudo install -m 0644 safetyreport-ci-cleanup@.service safetyreport-ci-cleanup@.timer /etc/systemd/system/
for dir in tmp gradle pub; do
  sudo install -d -m 0700 -o better0101 -g "$(id -gn better0101)" "/var/lib/safetyreport-ci/$dir"
done
sudo systemctl daemon-reload
```

235에서만 `/etc/default/safetyreport-ci-cleanup`에 `SAFETYREPORT_CLEANUP_SCOPE=--legacy`를 설정한다. 공유 `/tmp`의 기존 모바일 테스트 잔재를 정리할 때 쓰는 설정이다. 234는 전용 디렉터리를 사용한다. 공유 디렉터리에서 Flutter 도구 잔재를 정리할 때는 생성된 테스트 리스너의 경로가 실제 모바일 checkout과 일치해야 한다. `ft-combined-*`는 WorklazyTools가 만들고 공통 이름의 Robolectric 런타임은 디렉터리만으로 출처를 확인할 수 없어 공유 `/tmp`에서 보존한다.

```sh
# 235의 삭제 전 목록. 234에서는 --legacy를 빼고 실행한다.
sudo /usr/bin/python3 -I /usr/local/libexec/safetyreport-ci/clean_tmp.py --owner better0101 --legacy
sudo systemctl enable --now safetyreport-ci-cleanup@better0101.timer
sudo systemctl start safetyreport-ci-cleanup@better0101.service
systemctl list-timers safetyreport-ci-cleanup@better0101.timer
journalctl -u safetyreport-ci-cleanup@better0101.service -n 30 --no-pager
```

정리 서비스는 다른 Runner.Worker가 실행 중이면 삭제를 연기한다. 대상을 지우기 전에 먼저 목록에 기록하고, 소유자·시각·파일시스템과 `/proc`의 매핑·열린 파일·작업 디렉터리·소켓을 확인한다. 심볼릭 링크, 하드 링크, 마운트 지점 또는 다른 소유자의 항목이 있는 트리는 보존한다. 삭제 부분은 러너 계정 권한으로 실행한다. `removed_allocated_bytes`는 후보 트리의 할당 블록 합계다. 동시 작업의 영향을 받는 실제 파일시스템 가용 공간은 `df -h /`로 확인한다.

후보 조회나 삭제가 실패하면 경로·단계·오류를 남기고 나머지 후보를 처리한다. 마지막 집계의 `failed_candidates`가 1 이상이면 서비스는 실패로 끝난다. 읽기 전용 하위 디렉터리는 삭제 전에 감지해 후보 전체를 보존한다. 아래 명령으로 오늘 같은 경로에서 같은 실패가 반복된 횟수를 확인한다.

```sh
journalctl -u safetyreport-ci-cleanup@better0101.service --since today \
  --grep '^candidate failure ' --output cat --no-pager | sort | uniq -c
```

## 모바일 러너에 훅 연결

235는 진행 중인 작업을 확인한 뒤 재시작 가능한 시점에 연결한다. 234는 첫 시작 전에 적용한다. GitHub의 모바일 러너 이름은 235가 `Git-Ubuntu24`, 234가 `Git-Ubuntu26`이다. 두 호스트에서 현재 모바일 러너 홈은 `~/actions-runner/safetyreport-mobile`이다. 같은 호스트의 다른 러너와 로컬 이름이 겹칠 수 있으므로 `systemctl show <unit> -p WorkingDirectory -p MainPID`와 실제 Worker의 작업 디렉터리를 대조한다.

모바일 서비스의 systemd drop-in에 아래를 추가한다. 234의 호스트 `/tmp`는 tmpfs여서 모바일 러너 내부의 `/tmp`는 디스크로 바인드한다. 235에서도 같은 경로를 사용해 다른 러너와 임시 파일을 분리한다. Flutter, Dart, Java 및 절대 `/tmp`를 쓰는 코드가 짧은 경로를 보존한다. [Linux Unix 소켓 경로 제한](https://man7.org/linux/man-pages/man7/unix.7.html)

```ini
[Service]
BindPaths=/var/lib/safetyreport-ci/tmp:/tmp
```

모바일 러너 애플리케이션 디렉터리의 `.env`에 아래 설정을 추가한다. 기존 설정 키가 있으면 해당 행만 갱신한다.

```ini
ACTIONS_RUNNER_HOOK_JOB_STARTED=/usr/local/libexec/safetyreport-ci/job_started.sh
TMPDIR=/tmp
TZ=Asia/Seoul
GRADLE_USER_HOME=/var/lib/safetyreport-ci/gradle
PUB_CACHE=/var/lib/safetyreport-ci/pub
```

훅은 공간 부족 시 비대화형 sudo로 전용 임시 파일만 정리한다. 제한된 sudo를 사용하는 계정이라면 아래 명령을 `visudo`로 허용한다. 이미 암호 없는 sudo가 있는 계정에서는 기존 설정으로 동작한다.

```sudoers
better0101 ALL=(root) NOPASSWD: /usr/bin/python3 -I /usr/local/libexec/safetyreport-ci/clean_tmp.py --owner better0101 --apply --pre-job
```

`systemctl daemon-reload` 후 대상 모바일 서비스만 재시작한다. 러너가 idle 상태에서 재시작하고 GitHub에서 online 및 라벨을 확인한다. 실제 workflow 로그의 **Set up runner**에서 `SafetyReport disk check` 및 `SafetyReport cache check` 행을 확인한다. 시작 훅의 실패는 job 실패로 기록된다.

## 워크플로 job별 임시 디렉터리

234의 verify, dev APK, alpha·production AAB job은 checkout 직후 `<runner work>/sr-ci-scratch/job-…`를 만든다. GitHub가 job 경계마다 비우는 `RUNNER_TEMP`와 같은 상위 디렉터리에 두므로 중단 잔재에는 다음 job의 보호 검사를 적용할 수 있다. verify는 그 안에 같은 SHA의 worktree 두 개를 만들고 기존 Flutter 4개 shard, INT14, Gradle 테스트를 나눠 실행한다. 두 묶음의 작업 디렉터리와 산출물은 분리하며 Git 객체·태그와 의존성 캐시는 공유한다. 묶음별 Flutter 동시성은 6이고 Gradle worker 상한은 6이다. 기존 Flutter perf와 호스트 통합 시험은 동시성 1을 유지한다. job 로그에는 묶음별 시간과 통합 13단계 결과가 남는다.

Flutter·Dart·셸은 `TMPDIR`, SQLite는 `SQLITE_TMPDIR`, JVM은 `JAVA_TOOL_OPTIONS`의 `java.io.tmpdir`를 사용한다. Gradle은 필요할 때 그 실행에서만 쓰는 daemon을 띄우고, Kotlin 컴파일은 Gradle 프로세스에서 실행한다. 자식 JVM을 의도적으로 종료하는 시험은 job 디렉터리 아래에 전용 하위 폴더를 만들고 자식이 종료되면 정리한다.

다음 job은 boot ID, worker PID와 시작 시각을 대조해 끝난 job의 잔재를 찾는다. 러너 계정에서 볼 수 있는 열린 파일, 메모리 매핑, 작업 경로, 실행 파일, 소켓 및 환경·명령줄의 참조를 확인한다. 해당 worker의 세션에 검사 권한이 없는 프로세스가 있으면 삭제를 보류한다. 최종 단계는 `always()`로 실행하며 현재 job 디렉터리의 정리량과 가용 바이트·inode를 기록한다. 정리 오류는 단계 로그에 표시하고 원래 job 결과를 보존한다.

디스크가 부족할 때 checkout 전 D383 훅에서도 같은 잔재를 회수하려면 `check_disk.py`와 `workflow_scratch.py`를 위 설치 경로에 함께 갱신한다. 호스트가 기존 훅만 쓰는 동안에도 YAML 단계는 실행된다. 기존 훅이 checkout 전에 job을 막으면 YAML까지 진입할 수 없다.

## 용량 기준과 캐시 유지

- 시작 시 작업 디렉터리, runner temp, SDK 및 캐시가 놓인 파일시스템마다 가용 24 GiB와 200,000 inode를 요구한다. 같은 볼륨은 한 번만 검사하며 루트 예약 블록은 가용 공간에 포함하지 않는다. 공간이 부족하면 전용 임시 디렉터리를 한 차례 정리하고 다시 확인한다.
- 빈 Gradle·pub 캐시에서 릴리스 AAB를 합성 키와 디버그 서명으로 빌드했을 때 checkout, 임시 폴더, 캐시, Android 사용자 홈의 합계는 최대 7.45 GiB 증가했다. 24 GiB를 확보하면 그 빌드가 쓰는 공간의 약 3.2배가 남는다.
- 2026-11-23 14:38 KST, job 시작 직전과 같은 러너 계정에서 작업 볼륨의 가용 공간은 234가 26.86 GiB, 235가 35.13 GiB였다. 234는 기준보다 2.86 GiB 여유가 있고, 가용 24 GiB에서 실측 빌드 증가량 7.45 GiB를 빼면 16.55 GiB가 남는다. 234 전체 verify의 표본에서 가용 공간 감소는 최대 1.75 GiB였고, 사전에 준비한 캐시를 포함한 작업 트리 합계는 최대 10.52 GiB였다.
- 캐시 크기 검사와 같은 `du -sx -B1`을 각 캐시에서 5회씩 실행했다. 234 모바일 캐시의 최장 시간은 Gradle 0.703초, pub 0.233초였다. 235의 14.78 GiB 공유 Gradle 캐시는 최장 0.946초, pub 캐시는 0.203초였다. 각 측정이 정상 종료해 30초 제한을 유지한다.
- 모바일 전용 Gradle 캐시는 16 GiB, Dart pub 캐시는 2 GiB를 상한으로 둔다. 시작 검사에서 초과한 캐시 경로를 표시한다. Gradle은 도구 자체 사용 시각 기반 정리를 먼저 사용한다. 공용 `~/.gradle`과 `~/.pub-cache`에는 다른 러너가 접근할 수 있으므로 이 도구의 정리 대상에서 제외한다. [Gradle 캐시 정리](https://docs.gradle.org/current/userguide/directory_layout.html)
- 상한 초과가 지속되면 모바일 서비스를 정지하고(진행 중인 job 확인), 해당 Gradle daemon을 전용 `GRADLE_USER_HOME`과 해당 wrapper로 `--stop` 한다. `sudo lsof +D /var/lib/safetyreport-ci/gradle`로 열린 파일을 확인하고 `du -sh /var/lib/safetyreport-ci/gradle/*`에서 확인한 오래된 버전의 재생성 가능 캐시를 정리한다. pub 캐시는 같은 절차로 핸들을 확인한 뒤 `PUB_CACHE=/var/lib/safetyreport-ci/pub dart pub cache clean`으로 정리한다. 다음 작업은 필요한 의존성을 다시 받는다.
- 캐시를 복원할 때는 Gradle 9.3.1 래퍼와 `caches/modules-2`, pub의 `hosted`, `hosted-hashes`, `git`만 준비한다. 공유 폴더의 구성 파일·로그와 이전 Gradle 배포판은 포함하지 않는다. Temurin 21과 verify용 Python 3.14는 **모바일 러너**의 `_work/_tool` 캐시를 쓴다. verify job에서 Python을 설치하고 실제 버전을 로그에 남긴다.

이 검사는 job 시작 시점의 용량을 평가한다. 같은 볼륨에 쓰는 다른 서비스의 동시 쓰기와 단일 job 내부의 급격한 증가에는 호스트 볼륨 모니터링이 필요하다.

## 234 재설치와 확인

1. 235의 Flutter pin을 `~/development/flutter-3.47.5`로, Android SDK를 `~/Android/Sdk`로 복사한다. Flutter 경로와 SDK의 Build Tools 35.0.0·36.0.0·36.1.0·37.0.0, API 34~36, NDK 28.2.13676358, CMake 3.22.1을 확인한다.
2. 공식 GitHub Actions 러너 x64 아카이브의 체크섬을 대조한 뒤 `~/actions-runner/safetyreport-mobile`에 푼다. 등록 토큰을 터미널이나 파일에 남기지 않고 `Fentanest/safetyreport`에 이름 `Git-Ubuntu26`, 사용자 라벨 `234`를 지정한다. 기본 라벨 `self-hosted,Linux,X64`는 자동 추가된다.
3. 생성된 `svc.sh` 서비스 이름이 기존 PC 서비스 `actions.runner.Fentanest-safetyreport.Git-Ubuntu26.service`와 같다. 234의 모바일 디렉터리에서만 `svc.sh`의 `SVC_NAME`과 서비스 설명을 모바일 이름 `actions.runner.Fentanest-safetyreport-mobile.Git-Ubuntu26.service`에 맞춘 뒤 `sudo ./svc.sh install better0101`로 설치한다. 시작 및 중지는 이 모바일 서비스 이름으로 실행한다.
4. 234의 전용 디스크 경로, 타이머, 시작 훅을 확인한다. 서명 파일은 러너 계정의 `~/mysafetyreport-android/`에 준비한다. `gh workflow run verify.yml --ref <브랜치>`로 실측한다. 기존 `-f distributed_verify=true` 입력도 같은 경로를 실행한다. 13단계 ledger와 종료코드가 검증 결과다.

234의 dev APK·alpha AAB·production AAB 빌드는 모바일 서비스의 `JAVA_HOME`인 OpenJDK 17을 사용한다. 같은 234에서 verify job은 checkout 뒤 `actions/setup-java`로 Temurin 21을 선택한다. 직접 verify를 실행할 때는 워크플로와 같이 Temurin 21의 `JAVA_HOME`과 `PATH`를 설정한다. Gradle의 Java·Kotlin 바이트코드 출력 대상은 JVM 17이다. [Android 빌드와 사전 검사의 JDK 차이](../../docs/architecture/android-runtime.md)

`bash tool/verify_refactoring.sh`를 직접 실행할 때 다음 조건을 확인한다.

- 한글 골든 시험에는 `/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc`가 필요하다. Ubuntu에서 `sudo apt-get install -y fonts-noto-cjk`로 설치한다.
- 워크플로 조건식 시험에는 PATH의 Node.js 22 이상을 사용한다. verify job은 `actions/setup-node`로 Node 22를 준비한다.
- `bash tool/verify_fixture_tags.sh`로 이전 버전 fixture가 참조하는 `v2.7.5` 태그를 받아 둔다. verify job은 checkout 직후 이 명령을 실행한다.
- 날짜 fixture가 한국 시각을 사용하도록 검사 스크립트는 `TZ=Asia/Seoul`을 내보낸다.
- Gradle 캐시를 옮겼다면 `GRADLE_USER_HOME`을 지정한다. 234에서는 `/var/lib/safetyreport-ci/gradle`을 사용하며, 미지정 시 네이티브 호스트 빌더는 `~/.gradle`을 조회한다.

새 호스트의 Ubuntu 패키지는 `build-essential clang cmake ninja-build pkg-config unzip zip libgtk-3-dev liblzma-dev libsqlite3-dev openjdk-17-jdk fonts-noto-cjk`다.

서명 빌드를 라우팅할 때는 대상 호스트에 워크플로가 참조하는 키 속성 파일과 업로드 키스토어가 준비되어 있는지 확인한다.

```sh
python3 -B tool/ci_runner/test_protection.py -v
bash -n tool/ci_runner/job_started.sh
systemd-analyze verify tool/ci_runner/safetyreport-ci-cleanup@.{service,timer}
```

전체 verify의 `host-scripts` 단계에서도 같은 시험을 자동 실행한다.
