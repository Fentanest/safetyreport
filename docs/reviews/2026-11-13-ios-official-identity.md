# IOS-IDENT 구현 검증

이 문서는 Sol의 구현·자체 검증 기록이다. 고정 커밋의 Sonnet 정식 검수와 실계정 연결 승인을 대신하지 않는다. 기준은 `4bcf9de14d61c6aed0afba15fc1492626d80481b`, 브랜치는 `ios/official-identity`다. iOS 배포 연결은 닫혀 있다. 정부 서버·실계정·실기기 요청 없이 합성 응답과 루프백 HTTPS만 사용했다.

## 변경과 경계

회원 번호는 암호화 앱 세션에서 미수집/null, 확인한 결측/빈 문자열, 검증한 번호를 구별한다. 회원 상세만 현재 번호를 사용하고 차량·보완·영상 토큰 재조회는 빈 문자열을 유지한다. 옛 세션은 번호가 필요한 상세 직전에 로그인하며, 401 뒤에는 새 토큰·번호로 요청을 다시 만든다. 잘못된 회원·번호·저장 실패를 결측으로 바꾸지 않는다.

Android 포털 전송 추출은 별도 커밋이며 이전 IO 요청을 직접 구성하는 fixture oracle과 method/path/전체 헤더/body/쿠키/redirect/본문 상한을 대조했다. 이후 iOS만 작은 URLSession 어댑터에 연결했다. 준비된 시험 프로필에서도 비정규 공식 URL(HTTP·다른 포트·userinfo·끝점 별칭)은 전송 전 거절한다. 공식 사진은 헤더 준비 뒤 mounted와 계정/프로필 세대를 다시 확인해 떠난 화면의 늦은 GET을 시작하지 않는다. Android 플레이어의 네트워크 분기는 보존했다. 네트워크 AVPlayer/NetworkImage 사용처를 lib·Runner 전체에서 검색했고, iOS 공식 사진은 MemoryImage, 영상은 파일 controller로만 연결된다. 원래 network controller 두 factory는 Android 분기에만 남는다.

네이티브는 main engine에 등록하고 요청별 task ID, 헤더→본문→완료, 단일 본문 chunk ACK,256KiB 대기 큐를 관리한다. 취소 응답은 URLSession의 완료 callback 뒤에 돌려준다. Dart의 `closeAndWait`·본문 구독 취소·시간 제한·계정 교체가 이 종료를 기다린다. 기존의 바깥 재로그인·전국현황·별점 batch·DB 최적화·동기화 catch 계층도 iOS typed 오류를 일반 실패로 낮춰 재시도하거나 다음 신고로 진행하지 않도록 전파한다. 최적화 오류 표시는 typed 오류의 쉬운 안내를 사용한다. 엔진 분리·백그라운드 중단은 typed 오류이며 자동 재전송하지 않는다. 다른 isolate/engine은 연결 불가 오류로 끝난다. native timeout86400초는 Dart의10초~5분보다 뒤의 방어 상한이다.

프로필은 공식 캡처의 독립 버전 값과 실제 UIDevice/CFNetwork/uname 값을 결합한다. UUID는 별도 기기 전용 Keychain 항목이고 WK UA는 비영속 WKWebView에서 외부 페이지 없이 얻는다. 준비 실패는 영구 캐시하지 않는다. iPad는 아직 공식 device_md를 확인하지 못해 프로필과 직접 전송 모두 막는다.

iOS 영상은 URLSession으로 전체 파일을 받은 후 AVPlayer 로컬 파일로 재생한다. 캡처 약47MB에 대한 앱 미리보기 상한100MiB, 기존 캐시 예산300MiB를 근거로 기록했다. 임시 파일은 PrivateFiles의 보호·백업 제외·활성 lease를 사용하고 종료/이탈/계정 변경/다음 시작에 정리한다. 토큰·주소를 파일명이나 로그에 넣지 않는다.

## 요구사항 대응

