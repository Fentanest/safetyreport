import 'package:flutter/foundation.dart' show listEquals, setEquals;
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/models/report_filter.dart';
import 'package:safetyreport/models/report_sort.dart';
import 'package:safetyreport/services/client_report_scan.dart';
import 'package:safetyreport/services/performance_trace.dart';
import 'package:safetyreport/services/report_display_search.dart';
import 'package:safetyreport/services/report_filter_spec.dart';
import 'package:safetyreport/services/report_sort_store.dart';
import 'package:safetyreport/utils/report_display_text.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

// 합성 자료로 실DB 전용 시험(test/real_data/report_display_search_real_test.dart)의
// 요구를 기본 실행에서 지킨다. 실제 신고 내용·번호·개인정보 없음.

String _pad(int i) => i.toString().padLeft(4, '0');

// 따옴표·꺾쇠·개행을 섞은 합성 행. 표시 문구 검색의 최종 집합용.
List<Map<String, Object?>> _displayRows() => [
  {
    'ID': 'SYN-D001',
    '신고번호': 'SYN-1001',
    '신고명': '합성 제목\n\n둘째 줄 "인용"',
    '신고내용': '합성 본문 <메모> 유지\n두 번째 줄',
    '처리내용': '담당자가 "확인" 후 <조치> 완료',
    '별점사유': "만족 '합성' 사유",
    'category': 'traffic',
    '신고일': '2026-03-02',
  },
  {
    'ID': 'SYN-D002',
    '신고번호': 'SYN-1002',
    '신고명': '꺾쇠 <표지> 있는 제목',
    '신고내용': '줄 one\r\n줄 two',
    '처리내용': '엔터티 모양 &quot; 그대로 저장된 값',
    '별점사유': '별점 합성 사유',
    'category': 'traffic',
    '신고일': '2026-03-01',
  },
];

// 200건 경계를 넘는 페이징용 합성 행. 처리내용에 따옴표를 넣어 전건 일치.
List<Map<String, Object?>> _pagingRows(int count) => [
  for (var i = 0; i < count; i++)
    {
      'ID': 'SYN-P${_pad(i)}',
      '신고번호': 'SYN-${_pad(9000 + i)}',
      '신고명': '합성 페이징 제목 $i',
      '신고내용': '합성 페이징 본문 $i',
      '처리내용': i % 5 == 0
          ? '합성 처리 "$i" 확인 완료 — 담당자 \'합성팀\' 메모'
          : '합성 처리 "$i" 확인 완료',
      '별점사유': '합성 사유 $i',
      'category': 'traffic',
      '신고일': '2026-02-${_pad((i % 27) + 1).substring(2)}',
    },
];

ReportFilter _filter(String field, String query) => switch (field) {
  '신고명' => ReportFilter(name: query),
  '신고내용' => ReportFilter(reportContent: query),
  '처리내용' => ReportFilter(processContent: query),
  _ => ReportFilter(ratingCause: query),
};

