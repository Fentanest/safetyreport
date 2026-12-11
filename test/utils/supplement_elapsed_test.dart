import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/utils/report_duration.dart';

Report _report({
  String status = '보완요청',
  String requested = '2026-10-01',
  String date = '2026-09-20',
}) => Report.fromJson({'처리상태': status, '신고일': date, '보완_요청일시': requested});

void main() {
  test('당일은 1일째, 하루 지나면 2일째, 5일 지나면 6일째다', () {
    expect(
      supplementElapsedLabel(_report(), today: DateTime(2026, 10, 1, 23, 59)),
      '보완요청 온 지 1일째',
    );
    expect(
      supplementElapsedLabel(_report(), today: DateTime(2026, 10, 2)),
      '보완요청 온 지 2일째',
    );
    expect(
      supplementElapsedLabel(_report(), today: DateTime(2026, 10, 6)),
      '보완요청 온 지 6일째',
    );
  });

  test('시각이 붙은 일시도 달력 날짜로만 센다', () {
    expect(
      supplementElapsedLabel(
        _report(requested: '2026-10-01 15:30:00'),
        today: DateTime(2026, 10, 3, 8),
      ),
      '보완요청 온 지 3일째',
    );
  });

  test('일시가 결측이거나 잘못됐거나 미래이면 세지 않는다', () {
    for (final value in [
      '',
      ' ',
      '-',
      'null',
      '2026-02-30',
      '2026-13-01',
      'bad',
      '2026-10-01garbage',
    ]) {
      expect(
        supplementElapsedLabel(
          _report(requested: value),
          today: DateTime(2026, 10, 10),
        ),
        isNull,
        reason: '일시 "$value"',
      );
    }
    expect(
      supplementElapsedLabel(_report(), today: DateTime(2026, 9, 30)),
      isNull,
      reason: '미래 요청은 경과일을 추측하지 않는다',
    );
  });

  test('보완요청 외 상태는 경과일을 표시하지 않는다', () {
    for (final status in ['처리중', '진행', '검토중', '수용', '불수용', '취하', '']) {
      expect(
        supplementElapsedLabel(
          _report(status: status),
          today: DateTime(2026, 10, 6),
        ),
        isNull,
        reason: status,
      );
      expect(canTrackSupplementElapsedDays(_report(status: status)), isFalse);
    }
    expect(canTrackSupplementElapsedDays(_report()), isTrue);
    expect(canTrackSupplementElapsedDays(_report(requested: '')), isFalse);
    expect(canTrackSupplementElapsedDays(_report(requested: 'bad')), isFalse);
  });

  test('기존 reportDurationLabel은 보완요청을 기간으로 추측하지 않는다', () {
    expect(
      reportDurationLabel(_report(), today: DateTime(2026, 10, 10)),
      isNull,
    );
    expect(
      reportDurationLabel(
        _report(date: '2026-09-20', requested: '2026-10-01'),
        today: DateTime(2026, 10, 10),
      ),
      isNull,
    );
  });
}
