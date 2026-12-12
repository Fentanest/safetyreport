part of 'local_db_service.dart';

/// [LocalDbService] 의 신고 조회·필터·목록·내보내기·대시보드 요약.
abstract final class _LocalDbQueries {
  static Future<Database> get db => LocalDbService.db;
  static Future<T> runBackgroundWork<T>(Future<T> Function() body) =>
      LocalDbService.runBackgroundWork(body);
  static const effectiveReportsView = LocalDbService.effectiveReportsView;
  static Future<String> getDbPath() => LocalDbService.getDbPath();
  static bool get closeRequested => LocalDbService.closeRequested;
  static Report _rowToReport(
    Map<String, dynamic> r, {
    bool detailLoaded = true,
  }) => LocalDbService._rowToReport(r, detailLoaded: detailLoaded);
  static Report _rowToReportWithCounts(
    Map<String, dynamic> r, {
    bool detailLoaded = true,
  }) => LocalDbService._rowToReportWithCounts(r, detailLoaded: detailLoaded);
  static Future<List<Map<String, dynamic>>> _projectRows(
    DatabaseExecutor db,
    List<Map<String, dynamic>> rows, {
    required bool useRepresentativeRecords,
  }) => LocalDbService._projectRows(
    db,
    rows,
    useRepresentativeRecords: useRepresentativeRecords,
  );
  static String _stringify(dynamic value) => LocalDbService._stringify(value);
  static void _invalidateProjectRowsCache() =>
      LocalDbService._invalidateProjectRowsCache();
  static Future<String> _readRevision(DatabaseExecutor d) =>
      _LocalDbStatistics._readRevision(d);
  static String _representativeWhere(bool useRepresentativeRecords) =>
      _LocalDbStatistics._representativeWhere(useRepresentativeRecords);
  static String _watchWhere(bool representative) =>
      _LocalDbStatistics._watchWhere(representative);
  static Future<void> _ensureMissingLookup(
    Database connection, {
    DatabaseExecutor? executor,
  }) => _LocalDbStatistics._ensureMissingLookup(
    connection,
    executor: executor,
  );

  /// 번호판·기관·정렬·표시검색 TEMP lookup 캐시를 비운다(연결이 닫히거나 바뀔 때).
  static void clearLookupCaches() {
    _agencyLookupKey = null;
    _dupPlateLookupKey = null;
    _sortLookupKey = null;
    _displaySearchLookupKey = null;
  }

  /// 표시검색·기관 lookup 캐시만 비운다(질의 실패 뒤 부분 TEMP 표를 버릴 때).
  static void clearSearchLookupCaches() {
    _displaySearchLookupKey = null;
    _agencyLookupKey = null;
  }

  /// 대시보드 요약 캐시를 비운다.
  static void clearSummaryCache() => _summaryCache.clear();

  // ── 신고 조회 ─────────────────────────────────────────────────────────────

  /// 리스트 로드용 청크 조회.
  ///
  /// sqflite 는 쿼리 결과 전체를 하나의 연속 DirectByteBuffer 로 직렬화해
  /// MethodChannel 로 넘긴다. 신고가 수천~수만 건 쌓이면 이 단일 버퍼가 커져
  /// `OutOfMemoryError`(ByteBuffer.allocateDirect) 로 죽는다.
  /// ID(PRIMARY KEY) 기준 keyset 페이지네이션으로 나눠 읽어 Dart 리스트에 누적하면
  /// per-query 버퍼가 작게 유지된다. 최종 정렬/집계는 호출부에서 다시 하므로
  /// 여기서는 조회 순서(ID)만 유지해도 결과가 동일하다.
  static const int _kListChunkSize = 1000;

  static Future<List<Map<String, dynamic>>> _queryReportsChunked(
    DatabaseExecutor d, {
    String? where,
    List<dynamic>? whereArgs,
  }) async {
    final all = <Map<String, dynamic>>[];
    String? lastId;
    while (true) {
      final clauses = <String>[];
      final args = <dynamic>[];
      if (where != null && where.trim().isNotEmpty) {
        clauses.add('($where)');
        if (whereArgs != null) args.addAll(whereArgs);
      }
      if (lastId != null) {
        clauses.add('ID > ?');
        args.add(lastId);
      }
      final rows = await d.query(
        effectiveReportsView,
        where: clauses.isEmpty ? null : clauses.join(' AND '),
        whereArgs: args.isEmpty ? null : args,
        orderBy: 'ID',
        limit: _kListChunkSize,
      );
      all.addAll(rows);
      if (rows.length < _kListChunkSize) break;
      final next = rows.last['ID'];
      if (next is! String || next.isEmpty) break;
      lastId = next;
    }
    return all;
  }

  static String? _agencyLookupKey;
  static String? _dupPlateLookupKey;
  static Future<void> _ensureAgencyLookup(
    Database connection, {
    DatabaseExecutor? executor,
  }) async {
    Future<void> prepare(DatabaseExecutor d) async {
      final key =
          '${identityHashCode(connection)}:${await _readRevision(d)}:${identityHashCode(AgencyRegistry.cacheVersion)}';
      if (_agencyLookupKey == key) return;
      await d.execute(
        'CREATE TEMP TABLE IF NOT EXISTS sr_agencies(code TEXT, raw TEXT, display TEXT, stats_key TEXT, PRIMARY KEY(code,raw))',
      );
      await d.delete('sr_agencies');
      final rows = await d.rawQuery(
        "SELECT DISTINCT IFNULL(처리기관코드,'') AS code, IFNULL(처리기관,'') AS raw FROM $effectiveReportsView",
      );
      final batch = d.batch();
      for (final row in rows) {
        batch.insert('sr_agencies', {
          'code': row['code'],
          'raw': row['raw'],
          'display': registryDisplayAgency(row['code'], row['raw'] as String),
          'stats_key': registryKeyedAgency(
            row['code'],
            row['raw'] as String,
          ).key,
        });
      }
      await batch.commit(noResult: true);
      _agencyLookupKey = key;
    }

    try {
      if (executor != null) {
        await prepare(executor);
      } else {
        await connection.transaction(prepare);
      }
    } catch (_) {
      _agencyLookupKey = null;
      rethrow;
    }
  }

