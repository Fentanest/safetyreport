// parseJsonToReport 의 단계별 경계값 시험. 네 단계(기본정보·답변·과태료/상태·첨부)와
// 목록/상세 공통 규칙을 값으로 고정한다. 서버 응답은 모두 합성 값이다.
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/standalone_parser.dart';

Map<String, dynamic> _detail({
  String contents = '',
  Object? cNow = 10,
  List<Map<String, dynamic>> answers = const [],
  Map<String, dynamic> extra = const {},
}) => {
  'C_NO': 'SYN-1',
  'C_A_CONTENTS': contents,
  'C_NOW': cNow,
  'answers': answers,
  ...extra,
};

Map<String, dynamic> _answer({
  String? managerType,
  String? procStat,
  String? orgName,
  String? orgCode,
  String? person,
  String? date,
  String? contents,
}) => {
  'C_MANAGER_TYPE_NM': ?managerType,
  'C_R_PROC_STAT_NM': ?procStat,
  'C_MANAGE_ORG_NAME': ?orgName,
  'C_MANAGE_ORG': ?orgCode,
  'C_MANAGE_MAN': ?person,
  'C_DATE': ?date,
  'C_MANAGE_CONTENTS': ?contents,
};

final _parkingContent = [
  '본 신고는 안전신문고 앱의 불법주정차신고 메뉴로 접수된 신고입니다',
  '',
  '* 차량번호 : 12가 3456',
  '발생일자 : 2026.01.02',
  '발생시각 : 08:10',
].join('\n');

final _trafficContent = [
  '본 신고는 안전신문고 앱의 자동차·교통위반 메뉴로 접수된 신고입니다',
  '',
  '* 차량번호 : 56다7890',
].join('\n');

