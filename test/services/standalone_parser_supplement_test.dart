// 보완요청 판정: 앱용 원본은 기한 플래그 없이도 보완 중(2026-10-25 사용자 결정), 포털·PC 원본은 PC 파서와 같은 규칙.
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/standalone_parser.dart';

Map<String, dynamic> _detail({
  Object? finished,
  Object? completed,
  bool native = false,
}) => {
  'C_NO': 'SYN1',
  'C_NOW': 0,
  'SPLMNT_DMND_NO': 1,
  'SPLMNT_FNSH_YN': finished,
  'SPLMNT_CMPTN_YN': completed,
  'answers': <Object>[],
  if (native) 'STTEMNT_IMAGE_URL_ORG': '',
};

void main() {
  test('portal record keeps the PC rule: only N/N is an open supplement', () {
    expect(parseJsonToReport({}, _detail(finished: 'N', completed: 'N')).status, '보완요청');
    expect(
      parseJsonToReport({}, _detail(finished: 'N', completed: null)).status,
      isNot('보완요청'),
      reason: '포털 원본의 빈 완료 플래그는 예전처럼 보완 중으로 보지 않는다',
    );
    expect(parseJsonToReport({}, _detail(finished: 'Y', completed: 'N')).status, isNot('보완요청'));
  });

  test('app record without the portal deadline flag is an open supplement', () {
    expect(parseJsonToReport({}, _detail(native: true)).status, '보완요청');
    expect(
      parseJsonToReport({}, _detail(native: true, completed: 'N')).status,
      '보완요청',
    );
    expect(
      parseJsonToReport({}, _detail(native: true, completed: 'Y')).status,
      isNot('보완요청'),
    );
  });
}