  /// Only distinct short metadata; raw_content and report bodies are not read.
  static Future<({List<String> statuses, List<String> laws})>
  getFilterOptions() => runBackgroundWork(() async {
    final d = await db;
    final statuses = await d.rawQuery(
      "SELECT DISTINCT trim(IFNULL(처리상태,'')) AS value FROM $effectiveReportsView",
    );
    final laws = await d.rawQuery(
      "SELECT DISTINCT trim(IFNULL(위반법규,'')) AS value FROM $effectiveReportsView",
    );
    return (
      statuses: statuses.map((r) => r['value'] as String).toList(),
      laws: [
        if (laws.any((r) => readLaws(r['value']).isEmpty)) '',
        ...availableLawValues(laws.map((r) => r['value'])),
      ],
    );
  });

  /// 필터 하나가 어떤 DB lookup 을 필요로 하는지 트랜잭션 밖에서 미리 판정한다.
  /// lookup 이 하나도 없으면 트랜잭션 안에서 `await` 없이 [buildQuery] 로
  /// 동기 완성한다. 완료된 Future 라도 `await` 하면 Dart 가 재개를 microtask 로
  /// 미루므로, FakeAsync 안에서 트랜잭션 락을 잡은 채 microtask 를 기다리는
  /// 교착을 만들지 않기 위해서다.
  static Future<ReportQuery> _resolveFilterQuery(
    Database connection,
    DatabaseExecutor d,
    _FilterQueryPlan plan, {
    bool Function()? isCancelled,
  }) async {
    assert(plan.needsDbLookup);
    final filter = plan.filter;
    var agencyExpression = "trim(IFNULL(처리기관,''))";
    if (plan.needsAgency) {
      await _ensureAgencyLookup(connection, executor: d);
      agencyExpression = "(SELECT display FROM temp.sr_agencies a WHERE a.code = IFNULL(r.처리기관코드,'') AND a.raw = IFNULL(r.처리기관,''))";
    }
    List<String>? lawValues;
    if (plan.needsLaw) {
      // Resolve inside the count/page read transaction. No persistent index,
      // no schema migration, and no filtering after LIMIT.
      final distinct = await d.rawQuery(
        'SELECT DISTINCT CAST(위반법규 AS BLOB) AS value FROM $effectiveReportsView',
      );
      lawValues = distinct
          .map((r) => lawSqlRawValue(r['value']))
          .where(
            (value) => filter.lawExact
                ? matchesLawKeys(value, filter.law)
                : matchesLaws(value, filter.law),
          )
          .toList();
    }
    List<String>? managerValues;
    if (plan.needsManager) {
      final distinct = await d.rawQuery(
        'SELECT DISTINCT CAST(담당자 AS BLOB) AS value FROM $effectiveReportsView',
      );
      managerValues = distinct
          .map((r) => lawSqlRawValue(r['value']))
          .where(
            (value) =>
                ReportFilterSpec.matchesExactText(value, filter.manager),
          )
          .toList();
    }
    final q = ReportQuery(
      plan.displaySearch.rawFilter,
      agencyExpression: agencyExpression,
      lawValues: lawValues,
      managerValues: managerValues,
    );
    if (plan.needsDisplaySearch) {
      await _ensureDisplaySearchLookup(
        connection,
        d,
        plan.displaySearch,
        isCancelled: isCancelled,
      );
      q.clauses.add(
        'EXISTS (SELECT 1 FROM temp.sr_display_search_match m WHERE m.id=r.ID)',
      );
    }
    return q;
  }