void main() {
  group('단계 1 — 신고 기본정보·보완 완료 덮어쓰기', () {
    test('보완 완료 값이 차량번호·발생일시·장소·좌표를 덮어쓴다', () {
      final parsed = parseJsonToReport(
        {},
        _detail(
          contents: _parkingContent,
          extra: {
            'RN_ADRES': '서울 A로 1',
            'C_A_W': '37.5',
            'C_A_E': '127.0',
            'SPLMNT_CMPTN_DT': 1700000000000,
            'SPLMNT_CMPTN_YN': 'Y',
            'SPLMNT_VHRNO': '34나 5678',
            'SPLMNT_DEVEL_DATE': '20260105',
            'SPLMNT_DEVEL_TIME': '1315',
            'SPLMNT_RN_ADRES': '부산 B로 2',
            'SPLMNT_C_A_W': '35.1',
            'SPLMNT_C_A_E': '129.1',
          },
        ),
      );
      expect(parsed.carNumber, '34나5678');
      expect(parsed.occurrenceDate, '2026-01-05');
      expect(parsed.occurrenceTime, '13:15');
      expect(parsed.location, '부산 B로 2');
      expect(parsed.latitude, 35.1);
      expect(parsed.longitude, 129.1);
    });

    test('SPLMNT_CMPTN_YN == N 이면 덮어쓰지 않는다', () {
      final parsed = parseJsonToReport(
        {},
        _detail(
          contents: _parkingContent,
          extra: {
            'RN_ADRES': '서울 A로 1',
            'C_A_W': '37.5',
            'C_A_E': '127.0',
            'SPLMNT_CMPTN_DT': 1700000000000,
            'SPLMNT_CMPTN_YN': 'N',
            'SPLMNT_VHRNO': '34나 5678',
            'SPLMNT_DEVEL_DATE': '20260105',
            'SPLMNT_DEVEL_TIME': '1315',
            'SPLMNT_RN_ADRES': '부산 B로 2',
            'SPLMNT_C_A_W': '35.1',
            'SPLMNT_C_A_E': '129.1',
          },
        ),
      );
      expect(parsed.carNumber, '12가3456');
      expect(parsed.occurrenceDate, '2026-01-02');
      expect(parsed.occurrenceTime, '08:10');
      expect(parsed.location, '서울 A로 1');
      expect(parsed.latitude, 37.5);
      expect(parsed.longitude, 127.0);
    });

    test('보완 장소가 비면 좌표만 보완 값으로 바꾼다', () {
      final parsed = parseJsonToReport(
        {},
        _detail(
          contents: _parkingContent,
          extra: {
            'RN_ADRES': '서울 A로 1',
            'C_A_W': '37.5',
            'C_A_E': '127.0',
            'SPLMNT_CMPTN_DT': 1700000000000,
            'SPLMNT_CMPTN_YN': 'Y',
            'SPLMNT_RN_ADRES': '',
            'SPLMNT_C_A_W': '35.1',
            'SPLMNT_C_A_E': '129.1',
          },
        ),
      );
      expect(parsed.location, '서울 A로 1');
      expect(parsed.latitude, 35.1);
      expect(parsed.longitude, 129.1);
    });

    test('VHRNO 가 있으면 본문 차량번호보다 우선한다', () {
      final parsed = parseJsonToReport(
        {},
        _detail(
          contents: _parkingContent,
          extra: {'VHRNO': '99허 0001'},
        ),
      );
      expect(parsed.carNumber, '99허0001');
    });

    test('대한민국 범위를 벗어난 좌표는 비운다', () {
      final parsed = parseJsonToReport(
        {},
        _detail(
          contents: _parkingContent,
          extra: {'RN_ADRES': '서울 A로 1', 'C_A_W': '50.0', 'C_A_E': '127.0'},
        ),
      );
      expect(parsed.latitude, isNull);
      expect(parsed.longitude, isNull);
    });
  });

  group('단계 2 — 최신 처리기관 답변', () {
    test('비종결 라벨은 C_R_PROC_STAT_NM 으로 보완하고 기관코드 선행 0 을 보존한다', () {
      final parsed = parseJsonToReport(
        {},
        _detail(
          contents: _trafficContent,
          cNow: 10,
          answers: [
            _answer(
              managerType: '진행',
              procStat: '수용',
              orgName: '서울강서경찰서',
              orgCode: '0123456',
              person: '홍길동',
              date: '2026-03-05 10:00:00',
              contents: '처리\u00a0완료',
            ),
          ],
        ),
      );
      expect(parsed.status, '수용');
      expect(parsed.agency, '서울강서경찰서');
      expect(parsed.agencyCode, '0123456');
      expect(parsed.manager, '홍길동');
      expect(parsed.responseDate, '2026-03-05');
      expect(parsed.processContent, '처리 완료');
    });

    test('비종결 라벨에 대체 상태가 없으면 신고 상태(C_NOW)로 보완한다', () {
      final parsed = parseJsonToReport(
        {},
        _detail(
          contents: _trafficContent,
          cNow: 11,
          answers: [_answer(managerType: '처리중', orgName: '기관')],
        ),
      );
      expect(parsed.result, '일부수용');
      expect(parsed.status, '일부수용');
    });

    test('모르는 C_NOW 에서 답변이 검토중이면 처리중으로 남긴다', () {
      final parsed = parseJsonToReport(
        {},
        _detail(
          contents: _trafficContent,
          cNow: 12,
          answers: [_answer(managerType: '검토중', orgName: '기관')],
        ),
      );
      expect(parsed.result, '검토중');
      expect(parsed.status, '처리중');
      expect(parsed.processingFinish, 'N');
    });

    test('답변이 없으면 기관·담당자·답변일을 비우고 처리중으로 둔다', () {
      final parsed = parseJsonToReport(
        {},
        _detail(contents: _trafficContent, cNow: 0),
      );
      expect(parsed.status, '처리중');
      expect(parsed.agency, '');
      expect(parsed.agencyCode, isNull);
      expect(parsed.manager, '');
      expect(parsed.responseDate, '');
      expect(parsed.processContent, '');
      expect(parsed.processingFinish, 'N');
    });

    test('기관코드가 없으면 null 로 둔다', () {
      final parsed = parseJsonToReport(
        {},
        _detail(
          contents: _trafficContent,
          cNow: 10,
          answers: [_answer(managerType: '수용', orgName: '기관')],
        ),
      );
      expect(parsed.agency, '기관');
      expect(parsed.agencyCode, isNull);
    });
  });

  group('단계 3 — 과태료·범칙금·최종 상태', () {
    test('범칙금과 벌점을 함께 읽는다', () {
      final parsed = parseJsonToReport(
        {},
        _detail(
          contents: _trafficContent,
          cNow: 10,
          answers: [
            _answer(
              managerType: '수용',
              orgName: '서울경찰청',
              contents: '범칙금 40,000원, 벌점 15점 부과',
            ),
          ],
        ),
      );
      expect(parsed.fineInfo, '범칙금: 40,000원');
      expect(parsed.penaltyPoints, '벌점: 15점');
      expect(parsed.status, '수용');
    });

    test('명시 과태료 금액을 그대로 쓴다', () {
      final parsed = parseJsonToReport(
        {},
        _detail(
          contents: _parkingContent,
          cNow: 10,
          answers: [
            _answer(
              managerType: '수용',
              orgName: '부천시청',
              contents: '과태료 40,000원 부과',
            ),
          ],
        ),
      );
      expect(parsed.fineInfo, '과태료: 40,000원');
      expect(parsed.penaltyPoints, '');
    });

    test('주정차 메뉴가 수용이면 금액 없이 과태료로 표시한다', () {
      final parsed = parseJsonToReport(
        {},
        _detail(
          contents: _parkingContent,
          cNow: 10,
          answers: [
            _answer(
              managerType: '수용',
              orgName: '부천시청',
              contents: '현장 단속 완료',
            ),
          ],
        ),
      );
      expect(parsed.fineInfo, '과태료');
      expect(parsed.penaltyPoints, '');
    });

    test('주정차 메뉴의 일부수용은 미확인으로 남긴다', () {
      final parsed = parseJsonToReport(
        {},
        _detail(
          contents: _parkingContent,
          cNow: 11,
          answers: [
            _answer(
              managerType: '일부수용',
              orgName: '부천시청',
              contents: '일부 내용만 인정',
            ),
          ],
        ),
      );
      expect(parsed.status, '일부수용');
      expect(parsed.fineInfo, '미확인');
    });

    test('불수용 교정 문구는 금액을 지우고 불수용으로 닫는다', () {
      final parsed = parseJsonToReport(
        {},
        _detail(
          contents: _trafficContent,
          cNow: 10,
          answers: [
            _answer(
              managerType: '기타',
              orgName: '서울경찰청',
              contents: '과태료 40,000원 대상이나 증거가 부족하여 처벌이 어려운 점 양해 바랍니다.',
            ),
          ],
        ),
      );
      expect(parsed.status, '불수용');
      expect(parsed.fineInfo, '');
      expect(parsed.penaltyPoints, '');
      expect(parsed.processingFinish, 'Y');
    });

    test('경고 문구는 금액 대신 경고로 표시한다', () {
      final parsed = parseJsonToReport(
        {},
        _detail(
          contents: _trafficContent,
          cNow: 15,
          answers: [
            _answer(
              managerType: '기타',
              orgName: '서울경찰청',
              contents: '교통질서 안내장을 발송했습니다.',
            ),
          ],
        ),
      );
      expect(parsed.status, '기타');
      expect(parsed.fineInfo, '경고');
    });

    test('취하는 금액을 남기지 않고 종결한다', () {
      final parsed = parseJsonToReport(
        {},
        _detail(
          contents: _parkingContent,
          cNow: 20,
          answers: [
            _answer(
              managerType: '수용',
              orgName: '부천시청',
              contents: '과태료 40,000원 부과',
            ),
          ],
        ),
      );
      expect(parsed.status, '취하');
      expect(parsed.result, '취하');
      expect(parsed.fineInfo, '');
      expect(parsed.penaltyPoints, '');
      expect(parsed.processingFinish, 'Y');
    });

    test('답변완료 대역(C_NOW 16~19)은 답변이 있으면 답변완료로 닫는다', () {
      final parsed = parseJsonToReport(
        {},
        _detail(
          contents: _trafficContent,
          cNow: 16,
          answers: [_answer(orgName: '기관', contents: '검토 결과 특이사항 없음')],
        ),
      );
      expect(parsed.result, '16');
      expect(parsed.status, '답변완료');
      expect(parsed.processingFinish, 'Y');
    });

    test('보완 요청 중이면 보완요청으로 남긴다', () {
      final parsed = parseJsonToReport(
        {},
        _detail(
          contents: _trafficContent,
          cNow: 0,
          extra: {
            'SPLMNT_DMND_NO': 1,
            'SPLMNT_FNSH_YN': 'N',
            'SPLMNT_CMPTN_YN': 'N',
          },
        ),
      );
      expect(parsed.status, '보완요청');
      expect(parsed.processingFinish, 'N');
      expect(parsed.supplementOpen, isTrue);
    });
  });

  group('단계 4 — 지도·첨부파일', () {
    test('MAPIMG 는 지도로 빼고 상대경로에 도메인을 붙인다', () {
      final parsed = parseJsonToReport(
        {},
        _detail(
          contents: _parkingContent,
          extra: {
            'ARR_C_FILES': [
              {'FILE_URL': '/upload/MAPIMG_1.png'},
              {'FILE_URL': '/fileDown/singo/photo.JPG', 'ORGINL_FILE_NM': 'photo.JPG'},
              {'FILE_URL': '/fileDown/singo/doc.hwp', 'ORGINL_FILE_NM': 'doc.hwp'},
            ],
          },
        ),
      );
      expect(parsed.mapImage, 'https://www.safetyreport.go.kr/upload/MAPIMG_1.png');
      expect(parsed.attachedPhotos, 'https://www.safetyreport.go.kr/fileDown/singo/photo.JPG');
      expect(parsed.attachedFiles, 'https://www.safetyreport.go.kr/fileDown/singo/doc.hwp');
    });

    test('STTEMNT_IMAGE_URL 이 있으면 지도로 쓰고 같은 주소는 첨부에서 뺀다', () {
      final parsed = parseJsonToReport(
        {},
        _detail(
          contents: _parkingContent,
          extra: {
            'STTEMNT_IMAGE_URL': '/upload/MAPIMG_main.png',
            'ARR_C_FILES': [
              {
                'FILE_URL': '/upload/MAPIMG_main.png',
                'ORGINL_FILE_NM': 'MAPIMG_main.png',
              },
              {'FILE_TY': '8', 'FILE_URL': '/fileDown/singo/cam.bin', 'ORGINL_FILE_NM': 'cam.bin'},
            ],
          },
        ),
      );
      expect(parsed.mapImage, 'https://www.safetyreport.go.kr/upload/MAPIMG_main.png');
      expect(parsed.attachedPhotos, 'https://www.safetyreport.go.kr/fileDown/singo/cam.bin');
      expect(parsed.attachedFiles, '');
    });

    test('이미 있는 첨부는 보완 첨부에서 빼고 webp 는 사진으로 나눈다', () {
      final parsed = parseJsonToReport(
        {},
        _detail(
          contents: _parkingContent,
          extra: {
            'ARR_C_FILES': [
              {
                'FILE_URL': 'https://m.safetyreport.go.kr/fileDown/singo/a.jpg',
                'ORGINL_FILE_NM': 'a.jpg',
              },
            ],
          },
        ),
        supplementFiles: [
          {'FILE_URL': 'https://m.safetyreport.go.kr/fileDown/singo/a.jpg'},
          {
            'FILE_URL': 'https://m.safetyreport.go.kr/fileDown/singo/s.webp',
            'ORGINL_FILE_NM': 's.webp',
          },
          {
            'FILE_URL': 'https://m.safetyreport.go.kr/fileDown/singo/s.pdf',
            'ORGINL_FILE_NM': 's.pdf',
          },
        ],
      );
      expect(parsed.attachedPhotos, 'https://m.safetyreport.go.kr/fileDown/singo/a.jpg');
      expect(parsed.supplementPhotos, 'https://m.safetyreport.go.kr/fileDown/singo/s.webp');
      expect(parsed.supplementFiles, 'https://m.safetyreport.go.kr/fileDown/singo/s.pdf');
    });

    test('ATCH_FILE_ID 만 있으면 파일 주소를 만든다', () {
      final parsed = parseJsonToReport(
        {},
        _detail(
          contents: _parkingContent,
          extra: {
            'files': [
              {'ATCH_FILE_ID': 'ABC123', 'ORGINL_FILE_NM': 'x.png'},
            ],
          },
        ),
      );
      expect(parsed.attachedPhotos, 'https://www.safetyreport.go.kr/fileDown/singo/ABC123');
    });
  });

  group('목록·상세 공통 — 제목 정리와 만족도조사여부', () {
    const title = '(불법주정차신고) (소방) 소화전 주차';

    test('제목은 첫 ")" 뒤부터 남긴다(안쪽 괄호는 보존)', () {
      final item = {
        'C_NOW': '10',
        'C_A_TITLE': title,
        'C_DATE': '2026-03-02 18:30:00',
        'STSFDG_SCORE': '0',
      };
      expect(titleFieldsFromListItem(item)['신고명'], '(소방) 소화전 주차');
      expect(
        parseJsonToReport(item, {
          'C_A_CONTENTS': '',
          'C_NOW': 10,
          'C_A_TITLE': title,
          'C_DATE': '2026-03-02 18:30:00',
          'STSFDG_SCORE': '0',
        }).name,
        '(소방) 소화전 주차',
      );
    });

    for (final cNow in [0, 10, 11, 12, 14, 15, 20, 30]) {
      test('C_NOW $cNow 만족도조사여부가 목록과 상세에서 같다', () {
        final item = {
          'C_NOW': '$cNow',
          'C_A_TITLE': title,
          'C_DATE': '2026-03-02 18:30:00',
          'STSFDG_SCORE': '0',
        };
        final fields = titleFieldsFromListItem(item);
        final parsed = parseJsonToReport(item, {
          'C_A_CONTENTS': '',
          'C_NOW': cNow,
          'C_A_TITLE': title,
          'C_DATE': '2026-03-02 18:30:00',
          'STSFDG_SCORE': '0',
        });
        expect(parsed.pollStatus, fields['만족도조사여부']);
      });
    }

    test('별점 점수가 있으면 만족도조사여부는 참여 완료다', () {
      final item = {
        'C_NOW': '12',
        'C_A_TITLE': title,
        'STSFDG_SCORE': '4',
      };
      expect(titleFieldsFromListItem(item)['만족도조사여부'], '참여 완료');
      final parsed = parseJsonToReport(item, {
        'C_A_CONTENTS': '',
        'C_NOW': 12,
        'C_A_TITLE': title,
        'STSFDG_SCORE': '4',
      });
      expect(parsed.pollStatus, '참여 완료');
      expect(parsed.rating, 4);
    });
  });
}