Future<Database> _openDb(List<Map<String, Object?>> rows) async {
  final db = await databaseFactoryFfi.openDatabase(
    inMemoryDatabasePath,
    options: OpenDatabaseOptions(singleInstance: false),
  );
  addTearDown(db.close);
  await db.execute(
    'CREATE TABLE reports_effective (ID TEXT, 신고번호 TEXT, 신고명 TEXT, '
    '신고내용 TEXT, 처리내용 TEXT, 별점사유 TEXT, category TEXT, 신고일 TEXT)',
  );
  final batch = db.batch();
  for (final row in rows) {
    batch.insert('reports_effective', row);
  }
  await batch.commit(noResult: true);
  return db;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test('합성: 원문·표시 검색 최종 집합이 일치한다', () async {
    final rows = _displayRows();
    const fields = ['신고명', '신고내용', '처리내용', '별점사유'];
    var checkedLines = 0;
    for (final row in rows) {
      final report = Report.fromJson(Map<String, dynamic>.from(row));
      for (final field in fields) {
        final raw = row[field]?.toString() ?? '';
        for (final line in raw.split(RegExp(r'\r\n|\r|\n'))) {
          final shown = reportDisplayText(line);
          if (shown == line || !ReportDisplaySearch.needsDisplayMatch(shown)) {
            continue;
          }
          final search = ReportDisplaySearch(_filter(field, shown));
          expect(search.matchesValues(row), isTrue);
          expect(search.matchesReport(report), isTrue);
          checkedLines++;
        }
        if (field == '신고명') {
          final shown = reportTitlePreview(raw);
          final search = ReportDisplaySearch(_filter(field, shown));
          if (search.isActive) expect(search.matchesValues(row), isTrue);
        }
      }
    }
    expect(checkedLines, greaterThan(0));
  });

  test('합성: TEMP 일치표·200건 페이징·취소·Client 조회가 일치한다', () async {
    final rows = _pagingRows(250);
    final db = await _openDb(rows);
    // 표시 문구에 있던 따옴표 한 글자로 200건 경계를 넘는 결과를 만든다.
    final search = ReportDisplaySearch(
      const ReportFilter(processContent: '"'),
    );
    expect(search.isActive, isTrue);
    final expected = rows.where((row) {
      final raw = row['처리내용']?.toString() ?? '';
      return ReportFilterSpec.matchesText(raw, '"') ||
          ReportFilterSpec.matchesText(reportDisplayText(raw), '"');
    }).toList()
      ..sort((a, b) {
        final number = (b['신고번호'] as String).compareTo(
          a['신고번호'] as String,
        );
        return number != 0
            ? number
            : (b['ID'] as String).compareTo(a['ID'] as String);
      });
    expect(expected.length, greaterThan(200));

    var readRows = 0, maxPage = 0;
    final total = await rebuildDisplaySearchMatches(
      db,
      search,
      sourceTable: 'reports_effective',
      isCancelled: () => false,
      onPage: (n) {
        readRows += n;
        if (n > maxPage) maxPage = n;
      },
    );
    expect(total, expected.length);
    expect(readRows, rows.length);
    expect(maxPage, lessThanOrEqualTo(200));
    // 250건을 읽을 때 첫 페이지는 200건이 차야 한다. 페이지 크기를 바꾸면
    // 결과는 같아도 읽기 단위가 달라지므로 200건 단위 계약으로 고정한다.
    expect(maxPage, 200);
    final matched = await db.rawQuery(
      'SELECT id FROM temp.sr_display_search_match',
    );
    expect(
      setEquals(
        matched.map((r) => r['id']).toSet(),
        expected.map((r) => r['ID']).toSet(),
      ),
      isTrue,
    );
    final columns = await db.rawQuery(
      'PRAGMA temp.table_info(sr_display_search_match)',
    );
    expect(columns.map((r) => r['name']).toList(), ['id']);
    final pagedIds = <Object?>[];
    for (var offset = 0; offset < total; offset += 200) {
      final page = await db.rawQuery(
        'SELECT r.ID FROM reports_effective r '
        'WHERE EXISTS(SELECT 1 FROM temp.sr_display_search_match m WHERE m.id=r.ID) '
        'ORDER BY r.신고번호 DESC,r.ID DESC LIMIT 200 OFFSET ?',
        [offset],
      );
      pagedIds.addAll(page.map((r) => r['ID']));
    }
    expect(listEquals(pagedIds, expected.map((r) => r['ID']).toList()), isTrue);

    // 취소된 뒤 같은 DB에서 새 질의를 처음부터 만든다.
    var cancel = false;
    var cancellationPages = 0;
    await expectLater(
      rebuildDisplaySearchMatches(
        db,
        search,
        sourceTable: 'reports_effective',
        isCancelled: () => cancel,
        onPage: (_) => cancel = ++cancellationPages == 2,
      ),
      throwsA(isA<QueryCancelled>()),
    );
    // 취소 뒤에는 작은따옴표가 들어간 실제 합성 행으로 새 질의를 처음부터
    // 만들고 결과 집합을 값으로 비교한다(원본과 같은 강도).
    final next = ReportDisplaySearch(
      const ReportFilter(processContent: "'합성팀'"),
    );
    expect(next.isActive, isTrue);
    final nextExpected = rows.where((row) {
      final raw = row['처리내용']?.toString() ?? '';
      return ReportFilterSpec.matchesText(raw, "'합성팀'") ||
          ReportFilterSpec.matchesText(reportDisplayText(raw), "'합성팀'");
    }).toList();
    expect(nextExpected.length, greaterThan(0));
    expect(nextExpected.length, lessThan(rows.length));
    final nextCount = await rebuildDisplaySearchMatches(
      db,
      next,
      sourceTable: 'reports_effective',
      isCancelled: () => false,
    );
    expect(nextCount, nextExpected.length);
    expect(nextCount, rows.where(next.matchesValues).length);
    final nextIds = await db.rawQuery(
      'SELECT id FROM temp.sr_display_search_match',
    );
    expect(
      setEquals(
        nextIds.map((r) => r['id']).toSet(),
        nextExpected.map((r) => r['ID']).toSet(),
      ),
      isTrue,
    );

    Future<ReportPage> read(
      String category, {
      int offset = 0,
      int limit = 200,
      bool Function()? isCancelled,
    }) async {
      final page = await db.rawQuery(
        'SELECT * FROM reports_effective WHERE category=? '
        'ORDER BY 신고번호 DESC,ID DESC LIMIT ? OFFSET ?',
        [category, limit, offset],
      );
      final count = await db.rawQuery(
        'SELECT COUNT(*) AS n FROM reports_effective WHERE category=?',
        [category],
      );
      return (
        reports: page
            .map((r) => Report.fromJson(Map<String, dynamic>.from(r)))
            .toList(),
        total: count.single['n'] as int,
      );
    }

    final categories = (await db.rawQuery(
      'SELECT DISTINCT category FROM reports_effective WHERE category IS NOT NULL',
    )).map((r) => r['category'] as String).toList();
    final scan = await scanClientReports(
      read: read,
      categories: categories,
      matches: search.matchesReport,
      isCancelled: () => false,
      offset: 0,
    );
    expect(scan.total, expected.length);
    expect(
      listEquals(
        scan.reports.map((r) => r.id).toList(),
        expected.take(400).map((r) => r['ID']).toList(),
      ),
      isTrue,
    );
    final snapshot = await ClientSortedReports.build(
      read: read,
      categories: categories,
      matches: search.matchesReport,
      isCancelled: () => false,
    );
    try {
      const sort = ReportSort(
        field: ReportSortField.reportDate,
        ascending: true,
      );
      final first = await snapshot.page(sort, 0);
      final expectedSorted = [...expected]
        ..sort((a, b) {
          final date = (a['신고일'] as String).compareTo(b['신고일'] as String);
          if (date != 0) return date;
          final number = (b['신고번호'] as String).compareTo(
            a['신고번호'] as String,
          );
          return number != 0
              ? number
              : (b['ID'] as String).compareTo(a['ID'] as String);
        });
      expect(first.total, expected.length);
      expect(
        listEquals(
          first.reports.map((r) => r.id).toList(),
          expectedSorted.take(200).map((r) => r['ID']).toList(),
        ),
        isTrue,
      );
    } finally {
      await snapshot.close();
    }
  });

  test('합성: 일반 검색어는 표시 일치가 필요 없다', () {
    expect(ReportDisplaySearch.needsDisplayMatch('보도블록 파손'), isFalse);
    const plain = ReportFilter(processContent: '보도블록 파손');
    expect(ReportDisplaySearch(plain).isActive, isFalse);
    expect(ReportDisplaySearch(plain).rawFilter.processContent, '보도블록 파손');
    expect(ReportDisplaySearch(const ReportFilter(name: 'a"b')).isActive, isTrue);
  });

  test('합성: 빈 줄을 유지한 상세 제목으로도 검색된다', () {
    // 목록은 빈 줄을 접지만 상세는 원래 빈 줄을 보여 준다. 어느 화면에서
    // 복사했든 그 화면에 보인 문구 그대로 찾을 수 있어야 한다.
    const raw = '합성 &quot;제목&quot;\n\n둘째 줄';
    final detail = reportDisplayText(raw);
    final preview = reportTitlePreview(raw);
    expect(detail, '합성 "제목"\n\n둘째 줄');
    expect(preview, '합성 "제목"\n둘째 줄');
    expect(ReportDisplaySearch.needsDisplayMatch(detail), isTrue);
    final search = ReportDisplaySearch(ReportFilter(name: detail));
    expect(search.isActive, isTrue);
    // 미리보기 형태나 원문으로는 잡히지 않는 모양이 상세 경로로 잡힌다.
    expect(search.matchesValues({'신고명': raw}), isTrue);
    final report = Report.fromJson({
      'ID': 'SYN-M6',
      '신고번호': 'SYN-9001',
      '신고명': raw,
      'category': 'traffic',
    });
    expect(search.matchesReport(report), isTrue);
  });
}