| 항목 | 증거와 판정 범위 |
|---|---|
| B1·C1 번호 정책 | 양 플랫폼 목적별 fixture, 옛 세션/결측/401/계정 경합, 로그인 계정·문법 오류 무전송 |
| B2 종료 계약 | Dart 헤더 전/본문 중 timeout, 읽지 않은200/401/403/429·부분 읽기·사용자 abort·동시 요청 ACK; 실제 URLSession 취소/동시 ID 순서/엔진 분리 |
| C2 쿠키·redirect | 실제 HTTPS에 시스템 WMONID와 다른 명시 쿠키 한 개,301/302/307/308 미추적, JSON·사진·영상 GET 헤더 이름/고정 값; 포털 다중 Set-Cookie |
| C3 UA·수명·iPad | 실제 WK 프로필/동시 준비, 실패 재준비·revoke race, secondary isolate 거절, background typed 중단, 실제 iPad 무전송 |
| C4 압축·길이 | 실제 Foundation gzip/deflate/br/plain·decoded 초과·긴 chunked·중간 단절; 비압축 길이와 compressed unknown 길이 구별 |
| C5 데이터 계약 | 동일 합성 응답의 추출→정규화→전체 report/raw DB→backup/restore→재파싱→v3; 요청 canary가 응답 head에 있어도 저장/전송되지 않음 |
| C6 과거403 | **원인 미확정**. 로컬 성공을 정부 서버403 수리 증거로 쓰지 않음 |
| C7 가드 결합 | 기존 미준비 무전송 시험 보존, 명시 시험 빌드·준비 성공만 양성 시험, m/www 공용 경계 및 credential-read failure. AOT product에서 시험 define=true여도 거절 |
| C8 Keychain·버전 | 실제 UUID 생성/재읽기와 credential deleteAll 뒤 유지, 잠금·손상은 오류; 버전 출처/확인일 문서화. 물리 수명은 NOT_RUN |
| C9 통합·분리 커밋 | 동일 브랜치의 단계별 커밋·회귀; 정식 Sonnet 검수는 총괄에게 인계 |

## 실행 결과

Flutter3.47.5/Dart3.13.4, Xcode26.6, iOS26.5 Simulator, Debug ad-hoc Simulator 서명 조건이다. 전용 Simulator 부팅 뒤 OS 사진 분석의 높은 CPU를 관측해 해당 시험 Simulator의 mediaanalysisd만 중지한 실행이 있다(앱 코드·다른 Simulator·호스트 daemon 불변). 무거운 단계는 `/tmp/ios-heavy.lock`, Flutter concurrency2, Xcode jobs2로 순차 실행했다. 시험 실행 중 제품 소스는 변경하지 않았다. 최종 커밋 분석은 깨끗한 별도 checkout의 `flutter pub get`→`flutter analyze`로 확인하며 SHA와 결과는 상태 파일에 기록한다.

| 묶음 | 결과 | 로컬 로그 |
|---|---|---|
| S2 Flutter 회귀 |678 PASS | `/tmp/ios-ident-host-regression-last.log` |
| Android 채널 mocks |60 PASS | `/tmp/ios-ident-android-mocks.log` |
| S2 native ledger/fence |23+12 PASS | `/tmp/ios-ident-s2-native.log`, `/tmp/ios-ident-s2-fence.log` |
| 기존 사진·첨부·미준비 경계 |33 PASS | `/tmp/ios-ident-media-regression.log` |
| 기존 재로그인·별점·DB 최적화·동기화 집중 회귀 |202 PASS | `/tmp/ios-ident-owner-regression.log` |
| S1 host |64 files/443 PASS | `/tmp/ios-ident-storage-host.log` |
| S5 host 원래 runner |140 PASS/기존4 FAIL/새 실패0 | `/tmp/ios-ident-s5-host-final.log` |
| S5 Mac native |12 cases+프로세스 중단 잔여 정리1 PASS | `/tmp/ios-ident-s5-native-host.log` |
| 포털·raw·DB·v3·영상 회귀 |107 PASS | `/tmp/ios-ident-contract-regression-final.log` |
| 명시 시험 프로필·전송·양 플랫폼 DB/번호·영상·취소 소유자 |55 PASS | `/tmp/ios-ident-fixtures-55.log` |
| Release AOT 정책 | SR flag=true·prepared=true여도 닫힘 PASS | `/tmp/ios-ident-release-gate.log` |
| 제품 native iPhone |29 PASS(전송14+기존 인증3/복사12) | `/tmp/ios-ident-xctest-bounded.log` |
| 제품 iPad 가드 |1 PASS, 프로필·직접 start 거절/요청0 | `/tmp/ios-ident-ipad.log` |
| 제품 S1·S5 | 최종 실행 결과는 아래 추가 기록 | 상태 파일 |

최종 native 재실행 중 큰 Foundation callback 전체를 소비 기회 전에 큐와 비교하던 원인으로 기존 긴 chunked 시험이 실패했다. 32KiB 조각마다 전달 후 실제 대기량을 검사하도록 고쳐 같은819200바이트 입력/기대값을 통과시켰다. 큐256KiB·본문 상한·타이머를 늘리지 않았으며 ACK 없는 소비자는 buffer_limit로 종료하는 별도 시험도 통과했다.

