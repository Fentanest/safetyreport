// Synthetic reports shared by device and host coverage checks.
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/duplicate_projection_service.dart';
import 'restore_gate_data.dart';

const _cats = ['traffic', 'parking', 'safety', 'living', 'other'];
const _entries = [
  '자동차·교통위반-신호위반',
  '불법 주정차-소화전',
  '안전-도로 파손',
  '생활불편-쓰레기',
  '기타-기타',
];

String gateLongText(int seed, int len) {
  const chunk = '긴 본문 줄 — 한글/English/숫자 0123 "따옴표" \'홑\' <tag> & % _ \\ ✓🚗\n';
  final b = StringBuffer('[$seed]');
  while (b.length < len) {
    b.write(chunk);
  }
  return b.toString().substring(0, len);
}

/// NULL / '' / value rotation so both NULL and empty string appear per column.
Object? gateTriValue(int i, int k, Object v) => switch ((i + k) % 3) {
  0 => null,
  1 => '',
  _ => v,
};

Map<String, Object?> gateReportRow(int i) {
  final dup = i < 90 ? i ~/ 3 : -1; // 30 duplicate groups of 3
  final car = dup >= 0 ? '${10 + dup}가${1000 + dup}' : '${i % 90}나${2000 + i}';
  final body = dup >= 0
      ? '중복 신고 본문 $dup\n같은 차량 같은 장소\r\n두 번째 줄'
      : (i % 37 == 0 ? gateLongText(i, 60000) : '신고 본문 $i\n줄바꿈 포함\t탭');
  return {
    'ID': 'G${i.toString().padLeft(5, '0')}',
    '상태': gateTriValue(i, 0, i.isEven ? '처리완료' : '처리중'),
    '신고번호': 'SPP-2611-${(100000 + i)}',
    '신고명': _entries[i % 5],
    '신고일':
        '2026-${(1 + i % 12).toString().padLeft(2, '0')}-${(1 + i % 28).toString().padLeft(2, '0')}',
    '만족도조사여부': gateTriValue(i, 1, i % 4 == 0 ? 'Y' : 'N'),
    '별점': i % 6 == 0 ? null : (i % 5) + 1,
    '별점사유': gateTriValue(i, 2, '별점 사유 $i\n둘째 줄'),
    '감시목록': 'N',
    '처리상태': gateTriValue(i, 0, ['수용', '불수용', '처리중', '취하'][i % 4]),
    '차량번호': car,
    '위반법규': gateTriValue(i, 1, '도로교통법 제${i % 50}조'),
    '범칙금_과태료': gateTriValue(i, 2, '${(i % 9 + 1) * 10000}원'),
    '벌점': gateTriValue(i, 0, '${i % 30}'),
    '처리기관': '서울특별시 강서구${i % 7}',
    '처리기관코드': gateTriValue(i, 1, '${3150000 + i % 7}'),
    '담당자': gateTriValue(i, 2, '담당자$i'),
    '답변일': gateTriValue(
      i,
      0,
      '2026-10-${(1 + i % 28).toString().padLeft(2, '0')}',
    ),
    '발생일자': dup >= 0
        ? '2026-09-0${1 + dup % 9}'
        : '2026-08-${(1 + i % 28).toString().padLeft(2, '0')}',
    '발생시각': dup >= 0
        ? '08:${(dup % 60).toString().padLeft(2, '0')}'
        : '${(i % 24).toString().padLeft(2, '0')}:15',
    '위반장소': dup >= 0 ? '서울 강서구 공항대로 $dup' : '서울 강서구 화곡로 $i',
    '주소정규화': gateTriValue(i, 1, '서울특별시 강서구 화곡로 $i'),
    '행정구역': gateTriValue(i, 2, '서울특별시 강서구'),
    '위도': i % 5 == 0 ? null : 37.5 + i / 100003.0,
    '경도': i % 5 == 0 ? null : 126.8 + i / 99991.0,
    '지오코딩상태': gateTriValue(i, 0, i.isEven ? 'ok' : 'failed'),
    '종결여부': i % 3 == 0 ? 'Y' : 'N',
    '신고내용': body,
    '처리내용': gateTriValue(i, 1, '처리 내용 $i\n「법」 조치'),
    '지도': gateTriValue(i, 2, 'https://example.invalid/map?x=$i'),
    '첨부사진': gateTriValue(i, 0, jsonEncode(['photo_$i.jpg', 'p2_$i.jpg'])),
    '첨부파일': gateTriValue(i, 1, '[]'),
    'category': _cats[i % 5],
    'entry_value': _entries[i % 5],
    'ssnpc_cd': gateTriValue(i, 2, 'SS${i % 40}'),
    'ssnpc_type': gateTriValue(i, 0, 'T${i % 3}'),
    'raw_content': '',
    'synced_at': 1794000000000 + i * 1000,
    '보완횟수': i % 4,
    '보완_미응답': i % 11 == 0 ? 'Y' : 'N',
    '보완_요청자': gateTriValue(i, 1, '요청자$i'),
    '보완_요청일시': gateTriValue(i, 2, '2026-10-01 09:00'),
    '보완_완료일시': gateTriValue(i, 0, '2026-10-02 10:00'),
    '보완_요청_내용': gateTriValue(i, 1, '보완 요청\n내용 $i'),
    '보완_신고자_의견': gateTriValue(i, 2, '의견 $i'),
    '보완_첨부사진': gateTriValue(
      i,
      0,
      jsonEncode([
        '보완 사진 $i\n둘째 줄.jpg',
        'https://example.invalid/${gateLongText(i, i % 37 < 3 ? 12000 : 30)}',
      ]),
    ),
    '보완_첨부파일': gateTriValue(
      i,
      1,
      jsonEncode({
        'name': '보완 파일 $i\r\n한글.pdf',
        'value': gateLongText(i, i % 37 < 3 ? 16000 : 40),
      }),
    ),
    '사진_첫촬영': gateTriValue(i, 0, '2026-08-01T08:00:00'),
    '사진_끝촬영': gateTriValue(i, 1, '2026-08-01T08:00:05'),
    '사진_촬영수': i % 7 == 0 ? null : i % 4,
  };
}