  static Future<({List<Report> reports, int total})> getReportPage({
    String category = 'all',
    String scope = '',
    String? metric,
    String? missingAddress,
    String? answerYear,
    ReportFilter filter = const ReportFilter(),
    int page = 0,
    int pageSize = 200,
    bool Function()? isCancelled,
    bool excludeWithdraw = false,
    bool useRepresentativeRecords = false,
    ReportSort sort = ReportSort.defaults,
    bool groupPage = false,
    bool compact = false,
  }) => runBackgroundWork(() async {
    if (page < 0 || pageSize < 1 || pageSize > 200) {
      throw ArgumentError('잘못된 페이지');
    }
    if (isCancelled?.call() == true) throw const QueryCancelled();
    final connection = await db;
    final filterPlan = _FilterQueryPlan(filter);
    return connection
        .transaction((d) async {
          if (isCancelled?.call() == true) throw const QueryCancelled();
          final q = filterPlan.needsDbLookup
              ? await _resolveFilterQuery(
                  connection,
                  d,
                  filterPlan,
                  isCancelled: isCancelled,
                )
              : filterPlan.buildQuery();
          if (answerYear != null && answerYear != 'all') {
            q.clauses.add('r.답변일 LIKE ?');
            q.args.add('$answerYear%');
          }
          if (sort != ReportSort.defaults &&
              sort.field != ReportSortField.duplicateCount) {
            await _ensureReportSortLookup(connection, d);
          }
          if (scope == 'duplicates') {
            return _getDuplicatePage(
              connection,
              d,
              page,
              pageSize,
              excludeWithdraw,
              q,
              compact: compact,
              sort: sort,
              groupPage: groupPage,
            );
          }
          if (metric != null) {
            final condition = switch (metric) {
              final value when value.startsWith('stats:') =>
                ReportPolicy.sqlTableDisposition(value.substring(6)),
              '전체' => '1=1',
              // 대시보드 막대·타일과 같은 규칙(ReportPolicy)
              '보완 요청' => ReportPolicy.sqlStatusIs(
                '처리상태',
                ReportPolicy.supplementStatus,
              ),
              '처리 중' => ReportPolicy.sqlListStatusFilter(
                '처리상태',
                ReportPolicy.processingLabel,
              ),
              '수용' => ReportPolicy.sqlStatusIs('처리상태', '수용'),
              '일부수용' => ReportPolicy.sqlStatusIs('처리상태', '일부수용'),
              '불수용/기타' => ReportPolicy.sqlListStatusFilter('처리상태', '불수용'),
              '취하' => ReportPolicy.sqlStatusIs(
                '처리상태',
                ReportPolicy.withdrawnStatus,
              ),
              'traffic:과태료' => ReportPolicy.sqlHasFine('범칙금_과태료'),
              'traffic:경고/범칙금' => ReportPolicy.sqlHasWarning('범칙금_과태료'),
              'traffic:불수용' => ReportPolicy.sqlListStatusFilter('처리상태', '불수용'),
              'traffic:과태료 미확인' => ReportPolicy.sqlFineUnknown(
                '범칙금_과태료',
                '처리상태',
              ),
              _ => throw ArgumentError('알 수 없는 요약 항목'),
            };
            q.clauses.add(condition);
          }
          q.clauses.add(_representativeWhere(useRepresentativeRecords));
          if (scope == 'watchlist') {
            q.clauses.add(_watchWhere(useRepresentativeRecords));
          }
          if (scope == 'missing') {
            await _ensureMissingLookup(connection, executor: d);
            q.clauses.add(
              'EXISTS (SELECT 1 FROM temp.sr_missing_addresses m WHERE m.ID=r.ID${missingAddress == null ? "" : " AND m.address_key = ?"})',
            );
            if (missingAddress != null) q.args.add(missingAddress);
          }
          if (scope == 'recent') {
            final today = DateTime.now();
            String date(DateTime t) =>
                '${t.year.toString().padLeft(4, '0')}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}';
            q.clauses.add(
              "${ReportPolicy.sqlListStatusFilter('처리상태', '완료')} AND 답변일>=? AND 답변일<=?",
            );
            q.args.addAll([
              date(today.subtract(const Duration(days: 3))),
              '${date(today)} 99',
            ]);
          }
          if (scope == 'rating') {
            q.clauses.add("trim(IFNULL(만족도조사여부,'')) NOT IN ('참여 완료','참여 불가')");
            q.clauses.add(
              ReportPolicy.sqlNotIn(ReportPolicy.sqlNorm('처리상태'), const [
                '취하',
                '답변 대기',
                ...ReportPolicy.processingOrder,
              ]),
            );
          }
          if (category != 'all') {
            q.clauses.add('category = ?');
            q.args.add(category);
          }
          if (excludeWithdraw) {
            q.clauses.add(ReportPolicy.sqlNotWithdrawn('처리상태'));
          }
          final count = await PerformanceTrace.sql(
            'list.sql_count',
            () => d.rawQuery(
              'SELECT COUNT(*) AS n FROM $effectiveReportsView r WHERE ${q.where}',
              q.args,
            ),
          );
          final sortJoin = sort == ReportSort.defaults
              ? ''
              : 'LEFT JOIN temp.sr_report_sort sv ON sv.sort_id=r.ID';
          final order = sort == ReportSort.defaults
              ? (scope == 'recent'
                    ? 'CAST(synced_at AS INTEGER) DESC, 답변일 DESC, 신고번호 DESC, r.ID DESC'
                    : '신고번호 DESC, r.ID DESC')
              : sort.orderBy('sv.${sort.field.column}');
          final rows = await PerformanceTrace.sql(
            'list.sql_page',
            () => d.rawQuery(
              'SELECT ${compact ? _listCardSelect : 'r.*'} FROM $effectiveReportsView r $sortJoin WHERE ${q.where} ORDER BY $order LIMIT ? OFFSET ?',
              [...q.args, pageSize, page * pageSize],
            ),
          );
          return (
            reports: PerformanceTrace.sync(
              'list.report_objects',
              () => rows
                  .map((r) => _rowToReport(r, detailLoaded: !compact))
                  .toList(),
            ),
            total: count.first['n'] as int,
          );
        }, exclusive: false)
        .catchError((Object error, StackTrace stack) {
          // 뒤의 COUNT/정렬 조회가 실패해 TEMP 변경까지 rollback된 경우도
          // 완료 표시를 버린다. 다음 요청은 부분/이전 ID 표를 재사용하지 않는다.
          _displaySearchLookupKey = null;
          Error.throwWithStackTrace(error, stack);
        });
  });