저장소 제품 실행기의 첫 결합 실행은 일반 test88개를 binding.results로 세지 못하고, 앞선 scenarios가 바꾼 DB factory를 core의 미등록 거절 시험에 물려준 무효 실행이었다. 원래 시험·입력·단언을 유지하고 suite별 새 앱 프로세스 및 모든 LiveTest 최종 결과/오류 관측으로 실행기를 고쳤다. 분리 실행에서 core12/S5 files2는 통과했다. 원래 ordinary test 이름 하나가 중복돼 결과를 이름 map으로 쓰면88개가87개가 되는 기록 결함도 순번 목록으로 고쳤다(이름·시험은 바꾸지 않음). 최종 목록은 순번0~87을 모두 보존한다. 첫 실행의 잘못된14개 영수증과 core 실패는 `.agent-runs/ios-ident/storage-product-invalid-combined*`에 보존했다.

S5의 기존 실패 이름은 `home categories, location badges and conditional other with real renders`, `folder selection sheet light dark scales no overflow and accessibility`, `document search and compact sort remain readable at large scales`, `C2 production exclusion refuses a second isolate until actual release`다. 기대값·입력·skip을 변경하지 않았다. 최초 잘못된 host 직접 실행은 canonical TMPDIR/Darwin fixture 설정을 빠뜨린 무효 실행으로 제외했고, 원래 runner로 재실행했다.

동일 합성 결과의 수신 경계도 고정된 map `190399c2157e3870ff710bd44bbda19bcf92d24e`의 `validateRawDetail`, parser `3b4bc3999cabf62ee67b9e35075d390ba430d820`의 `parse_report`/community adapter로 확인했다. 양 플랫폼 raw 검증과 parsed/DTO/fact 동등성 PASS. 플랫폼 간 DB 비교는 실행 시각인 synced_at을 제외한 report 전 열과 raw 전 열을 대조하며, 각 백업/복원은 synced_at을 포함한 전 열을 보존하는지 단언한다. 로그는 `/tmp/ios-ident-map-contract.log`, `/tmp/ios-ident-parser-contract.log`다. 이는 **같은 합성 응답**의 계약 증거이며 실제 두 플랫폼 서버 응답의 의미 동등성을 주장하지 않는다.

### 영상 실제 화면

전용 iPhone17Pro Simulator, AppTheme.light·기본 글꼴 크기·한국어 fixture(1206×2622 framebuffer, 논리402×874·scale3, 기기 기본 글꼴)로 실제 Flutter framebuffer를 캡처했다. `integration_test/ios_ident_video_test.dart`와 `tool/ios_ident/capture_video.py`가 진행→취소→재시도→로컬 재생→완료 삭제를 단언한다. 네트워크 플레이어 factory는 실패하도록 주입했고 호출0이다. 실제 EventChannel을 공유한 동시 요청4개(gzip/deflate/br/plain)의 정확한 본문도 확인했다. 로컬 서버 기록은 전체 파일 GET2, Range/Content-Type 없음, 재생 중 HTTP0이다.

| 상태 | 기대/실제 | 캡처 |
|---|---|---|
| 받는 중 | 쉬운 안내·진행 표시·취소가 보임 PASS | `.agent-runs/ios-ident/video-progress.png` |
| 취소 | 취소 안내·재시도 노출 PASS | `.agent-runs/ios-ident/video-cancelled.png` |
| 준비 | 로컬 영상·재생 조작 표시 PASS | `.agent-runs/ios-ident/video-local-ready.png` |

`sr-flutter-visual-qa` 절차 중 실제 렌더·안내 잘림·조작 가림을 확인했다. 새 취소 버튼은 label/button/tap semantics와 범위를 그 버튼으로 한 iOS44pt MinimumTapTargetGuideline도 PASS다. 새 golden을 만들거나 기존 golden을 갱신하지 않았다. 별도 어두운 화면/좁은 폭/큰 글꼴/화면 전체 접근성 Guideline 매트릭스는 NOT_RUN이며 이 캡처를 그 검수 통과로 쓰지 않는다. Client 모드는 모바일 일원화로 진입 금지 상태다.

## 미실행·한계

S1 Mac host는 기존64파일 목록이다. 별도 외부 process-kill14경계는 이번 실행 NOT_RUN이다(저장 커널·SQLite C 변경 없음).

실계정 읽기 E2E, 정부 서버403 원인 확인, 실기기 Keychain 재부팅/재설치/다른 기기 백업 복원, 공식 영상의 실제 코덱, Linux 전체 CI, Android S20은 **NOT_RUN**이다. 네이티브 코드가 NSError 설명을 전달하지 않아도 OS CFNetwork 자체 진단은 실패한 URL을 console에 출력할 수 있다(합성 cut fixture에서 관측). 실계정 후속 확인에서 console 원문을 공유·보존하지 않는다. ATS 예외·인증서 검증 변경·background URLSession/BGTask는 추가하지 않았다.
