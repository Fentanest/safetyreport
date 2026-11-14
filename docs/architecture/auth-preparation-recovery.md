# 연결 준비 상태의 재확인

`AuthProductLifecycle`은 같은 DB incarnation을 실제로 검증하고 business/transition
adapter를 설치한 전이에서만 `installations` 이벤트를 낸다. 이미 설치됐다는 관찰은
이벤트를 다시 내지 않는다. 이벤트는 실행 권한·세션·업로드 허가가 아니다.

`CommunityAuthService.load/recheckPreparation`은 같은 identity/scope의 실행에
합류한다. 설치와 startup recovery를 끝내고 같은 저장 세션·producer임을 확인한
뒤에만 기본 화면 상태를 반영한다. 후보 확인·브라우저 대기·토큰 교환은 보존하며,
계정 전환 중 설치 이벤트는 전환이 끝난 뒤 다시 확인한다. 설치/저장소 대기는
연결 준비 상태와 재확인 안내로 남긴다. 토큰이 있다는 이유로 connected를 만들지 않는다.

관측 중인 preparing 서비스는 같은 isolate의 실제 후속 설치 성공 이벤트를 받아
재확인한다. 이벤트 listener는 서비스를 강하게 붙잡지 않고 preparing이 끝나면
해제한다. 다른 FlutterEngine의 Dart 이벤트는 공유되지 않으므로 설정 카드의
“다시 확인”도 동일한 실제 설치·recovery 입구를 사용한다. 시간 경과로 상태를
넘기거나 인증 세션을 지우지 않는다.

DB/mode를 교체하는 지정 통합 담당자는 교체 전에 활성 서비스의
`invalidatePreparation()`을 호출하여 이전 비동기 결과·설치 관측을 무효화한다.
이 API는 session/native 권한을 바꾸지 않는다. 기존 계정 변경은 identity revision으로
별도로 무효화한다. gate/main의 새 초기 설정 진입 권한과 이 화면 상태를 합치지 않는다.

검증은 실제 Dart M1f 설치/ownership + 임시 SQLite + 주입 native transport로 한다.
CapacityWait를 실제 입장 지점에서 반환하면 UI는 preparing과 재확인 버튼을 유지하고,
후속 실제 설치·recovery 성공 뒤 자동 또는 버튼 재확인으로만 connected가 된다.
단말/서버에서 B의 용량 회복을 실행한 시험과 이 서비스/렌더 시험을 구별한다.