  /// 목록 카드·선택 동작·별점 판정이 쓰는 열. 긴 본문(신고내용·처리내용·보완 내용)과
  /// 첨부·지도 URL, 매핑하지 않는 원문 열은 읽지 않는다. 상세 시트는 열 때 한 건을 다시 읽는다
  /// ([Report.detailLoaded] false → `showReportDetailSheet` 가 [getReport] 로 채운다).
  static const listCardColumns = <String>[
    'ID',
    '신고번호',
    '신고명',
    '신고일',
    '답변일',
    '처리기관',
    '처리기관코드',
    '담당자',
    '처리상태',
    '상태',
    '범칙금_과태료',
    '벌점',
    '차량번호',
    '위반법규',
    '위반장소',
    '발생일자',
    '발생시각',
    '만족도조사여부',
    '종결여부',
    '별점',
    '별점사유',
    'category',
    // fine_estimate(row-estimate, 2026-10-12): 목록 카드의 추정 과태료 판정용(작은 텍스트 열만,
    // 본문·첨부·지도 URL 은 그대로 뺀다). stats_columns·exportReportColumns 와 같은 열.
    'entry_value',
    'ssnpc_cd',
    'ssnpc_type',
    '사진_첫촬영',
    '사진_끝촬영',
    'synced_at',
    '보완횟수',
    '보완_미응답',
    '보완_요청자',
    '보완_요청일시',
    '보완_완료일시',
  ];
  static final String _listCardSelect = listCardColumns
      .map((c) => 'r."$c"')
      .join(', ');

  static String? _sortLookupKey;

  static (int, String, String)? _displaySearchLookupKey;
  static Future<void> _ensureDisplaySearchLookup(
    Database connection,
    DatabaseExecutor d,
    ReportDisplaySearch search, {
    bool Function()? isCancelled,
  }) async {
    bool cancelled() => closeRequested || (isCancelled?.call() ?? false);
    if (cancelled()) throw const QueryCancelled();
    final key = (
      identityHashCode(connection),
      await _readRevision(d),
      search.cacheKey,
    );
    if (_displaySearchLookupKey == key) return;
    // 실패·취소로 트랜잭션이 rollback돼도 예전 ID 표를 새 질의의 결과로
    // 재사용하지 않는다. 완료한 데이터 세대·질의에 대해서만 캐시를 게시한다.
    _displaySearchLookupKey = null;
    await rebuildDisplaySearchMatches(d, search, isCancelled: cancelled);
    if (cancelled()) throw const QueryCancelled();
    _displaySearchLookupKey = key;
  }

  static Future<void> _ensureReportSortLookup(
    Database connection,
    DatabaseExecutor d,
  ) async {
    final key = '${identityHashCode(connection)}:${await _readRevision(d)}';
    if (_sortLookupKey == key) return;
    await createReportSortTable(d, 'sr_report_sort', temporary: true);
    await d.delete('sr_report_sort');
    String? after;
    while (true) {
      final rows = await d.rawQuery(
        'SELECT $_listCardSelect FROM $effectiveReportsView r '
        '${after == null ? '' : 'WHERE r.ID>?'} ORDER BY r.ID LIMIT 1000',
        [?after],
      );
      if (rows.isEmpty) break;
      final batch = d.batch();
      for (final row in rows) {
        batch.insert('sr_report_sort', reportSortValues(row));
      }
      await batch.commit(noResult: true);
      after = rows.last['ID'].toString();
    }
    await indexReportSortTable(d, 'sr_report_sort', temporary: true);
    _sortLookupKey = key;
  }

  static const _dupPlateLookupTable = 'sr_dup_plate_lookup';

  /// `scope: 'duplicates'` 가 쓰는 번호판 그룹 lookup([_getDuplicatePage])을 [d] 위에 TEMP
  /// 테이블로 준비한다. 그룹핑 키는 `normalize_plate(차량번호)`인데,
  /// 그 사용자 정의 SQL 함수는 sqflite(FFI 포함) 연결에 등록할 공개 API가 없다(자세한 설명은
  /// [PlateGroupSql] docstring) — 그래서 함수가 등록된 보조 연결에서 한 번 계산한 뒤, **원문
  /// 차량번호 → 그룹 집계** 매핑만 평범한 TEMP 테이블로 복사해 온다. 이후 [d] 위의 쿼리는 전부
  /// `r.차량번호 = dv.$_colRawPlate`(일반 문자열 비교)로 조인하므로 [q.where] 의 기관 필터
  /// (`temp.sr_agencies`)·페이지네이션과 그대로 같은 트랜잭션에서 돈다.
  ///
  /// `_agencyLookupKey` 와 같은 캐시 규칙(연결 identity + 쓰기 revision + 조건)으로, 같은 조건의
  /// 반복 호출(페이지 넘기기)마다 전체 테이블을 다시 정규화하지 않는다.
  static const _colRawPlate = 'raw_plate';

  static Future<void> _ensureDuplicatePlateLookup(
    Database connection,
    DatabaseExecutor d,
    bool excludeWithdraw,
  ) async {
    final key =
        '${identityHashCode(connection)}:${await _readRevision(d)}:$excludeWithdraw';
    if (_dupPlateLookupKey == key) return;
    await d.execute(
      'CREATE TEMP TABLE IF NOT EXISTS $_dupPlateLookupTable('
      '$_colRawPlate TEXT PRIMARY KEY, plate_key TEXT NOT NULL, '
      'total_count INTEGER NOT NULL, valid_count INTEGER NOT NULL, '
      'max_report_no TEXT)',
    );
    await d.delete(_dupPlateLookupTable);
    final withdraw = excludeWithdraw
        ? "AND ${ReportPolicy.sqlNotWithdrawn('처리상태')}"
        : '';
    final path = await getDbPath();
    final lookup = await PlateGroupSql.selectAsync(path, '''
      WITH dv AS (
        SELECT normalize_plate(차량번호) AS plate_key, COUNT(*) AS total_count,
          SUM(CASE WHEN ${ReportPolicy.sqlNotWithdrawn('처리상태')} THEN 1 ELSE 0 END) AS valid_count,
          MAX(신고번호) AS max_report_no FROM $effectiveReportsView
        WHERE 차량번호 != '' $withdraw GROUP BY plate_key HAVING COUNT(*) >= 2
      )
      SELECT DISTINCT r.차량번호 AS $_colRawPlate, dv.plate_key, dv.total_count,
        dv.valid_count, dv.max_report_no
      FROM $effectiveReportsView r
      JOIN dv ON normalize_plate(r.차량번호) = dv.plate_key
      WHERE r.차량번호 != '' $withdraw
    ''');
    final batch = d.batch();
    for (final row in lookup) {
      batch.insert(_dupPlateLookupTable, {
        _colRawPlate: row[_colRawPlate],
        'plate_key': row['plate_key'],
        'total_count': row['total_count'],
        'valid_count': row['valid_count'],
        'max_report_no': row['max_report_no'],
      });
    }
    await batch.commit(noResult: true);
    _dupPlateLookupKey = key;
  }