/// Fills every table of [d] (current or v2.6.4 DDL) with synthetic rows.
Future<void> fillGateDb(
  Database d, {
  required bool withDetailRaw,
  required int schemaVersion,
}) async {
  final rnd = Random(7);
  final reportCols = {
    for (final c in await d.rawQuery('PRAGMA table_info("reports")'))
      c['name'] as String,
  };
  await d.transaction((tx) async {
    for (var i = 0; i < 400; i++) {
      final row = checkedGateReportRow(
        gateReportRow(i),
        reportCols,
        schemaVersion: schemaVersion,
      );
      await tx.insert('reports', row);
      final dup = i < 90 ? i ~/ 3 : -1;
      if (dup >= 0 || i % 4 == 0) {
        await tx.insert('report_raw', {
          'ID': row['ID'],
          'raw_content': dup >= 0
              ? '원문 중복 $dup\n  같은   내용\r\n'
              : '원문 $i\n${i % 37 == 0 ? gateLongText(i, 20000) : ''}',
          'raw_type': i.isEven ? 'report_body' : '',
          'saved_at': i % 9 == 0 ? null : 1794000000000 + i,
        });
      }
      if (withDetailRaw && i % 3 == 0) {
        final json = utf8.encode(
          jsonEncode({
            'result': {'n': i, 'text': '상세 원본 $i\n'},
          }),
        );
        final z = ZLibCodec().encode(json);
        await tx.insert('report_detail_raw', {
          'ID': row['ID'],
          'raw_zlib': Uint8List.fromList(z),
          'raw_sha256': sha256.convert(json).toString(),
          'raw_size': json.length,
          'fetched_at': '2026-11-0${1 + i % 9}T00:00:00Z',
          'source': i.isEven ? 'official_app' : 'portal',
        });
      }
      if (i % 10 == 0) {
        await tx.insert('report_override', {
          'ID': row['ID'],
          'column_name': '담당자',
          'value': i % 20 == 0 ? null : '고친 담당자 $i\n',
          'updated_at': 1794100000000 + i,
        });
        await tx.insert('report_override', {
          'ID': row['ID'],
          'column_name': '처리내용',
          'value': '',
          'updated_at': 1794100000001 + i,
        });
      }
      if (i % 8 == 0) {
        await tx.insert('geocode_cache', {
          '주소정규화': '서울특별시 강서구 화곡로 $i',
          '원본주소': gateTriValue(i, 0, '서울 강서구 화곡로 $i'),
          '행정구역': '서울특별시 강서구',
          '위도': i % 16 == 0 ? null : 37.5 + rnd.nextDouble() / 10,
          '경도': i % 16 == 0 ? null : 126.8 + rnd.nextDouble() / 10,
          '상태': i % 16 == 0 ? 'failed' : 'ok',
          'source': 'kakao',
          'error_message': i % 16 == 0 ? '찾지 못함\n(404)' : '',
          'updated_at': 1794200000000 + i,
        });
      }
    }
    for (final e in {
      LocalDbService.kakaoMemberMetaKey: '910001',
      'last_sync_at': '2026-11-12T00:00:00+09:00',
      'gate_note': '줄바꿈\n포함 값',
      'gate_empty': '',
      'map_backfill_state': '{"cursor":42}',
    }.entries) {
      await tx.insert('sync_meta', {
        'key': e.key,
        'value': e.value,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await tx.insert('sync_meta', {'key': 'gate_null', 'value': null});
  });
  // Duplicate projection through the product rebuild, so groups are canonical.
  await DuplicateProjectionService.refreshDuplicateGroups(d);
  final groups = await d.query(
    'duplicate_group',
    orderBy: 'group_id',
    limit: 3,
  );
  for (final g in groups) {
    await d.insert('duplicate_decision', {
      'group_id': g['group_id'],
      'status': 'confirmed_duplicate',
      'representative_mode': 'manual',
      'representative_id': g['representative_id'],
      'apply_globally': 1,
      'note': '사용자 판단\n메모',
      'updated_at': 1794300000000,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }
  await DuplicateProjectionService.refreshDuplicateGroups(d);
}
