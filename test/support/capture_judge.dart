// 수집 판정 인자는 비어 있을 수 없다(검수 P2-2). 시험이 판정과 무관한 수집을 돌릴 때
// 예전에 null로 두던 자리에 이 값을 넣는다 — 판정 원천이 없는 실행(공용 저장소를 열지
// 못한 경우)과 같은 결과다: 개인 저장만 하고 공유 쪽은 정하지 않는다(재시도 의도 보존).
import 'package:safetyreport/community/sharing/sharing_status.dart';

const personalOnlyInTest = PersonalOnlyCapture(
  PersonalOnlyReason.storeUnavailable,
);