  static Future<({List<Report> reports, int total})> _getDuplicatePage(
    Database connection,
    DatabaseExecutor d,
    int page,
    int pageSize,
    bool excludeWithdraw,
    ReportQuery q, {
    ReportSort sort = ReportSort.defaults,
    bool groupPage = false,
    bool compact = false,
  }) async {
    final withdraw = excludeWithdraw
        ? "AND ${ReportPolicy.sqlNotWithdrawn('처리상태')}"
        : '';
    await _ensureDuplicatePlateLookup(connection, d, excludeWithdraw);
    final join =
        'JOIN temp.$_dupPlateLookupTable dv ON r.차량번호 = dv.$_colRawPlate';
    if (groupPage) {
      final sortJoin =
          sort == ReportSort.defaults ||
              sort.field == ReportSortField.duplicateCount
          ? ''
          : 'LEFT JOIN temp.sr_report_sort sv ON sv.sort_id=r.ID';
      final value = sort.field == ReportSortField.duplicateCount
          ? 'dv.total_count'
          : sort == ReportSort.defaults
          ? 'r.신고번호'
          : 'sv.${sort.field.column}';
      final cte =
          'WITH eligible AS (SELECT r.ID,dv.plate_key,dv.max_report_no, '
          'dv.total_count,dv.valid_count,$value AS row_value FROM $effectiveReportsView r '
          '$join $sortJoin WHERE ${q.where} $withdraw), '
          'groups AS (SELECT plate_key,MAX(max_report_no) AS default_no, '
          '${sort.ascending ? 'MIN' : 'MAX'}(row_value) AS sort_value FROM eligible GROUP BY plate_key)';
      final groupOrder = sort.orderBy(
        'sort_value',
        fallback: 'default_no DESC,plate_key ASC',
      );
      final count = await d.rawQuery(
        '$cte SELECT COUNT(*) AS n FROM groups',
        q.args,
      );
      final rows = await d.rawQuery(
        '$cte, picked AS (SELECT * FROM groups ORDER BY $groupOrder LIMIT ? OFFSET ?) '
        'SELECT ${compact ? _listCardSelect : 'r.*'},e.total_count,e.valid_count '
        'FROM picked g JOIN eligible e ON e.plate_key=g.plate_key JOIN $effectiveReportsView r ON r.ID=e.ID '
        'ORDER BY ${sort.orderBy('g.sort_value', fallback: 'g.default_no DESC,g.plate_key ASC')}, '
        '${sort.orderBy('e.row_value')}',
        [...q.args, pageSize, page * pageSize],
      );
      return (
        reports: rows
            .map((r) => _rowToReportWithCounts(r, detailLoaded: !compact))
            .toList(),
        total: count.single['n'] as int,
      );
    }
    final count = await d.rawQuery(
      'SELECT COUNT(*) AS n FROM $effectiveReportsView r $join WHERE ${q.where} $withdraw',
      q.args,
    );
    final rows = await d.rawQuery(
      'SELECT ${compact ? _listCardSelect : 'r.*'}, dv.total_count, dv.valid_count '
      'FROM $effectiveReportsView r $join WHERE ${q.where} $withdraw '
      'ORDER BY dv.max_report_no DESC, dv.plate_key ASC, r.신고번호 DESC, r.ID DESC LIMIT ? OFFSET ?',
      [...q.args, pageSize, page * pageSize],
    );
    return (
      reports: rows
          .map((r) => _rowToReportWithCounts(r, detailLoaded: !compact))
          .toList(),
      total: (count.first['n'] as int?) ?? 0,
    );
  }

  static Future<List<Report>> getReportsByCategory(
    String category, {
    bool excludeWithdraw = false,
    bool useRepresentativeRecords = false,
  }) async {
    final d = await db;
    var where = 'category = ?';
    final args = <dynamic>[category];
    if (excludeWithdraw) {
      where += ' AND ${ReportPolicy.sqlNotWithdrawn('처리상태')}';
    }
    final rows = await _queryReportsChunked(d, where: where, whereArgs: args);
    final projected = await _projectRows(
      d,
      rows,
      useRepresentativeRecords: useRepresentativeRecords,
    );
    projected.sort(
      (left, right) =>
          _stringify(right['신고번호']).compareTo(_stringify(left['신고번호'])),
    );
    return projected.map((r) => _rowToReport(r)).toList();
  }

