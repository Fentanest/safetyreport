# 복구 source의 보존 서명 검증

`auth/recovery/frozen_continuity.dart`는 UPLOAD의 기존 연결·읽기 전용 snapshot/stream을 소비하는 **F 부분 검사**다. 반환값은 native 복구 승인, 동의·AuthTicket, 전송 허가 또는 Source proof가 아니다. 원 coordinator는 별도로 authority/program·전체 source inventory·원 intake·현재 native 승인 체인을 확인해야 한다.

빈 inventory는 hypothetical key를 만들거나 읽지 않는다. coherent/remoteUnknown의 보존 signing body는 원 stream이 실제 row digest와 raw 크기/hash를 재확인한 뒤, CONTROL이 원 signingBytes/P1363 서명을 readonly 기존 JWK로 실제 P-256/SHA256 검증한다. native 지문은 canonicalV3(JWK)의 SHA256이며 서버 key_id UUID/SPKI SHA와 비교하지 않는다. scope는 원 session_id의 v3Hash, sequence는 원 값이며 counter가 존재하고 충분해야 한다. 키·counter를 다시 읽어 원 키의 안정성과 단조 값을 확인하고 원 A/F snapshot을 다시 대조한다. Native를 기다리는 동안 같은 SQL transaction을 열어 두지 않는다.

`remoteUnknown`은 immutable 원 요청의 원격 효과가 불명이라는 뜻이다. F0로 바꾸지 않으며, 실제 서명/키/counter/scope와 나머지 source 검증을 모두 통과해야 다음 원 복구 단계가 가능하다. invalid/unsupported/unreadable은 이 검사에서 blocked다. 서명이 맞아도 raw.body의 별도 hash 검증이 실패하면 진행하지 않는다. 원 요청을 재서명하거나 key_id·sequence를 바꾸지 않는다.

unsigned cursor/scan 등은 `observedUseTraceRows`로 유지한다. F 서명이 없더라도 기존 사용 흔적이면 empty/D228 부재로 내리지 않는다. 이 흔적만으로 native가 과거 bound였다고 주장하지도 않는다. 원 batch가 없어도 superseded 원 signed body를 읽고 실제 서명을 검증한다. 원본 소실·미지원 legacy 형식은 빈 inventory가 아니다.

현재 실제 native readonly key/counter port의 Source coordinator 연결과 전체 source 승인 encoder는 후속이다. 테스트의 synthetic 공개 시험키와 readonly 관찰은 production keystore/서버 현재 권한의 증거가 아니다. 로컬 서명 연속성 성공을 '전송 가능' 표시로 쓰지 않는다.
