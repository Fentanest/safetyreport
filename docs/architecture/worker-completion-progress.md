# 원 worker의 완료 진행

`sendWorkerFinish`는 원 worker session에 진행 listener를 먼저 설치한다. broker의 실제 source Future 종료, 원 manager의 token/close 확인, 원 요청 ACK, 소유 자원 cleanup 완료가 읽기 전용 진행 사건을 만든다. 사건은 완료 proof나 실행 권한이 아니다. 원 collector가 실제 Future·자원·관련 close와 native Root 조건을 다시 확인한다.

Listener는 원 session·outcome·close factory를 고정하고 같은 completion packet/proof를 재사용한다. 실행 중 들어온 진행은 revision으로 남겨 두고 현재 시도가 pending으로 끝난 뒤 넘겨받는다. 같은 시점의 여러 사건은 single-flight로 합친다. 시간 상한·주기 polling·새 WorkManager 작업은 사용하지 않으며 성공 뒤 구독과 늦은 재전송을 끊는다.

재시도 시도 자체가 진행을 만들면 실패한 close가 무한히 자신을 깨울 수 있다. 따라서 compatibility finalizer의 성공/실패만으로는 새 진행을 발행하지 않는다. 실제 manager token 해제·DB close 확인은 계속 발행한다. 성공한 원 extra-close Future는 다시 실행하지 않아도 collector의 별도 manager receipt 검증이 필요하다. Void 반환을 proof로 승격하지 않는다.

`runFixedCommunityBackground`의 새 isolate는 다른 isolate의 메모리 pending을 상속하지 않는다. 재진입은 새 entry 실행이 아니라 원 listener가 같은 `sendWorkerFinish`를 호출한다. native stop/deadline 뒤에도 같은 원 cleanup/packet만 처리하며 정상 업무 입장을 다시 열지 않는다.

현재 구현은 Dart 내부 실제 진행에 한정한다. Native session queue/ref 해소의 `completionProgress` dirty mailbox와 terminal-result 확인은 optlink-4.6 계약/Native 구현을 별도 소비한다. event의 Received ACK를 finish 결과 수신 확인으로 취급하거나 event handler에서 sender를 await하지 않는다. 그 연결 전에는 전체 worker 재진입 수리가 완료됐다고 세지 않는다. 실제 FlutterEngine/WorkManager 기기 수명은 별도 검증 대상이다.

## Foreground와 legacy engine

`beginOwnedControlDisposal({broker})`가 반환한 operation의 `done`은 실제 완료에서만 성공한다. `status`는 waitingSource/waitingNative/blocked/complete와 고정 reason을 제공한다. 같은 broker의 호출은 같은 operation을 공유하고, pending을 false 반환이나 성공으로 소비하지 않는다. 원 source가 끝내지 못하면 blocked 이유를 표시하되 engine 종료 권한을 주지 않는다. D236의 native rundown은 별도 근거다.

기존 `closeOwnedControlBeforeEngineDisposal`는 worker controller가 쓰는 단일 시도 함수다. AppExit와 legacy dispatcher는 횟수 제한 고리를 만들지 않고 operation.done을 기다린다. Native4.6의 foreground terminal reply는 원 packet/proof와 대조해 이 대기에 연결한다.