  static Future<List<Report>> getAllReports({
    bool excludeWithdraw = false,
    bool useRepresentativeRecords = false,
  }) async {
    final d = await db;
    final rows = await _queryReportsChunked(
      d,
      where: excludeWithdraw ? ReportPolicy.sqlNotWithdrawn('처리상태') : null,
    );
    final projected = await _projectRows(
      d,
      rows,
      useRepresentativeRecords: useRepresentativeRecords,
    );
    projected.sort(
      (left, right) =>
          _stringify(right['신고번호']).compareTo(_stringify(left['신고번호'])),
    );
    return projected.map((r) => _rowToReport(r)).toList();
  }

  /// 엑셀 내보내기가 시트에 쓰는 값을 만드는 데 필요한 열. 처리기관코드는 기관 표시명 해석에 쓴다.
  @visibleForTesting
  static const exportReportColumns = <String>[
    'ID',
    '상태',
    '신고번호',
    '신고명',
    '신고일',
    '처리상태',
    '차량번호',
    '위반법규',
    '범칙금_과태료',
    '벌점',
    '처리기관',
    '처리기관코드',
    '담당자',
    '답변일',
    '발생일자',
    '발생시각',
    '위반장소',
    '종결여부',
    '신고내용',
    '처리내용',
    '지도',
    '첨부사진',
    '첨부파일',
    '보완_첨부사진',
    '보완_첨부파일',
    '만족도조사여부',
    '별점',
    '별점사유',
    // fine_estimate(row-estimate, 2026-10-12): 엑셀/CSV의 "추정 금액"·"추정 근거" 열 계산용
    // (listCardColumns·_statsColumns 와 같은 열). 시트에 그대로 쓰지 않는다 — excelExportRowValues 가 소비.
    'category',
    'entry_value',
    'ssnpc_cd',
    'ssnpc_type',
    '사진_첫촬영',
    '사진_끝촬영',
  ];

  static String _exportWhere(bool excludeWithdraw) => excludeWithdraw
      ? 'category = ? AND ${ReportPolicy.sqlNotWithdrawn('처리상태')}'
      : 'category = ?';

  /// 엑셀 내보내기 진행률의 분모. [readReportsForExport] 와 같은 조건이다.
  static Future<int> countReportsForExport(
    String category, {
    bool excludeWithdraw = false,
  }) => runBackgroundWork(() async {
    final d = await db;
    final rows = await d.rawQuery(
      'SELECT COUNT(*) AS n FROM $effectiveReportsView WHERE ${_exportWhere(excludeWithdraw)}',
      [category],
    );
    return (rows.first['n'] as int?) ?? 0;
  });

  /// 엑셀 내보내기 전용 페이지 읽기.
  ///
  /// [getReportsByCategory] 와 같은 조건·같은 순서(ID 오름차순 keyset, [_kListChunkSize] 행)로 읽되,
  /// [exportReportColumns] 만 읽고 페이지마다 같은 변환([_rowToReport])을 거친 [Report] 를 [onPage] 로 넘긴다.
  /// 전체 목록을 만들지 않는다. 신고번호 정렬은 호출자가 모든 페이지를 받은 뒤 같은 비교로 한다.
  /// 내보내기는 대표건 투영을 쓰지 않는다(useRepresentativeRecords=false 이면 [_projectRows] 는 행을 그대로 돌려준다).
  /// 페이지 경계에서 [isCancelled] 또는 연결 닫기 요청이면 [QueryCancelled] 로 멈춘다.
  static Future<void> readReportsForExport(
    String category, {
    bool excludeWithdraw = false,
    required FutureOr<void> Function(List<Report> page) onPage,
    bool Function()? isCancelled,
  }) => runBackgroundWork(() async {
    final d = await db;
    final available = (await tableColumnNames(
      d,
      effectiveReportsView,
    )).toSet();
    // 예전 DB 에 없는 열은 SELECT * 에서처럼 NULL(→ 같은 기본값)로 둔다.
    final columns = [
      for (final c in exportReportColumns)
        if (available.contains(c)) '"$c"',
    ].join(', ');
    String? lastId;
    while (true) {
      if (isCancelled?.call() == true || closeRequested) {
        throw const QueryCancelled();
      }
      final rows = await d.rawQuery(
        'SELECT $columns FROM $effectiveReportsView '
        'WHERE (${_exportWhere(excludeWithdraw)})${lastId == null ? '' : ' AND ID > ?'} '
        'ORDER BY ID LIMIT ?',
        [category, ?lastId, _kListChunkSize],
      );
      if (isCancelled?.call() == true || closeRequested) {
        throw const QueryCancelled();
      }
      await onPage(rows.map(_rowToReport).toList(growable: false));
      if (rows.length < _kListChunkSize) break;
      final next = rows.last['ID'];
      if (next is! String || next.isEmpty) break;
      lastId = next;
    }
  });

  /// 동기화 엔진이 다시 받을 신고를 고를 때 쓰는 사이트 원본 상태(수정값 제외, 필요한 열만).
  static Future<
    Map<String, ({String status, String finished, String supplementOpen})>
  >
  getSyncStates() async {
    final d = await db;
    final rows = await d.query(
      'reports',
      columns: ['ID', '처리상태', '종결여부', '보완_미응답'],
    );
    return {
      for (final r in rows)
        r['ID'] as String: (
          status: _stringify(r['처리상태']),
          finished: _stringify(r['종결여부']),
          supplementOpen: _stringify(r['보완_미응답']),
        ),
    };
  }

  static Future<Report?> getReport(String cNo) async {
    final d = await db;
    final rows = await d.query(
      effectiveReportsView,
      where: 'ID = ?',
      whereArgs: [cNo],
    );
    return rows.isEmpty ? null : _rowToReport(rows.first);
  }

  /// 신고번호(STTEMNT_NO, SPP-...)로 DB 조회. 단건 자동 sync 용.
  static Future<Report?> getReportByNumber(String reportNumber) async {
    final d = await db;
    final rows = await d.query(
      effectiveReportsView,
      where: '신고번호 = ?',
      whereArgs: [reportNumber],
      limit: 1,
    );
    return rows.isEmpty ? null : _rowToReport(rows.first);
  }

  static Future<bool> updateReportRatingByNumber(
    String reportNumber, {
    required String pollStatus,
    int? rating,
    String? ratingCause,
  }) async {
    final d = await db;
    final current = await d.query(
      'reports',
      columns: ['별점', '별점사유', '만족도조사여부'],
      where: '신고번호 = ?',
      whereArgs: [reportNumber],
    );
    if (current.isEmpty) return false;
    final row = current.first;
    final changed =
        (row['만족도조사여부']?.toString() ?? '') != pollStatus ||
        (rating != null && row['별점'] != rating) ||
        (ratingCause != null && (row['별점사유']?.toString() ?? '') != ratingCause);
    if (!changed) return false;
    final values = <String, Object?>{'만족도조사여부': pollStatus};
    if (rating != null) values['별점'] = rating;
    if (ratingCause != null) values['별점사유'] = ratingCause;
    await d.update(
      'reports',
      values,
      where: '신고번호 = ?',
      whereArgs: [reportNumber],
    );
    _invalidateProjectRowsCache(); // 별점은 대표건 선정에 쓰인다.
    return true;
  }

  static Future<int> getTotalCount() async {
    final d = await db;
    final r = await d.rawQuery('SELECT COUNT(*) as cnt FROM reports');
    return (r.first['cnt'] as int?) ?? 0;
  }

  // ── 동기화 메타 ───────────────────────────────────────────────────────────

  static Future<void> setMeta(String key, String value) async {
    final d = await db;
    await d.insert('sync_meta', {
      'key': key,
      'value': value,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static Future<String?> getMeta(String key) async {
    final d = await db;
    final rows = await d.query('sync_meta', where: 'key = ?', whereArgs: [key]);
    return rows.isEmpty ? null : rows.first['value'] as String?;
  }

  /// DB 최적화 보류 요청 등 1회성 표시를 지운다(시작 성공 뒤에만 지움 — 유실 금지).
  static Future<void> deleteMeta(String key) async {
    final d = await db;
    await d.delete('sync_meta', where: 'key = ?', whereArgs: [key]);
  }

  // ── 대시보드 요약 ─────────────────────────────────────────────────────────

  static final _summaryCache = <String, DashboardStats>{};

  static Future<DashboardStats> computeSummary({
    bool excludeWithdraw = false,
    bool useRepresentativeRecords = false,
    bool Function()? isCancelled,
  }) => runBackgroundWork(() async {
    if (isCancelled?.call() == true) throw const QueryCancelled();
    final connection = await db;
    if (isCancelled?.call() == true) throw const QueryCancelled();
    final revision = await _readRevision(connection);
    final now = DateTime.now();
    final key =
        '${identityHashCode(connection)}:$revision:${identityHashCode(AgencyRegistry.cacheVersion)}:$excludeWithdraw:$useRepresentativeRecords:${now.year}-${now.month}-${now.day}';
    if (_summaryCache[key] != null) return _summaryCache[key]!;
    final result = await connection.transaction((d) async {
      if (isCancelled?.call() == true) throw const QueryCancelled();
      final representative = _representativeWhere(useRepresentativeRecords);
      final timer = Stopwatch()..start();
      // 하위 질의가 처리상태·범칙금_과태료·category 를 ReportPolicy.sqlNorm 으로 한 번 정규화한다
      // (contracts/report-policy-vectors.json 의 규칙).
      const traffic = "category = 'traffic'";
      final fields = <String, String>{
        'accept': "처리상태 = '수용'",
        'partial': "처리상태 = '일부수용'",
        'reject': ReportPolicy.sqlIn('처리상태', ReportPolicy.rejectOrder),
        'supplement': "처리상태 = '${ReportPolicy.supplementStatus}'",
        'processing': ReportPolicy.sqlIn('처리상태', ReportPolicy.processingOrder),
        'completed': ReportPolicy.sqlIn('처리상태', ReportPolicy.completedOrder),
        'withdraw': "처리상태 = '${ReportPolicy.withdrawnStatus}'",
        'fine': '$traffic AND ${ReportPolicy.sqlHasFine('범칙금_과태료')}',
        'penalty': '$traffic AND ${ReportPolicy.sqlHasWarning('범칙금_과태료')}',
        'traffic_reject':
            '$traffic AND ${ReportPolicy.sqlIn('처리상태', ReportPolicy.rejectOrder)}',
        'unconfirmed':
            "$traffic AND 범칙금_과태료 = '${ReportPolicy.fineUnknownText}' AND ${ReportPolicy.sqlNotIn('처리상태', ReportPolicy.rejectOrder)}",
      };
      final sums = fields.entries
          .map((e) => 'COUNT(CASE WHEN ${e.value} THEN 1 END) AS ${e.key}')
          .join(',');
      final counts = await PerformanceTrace.sql(
        'summary.sql_counts',
        () => d.rawQuery(
          'SELECT COUNT(*) AS total, $sums FROM ('
          'SELECT r.ID, ${ReportPolicy.sqlNorm('r.category')} AS category, '
          '${ReportPolicy.sqlNorm('COALESCE(s.value,r.처리상태)')} AS 처리상태, '
          '${ReportPolicy.sqlNorm('COALESCE(f.value,r.범칙금_과태료)')} AS 범칙금_과태료 FROM reports r '
          "LEFT JOIN report_override s ON s.ID=r.ID AND s.column_name='처리상태' "
          "LEFT JOIN report_override f ON f.ID=r.ID AND f.column_name='범칙금_과태료') r "
          'WHERE $representative',
        ),
      );
      int n(String field) => counts.first[field] as int;
      final today = DateTime.now();
      String date(DateTime t) =>
          '${t.year.toString().padLeft(4, '0')}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}';
      final lower = date(today.subtract(const Duration(days: 3))),
          upper = '${date(today)} 99';
      final recent = await PerformanceTrace.sql(
        'summary.sql_recent',
        () => d.rawQuery(
          "SELECT r.* FROM $effectiveReportsView r WHERE $representative AND "
          "r.ID IN (SELECT ID FROM reports WHERE 답변일 >= ? AND 답변일 <= ? UNION SELECT ID FROM report_override WHERE column_name='답변일' AND value >= ? AND value <= ?) AND "
          "${ReportPolicy.sqlListStatusFilter('처리상태', '완료')} AND 답변일 >= ? AND 답변일 <= ? "
          'ORDER BY CAST(synced_at AS INTEGER) DESC, 답변일 DESC, 신고번호 DESC LIMIT 200',
          [lower, upper, lower, upper, lower, upper],
        ),
      );
      // The watch flag of ANY confirmed member applies to its representative.
      final watch = _watchWhere(useRepresentativeRecords);
      final watchWhere =
          '$representative AND $watch${excludeWithdraw ? " AND ${ReportPolicy.sqlNotWithdrawn('COALESCE(s.value,r.처리상태)')}" : ''}';
      final watchCount = await PerformanceTrace.sql(
        'summary.sql_watch_count',
        () => d.rawQuery(
          'SELECT COUNT(*) AS n FROM reports r INDEXED BY sr_summary_cover '
          "LEFT JOIN report_override s ON s.ID=r.ID AND s.column_name='처리상태' "
          'WHERE $representative AND $watch'
          '${excludeWithdraw ? " AND ${ReportPolicy.sqlNotWithdrawn('COALESCE(s.value,r.처리상태)')}" : ""}',
        ),
      );
      final watched = await PerformanceTrace.sql(
        'summary.sql_watchlist',
        () => d.rawQuery(
          'SELECT r.* FROM $effectiveReportsView r WHERE r.ID IN '
          '(SELECT r.ID FROM reports r INDEXED BY sr_summary_cover '
          "LEFT JOIN report_override s ON s.ID=r.ID AND s.column_name='처리상태' "
          'WHERE $watchWhere ORDER BY 신고번호 DESC LIMIT 200) '
          'ORDER BY 신고번호 DESC',
        ),
      );
      final recentReports = PerformanceTrace.sync(
        'summary.report_objects',
        () => recent.map(_rowToReport).toList(),
      );
      final watchReports = PerformanceTrace.sync(
        'summary.watch_objects',
        () => watched.map(_rowToReport).toList(),
      );
      PerformanceTrace.record('summary.total', timer);
      return DashboardStats(
        lastCrawlTime:
            (await d.query(
                  'sync_meta',
                  columns: ['value'],
                  where: 'key=?',
                  whereArgs: ['last_sync'],
                )).firstOrNull?['value']
                as String? ??
            '',
        total: n('total'),
        acceptCount: n('accept'),
        partialCount: n('partial'),
        rejectCount: n('reject'),
        supplementCount: n('supplement'),
        processingCount: n('processing'),
        completedCount: n('completed'),
        withdrawCount: n('withdraw'),
        withdrawRawCount: n('withdraw'),
        withdrawGraphCount: excludeWithdraw ? 0 : n('withdraw'),
        tFineCount: n('fine'),
        tPenaltyCount: n('penalty'),
        tRejectCount: n('traffic_reject'),
        tUnconfirmedCount: n('unconfirmed'),
        recentAnswers: recentReports,
        watchlist: watchReports,
        watchlistTotal: watchCount.first['n'] as int,
        excludeWithdraw: excludeWithdraw,
      );
    }, exclusive: false);
    if (await _readRevision(connection) == revision) {
      if (_summaryCache.length >= 4) _summaryCache.clear();
      _summaryCache[key] = result;
    }
    return result;
  });
}

/// [LocalDbService] 트랜잭션 안에서 DB lookup 없이 완성할 수 있는지 미리 판정한다.
/// 생성은 트랜잭션 밖(동기)에서 하고, `needsDbLookup` 이 거짓이면 트랜잭션 안에서
/// `await` 없이 [buildQuery] 로 즉시 질의를 만든다.
class _FilterQueryPlan {
  _FilterQueryPlan(this.filter) : displaySearch = ReportDisplaySearch(filter);

  final ReportFilter filter;
  final ReportDisplaySearch displaySearch;

  bool get needsAgency =>
      filter.agencyKey.isNotEmpty ||
      filter.agency.isNotEmpty ||
      filter.onlyPolice ||
      filter.excludePolice;
  bool get needsLaw => filter.law.isNotEmpty;
  bool get needsManager => filter.managerExact;
  bool get needsDisplaySearch => displaySearch.isActive;
  bool get needsDbLookup =>
      needsAgency || needsLaw || needsManager || needsDisplaySearch;

  ReportQuery buildQuery({
    String agencyExpression = "trim(IFNULL(처리기관,''))",
  }) {
    assert(!needsDbLookup);
    return ReportQuery(
      displaySearch.rawFilter,
      agencyExpression: agencyExpression,
    );
  }
}
