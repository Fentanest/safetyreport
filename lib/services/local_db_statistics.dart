part of 'local_db_service.dart';

/// [LocalDbService] 의 통계 집계·지도 좌표·분류 집계.
abstract final class _LocalDbStatistics {
  static Future<Database> get db => LocalDbService.db;
  static Future<T> runBackgroundWork<T>(Future<T> Function() body) =>
      LocalDbService.runBackgroundWork(body);
  static const effectiveReportsView = LocalDbService.effectiveReportsView;
  static bool get closeRequested => LocalDbService.closeRequested;
  static String _stringify(dynamic value) => LocalDbService._stringify(value);
  static Future<ReportQuery> _resolveFilterQuery(
    Database connection,
    DatabaseExecutor d,
    _FilterQueryPlan plan, {
    bool Function()? isCancelled,
  }) => _LocalDbQueries._resolveFilterQuery(
    connection,
    d,
    plan,
    isCancelled: isCancelled,
  );

  /// 통계·지도 캐시를 비운다. [includeMissingLookup] 이면 주소 누락 lookup 캐시도 함께.
  static void clearCaches({bool includeMissingLookup = false}) {
    _statsCache.clear();
    _mapCache.clear();
    _mapMetaCache.clear();
    _mapEffectiveKeys.clear();
    if (includeMissingLookup) _missingLookupKey = null;
  }

  // ── 통계 집계 ─────────────────────────────────────────────────────────────

  static Future<Map<String, dynamic>> computeStats({
    String? year,
    String? law,
    bool excludeWithdraw = false,
    bool useRepresentativeRecords = false,
  }) async =>
      (await computeStatsBundle(
            year: year,
            law: law,
            excludeWithdraw: excludeWithdraw,
            useRepresentativeRecords: useRepresentativeRecords,
          ))['stats']
          as Map<String, dynamic>;

  static Future<Map<String, dynamic>> computeStatsOverview({
    String? year,
    String? law,
    bool excludeWithdraw = false,
    bool useRepresentativeRecords = false,
  }) async =>
      (await computeStatsBundle(
            year: year,
            law: law,
            excludeWithdraw: excludeWithdraw,
            useRepresentativeRecords: useRepresentativeRecords,
          ))['overview']
          as Map<String, dynamic>;

  // sqflite cannot interrupt a running CTAS. Serialize acquisition in Dart so
  // rapidly abandoned screens never enqueue another large native query each.
  static Future<void> _statsReadTail = Future<void>.value();

  static Future<T> _serializeStatsRead<T>(
    Future<T> Function() work,
    bool Function()? isCancelled,
  ) async {
    final predecessor = _statsReadTail;
    final released = Completer<void>();
    _statsReadTail = released.future;
    try {
      await predecessor;
      if (isCancelled?.call() == true || closeRequested) {
        throw const QueryCancelled();
      }
      return await work();
    } finally {
      released.complete();
    }
  }

  static int _statsQuerySerial = 0;
  static final _statsCache = <String, Map<String, dynamic>>{};

  /// Projection is evaluated in SQL, before grouping, with the same confirmed
  /// member selection as projectReportRows. No raw-content fingerprinting here.
  static String _representativeWhere(bool useRepresentativeRecords) =>
      !useRepresentativeRecords
      ? '1=1'
      : """
        r.ID NOT IN (
          SELECT m.report_id FROM duplicate_member m JOIN duplicate_group g USING (group_id)
          WHERE m.report_id IS NOT NULL AND g.status = 'confirmed_duplicate'
            AND IFNULL(m.is_representative, 0) != 1
        )
      """;

  static String _watchWhere(bool representative) => !representative
      ? "r.감시목록 = 'Y'"
      : """
    r.ID IN (
      SELECT ID FROM reports WHERE 감시목록 = 'Y'
      UNION
      SELECT me.report_id FROM duplicate_member me JOIN duplicate_group g USING(group_id)
      JOIN duplicate_member other USING(group_id) JOIN reports watched ON watched.ID = other.report_id
      WHERE g.status = 'confirmed_duplicate' AND watched.감시목록 = 'Y'
    )
  """;

  static const _statsColumns = [
    'category',
    '처리상태',
    '범칙금_과태료',
    '처리기관',
    '처리기관코드',
    '담당자',
    '별점',
    '신고일',
    '답변일',
    '신고명',
    '위반법규',
    'entry_value',
    '차량번호',
    '발생시각',
    '사진_첫촬영',
    '사진_끝촬영',
    // fine_estimate.classify 가 SSNPC 코드로 세부 규칙(예: EP-03 소방차
    // 전용구역)을 가른다. 이 열이 없으면 추정기가 코드를 못 봐 일반 주정차로 떨어지고, 코드만
    // 다른 신고가 같은 그룹으로 합쳐질 수도 있다 — GROUP BY 도 이 목록을 그대로 쓴다.
    'ssnpc_cd',
    'ssnpc_type',
  ];

  /// 화면 "자료 변경" 판정용 쓰기 표시: 연결 identity + TEMP 쓰기 revision + `PRAGMA data_version`.
  /// 읽기 캐시 키와 같은 재료다. 같으면 마지막으로 본 뒤 이 DB 에 쓰기가 없었다는 뜻이다.
  static Future<String> readDataStamp() async {
    final d = await db;
    return '${identityHashCode(d)}:${await _readRevision(d)}';
  }

  static Future<String> _readRevision(DatabaseExecutor d) async {
    final v = await d.rawQuery('PRAGMA data_version');
    final c = await d.rawQuery('SELECT value AS n FROM temp.sr_read_revision');
    return '${v.first.values.first}:${c.first['n']}';
  }

  /// One native GROUP BY, one bounded stream, one result for both statistics views.
  /// TEMP data never changes the exchange schema and is dropped even on cancel.
  static Future<Map<String, dynamic>> computeStatsBundle({
    String? year,
    String? law,
    bool excludeWithdraw = false,
    bool useRepresentativeRecords = false,
    bool Function()? isCancelled,
  }) => _serializeStatsRead(
    () => runBackgroundWork(() async {
      final d = await db;
      final revision = await _readRevision(d);
      final key =
          '${identityHashCode(d)}:$revision:${identityHashCode(AgencyRegistry.cacheVersion)}:$year:$law:$excludeWithdraw:$useRepresentativeRecords';
      if (isCancelled?.call() == true) throw const QueryCancelled();
      final cached = _statsCache[key];
      if (cached != null) return cached;
      void checkCancel() {
        if (isCancelled?.call() == true) throw const QueryCancelled();
      }

      checkCancel();
      final table = 'sr_stats_${++_statsQuerySerial}';
      final args = <Object?>[];
      final clauses = [_representativeWhere(useRepresentativeRecords)];
      if (year != null) {
        clauses.add('답변일 LIKE ?');
        args.add('$year%');
      }
      if (excludeWithdraw) clauses.add(ReportPolicy.sqlNotWithdrawn('처리상태'));
      final columns = _statsColumns.map((c) => '"$c"').join(',');
      final cats = {
        for (final c in ['all', ...report_category.categories])
          c: _StatsCategoryAccumulator(),
      };
      final overview = {
        for (final c in ['all', ...report_category.categories])
          c: _OverviewAccumulator(),
      };
      final timer = Stopwatch()..start();
      try {
        // CTAS captures a consistent snapshot on the native SQLite worker. CPU and
        // the full result remain outside the UI isolate; only <=1000 groups cross.
        await d.execute(
          'CREATE TEMP TABLE $table AS SELECT $columns, COUNT(*) AS _weight '
          'FROM $effectiveReportsView r WHERE ${clauses.join(' AND ')} GROUP BY $columns',
          args,
        );
        PerformanceTrace.record('stats.sql_group', timer);
        var last = 0;
        while (true) {
          checkCancel();
          final rows = await PerformanceTrace.sql(
            'stats.sql_page',
            () => d.rawQuery(
              'SELECT rowid AS _cursor, * FROM $table WHERE rowid > ? ORDER BY rowid LIMIT 1000',
              [last],
            ),
          );
          if (rows.isEmpty) break;
          PerformanceTrace.sync('stats.registry_and_tables', () {
            for (final row in rows) {
              final cat = cats[row['category']];
              if (cat == null) continue;
              cat.addLaw(row);
              cats['all']!.addLaw(row);
              final rowLaw = row['위반법규']?.toString() ?? '';
              // 통계 법규 선택 = 저장 키 소속 판정(법규 막대 건수와 같은 함수).
              if (law != null && !matchesLawKeys(rowLaw, law)) {
                continue;
              }
              cat.add(row);
              cats['all']!.add(row);
            }
          });
          PerformanceTrace.sync('stats.chart_data', () {
            final selected = rows
                .where((r) {
                  final value = r['위반법규']?.toString() ?? '';
                  return law == null || matchesLawKeys(value, law);
                })
                .toList(growable: false);
            overview['all']!.add(selected);
            for (final c in report_category.categories) {
              overview[c]!.add(
                selected
                    .where((r) => r['category'] == c)
                    .toList(growable: false),
              );
            }
          });
          last = rows.last['_cursor'] as int;
          await Future<void>.delayed(Duration.zero);
        }
        checkCancel();
        final years = await d.rawQuery(
          'SELECT DISTINCT substr(답변일,1,4) AS y FROM $effectiveReportsView ORDER BY y DESC',
        );
        final result = <String, dynamic>{
          'stats': {
            for (final c in cats.keys) c: cats[c]!.toJson(),
            'available_years': years
                .map((r) => r['y'])
                .whereType<String>()
                .where((y) => RegExp(r'^\d{4}$').hasMatch(y))
                .toList(),
          },
          'overview': {
            for (final c in overview.keys) c: overview[c]!.toJson(),
            'year_basis': '답변일',
            'exclude_withdraw': excludeWithdraw,
          },
        };
        if (await _readRevision(d) == revision) {
          if (_statsCache.length >= 4) _statsCache.clear();
          _statsCache[key] = result;
        }
        return result;
      } finally {
        await d.execute('DROP TABLE IF EXISTS temp.$table');
        PerformanceTrace.record('stats.total', timer);
        // TEMP writes contribute to total_changes. Cache only a completed result
        // below, never a row list, and never while a dataset has changed.
      }
    }),
    isCancelled,
  );

  static const _overviewCompletedStatuses = ReportPolicy.completedStatuses;
  static const _overviewProcessingStatuses = ReportPolicy.processingStatuses;

  static DateTime? _parseOverviewDate(Object? value) {
    final text = (value?.toString() ?? '').trim();
    if (text.length < 10) return null;
    final m = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$')
        .firstMatch(text.substring(0, 10));
    if (m == null) return null;
    final y = int.parse(m.group(1)!);
    final mo = int.parse(m.group(2)!);
    final da = int.parse(m.group(3)!);
    final date = DateTime.utc(y, mo, da);
    // 2026-02-30 같은 값은 DateTime 이 넘겨 버리므로 거꾸로 확인한다.
    if (date.year != y || date.month != mo || date.day != da) return null;
    return date;
  }

  static String _monthKey(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}';

  /// 평균 처리일은 기관 평균을 합치지 않고
  /// 완료 상태이면서 두 날짜가 모두 유효하고 차이 >= 0 인 신고만으로 직접 계산하며 표본 수를 함께 돌려준다.
  static Map<String, dynamic> summarizeOverviewRows(
    List<Map<String, dynamic>> rows, {
    bool includeInternal = false,
  }) {
    var completed = 0, accept = 0, partial = 0, reject = 0;
    var supplement = 0, processing = 0, withdraw = 0;
    var reversed = 0, undated = 0, daySum = 0, dayCount = 0;
    final reportedByMonth = <String, int>{};
    final answeredByMonth = <String, int>{};

    for (final r in rows) {
      final weight = (r['_weight'] as int?) ?? 1;
      final status = ReportPolicy.norm(r['처리상태']);
      if (_overviewCompletedStatuses.contains(status)) completed += weight;
      if (status == '수용') accept += weight;
      if (status == '일부수용') partial += weight;
      if (ReportPolicy.rejectStatuses.contains(status)) reject += weight;
      if (status == ReportPolicy.supplementStatus) supplement += weight;
      if (_overviewProcessingStatuses.contains(status)) processing += weight;
      if (status == ReportPolicy.withdrawnStatus) withdraw += weight;

      final reported = _parseOverviewDate(r['신고일']);
      final answered = _parseOverviewDate(r['답변일']);
      if (reported == null) {
        undated += weight;
      } else {
        final key = _monthKey(reported);
        reportedByMonth[key] = (reportedByMonth[key] ?? 0) + weight;
      }
      if (answered != null) {
        final key = _monthKey(answered);
        answeredByMonth[key] = (answeredByMonth[key] ?? 0) + weight;
      }
      // 평균 처리기간은 완료 신고만(기관표와 같은 기준).
      if (_overviewCompletedStatuses.contains(status) &&
          reported != null &&
          answered != null) {
        final days = answered.difference(reported).inDays;
        if (days < 0) {
          reversed += weight;
        } else {
          daySum += days * weight;
          dayCount += weight;
        }
      }
    }

    List<Map<String, dynamic>> series(Map<String, int> source) {
      final keys = source.keys.toList()..sort();
      return [
        for (final k in keys) {'month': k, 'count': source[k]},
      ];
    }

    // 통계 개요 추가 필드(contracts/stats-overview-vectors.json 의 정의).
    // 답변월 기준 과태료 건수: 월별 처리 추이 보조 계열(같은 답변일 기준).
    final answeredFineByMonth = <String, int>{};
    for (final r in rows) {
      final weight = (r['_weight'] as int?) ?? 1;
      final answered = _parseOverviewDate(r['답변일']);
      final fine = r['범칙금_과태료']?.toString() ?? '';
      if (answered != null && fine.contains('과태료')) {
        final key = _monthKey(answered);
        answeredFineByMonth[key] = (answeredFineByMonth[key] ?? 0) + weight;
      }
    }

    return {
      'total': rows.fold<int>(
        0,
        (sum, r) => sum + ((r['_weight'] as int?) ?? 1),
      ),
      if (includeInternal) '_day_sum': daySum,
      'completed': completed,
      'accept': accept,
      'partial': partial,
      'reject': reject,
      'supplement': supplement,
      'processing': processing,
      'withdraw': withdraw,
      'avg_days': dayCount == 0
          ? null
          : double.parse((daySum / dayCount).toStringAsFixed(1)),
      'avg_days_count': dayCount,
      'reversed_date_count': reversed,
      'undated_report_count': undated,
      'monthly_reported': series(reportedByMonth),
      'monthly_answered': series(answeredByMonth),
      'monthly_answered_fine': series(answeredFineByMonth),
      ..._overviewExtras(rows),
    };
  }

  /// 카테고리 전체(기관 유무와 무관) 처분 분류·확정/추정 과태료·위반 유형. 처분·금액은 기관표 행([_AgencyAgg])과 같은 계산을 쓴다.
  static Map<String, dynamic> _overviewExtras(List<Map<String, dynamic>> rows) {
    final agg = _AgencyAgg('', '');
    var decided = 0;
    var confirmedCount = 0;
    final typeCounts = <String, int>{};
    final lawCounts = <String, int>{};
    final lawUniverse = availableLawValues(rows.map((r) => r['위반법규'])).toSet();
    var resultUnknown = 0;
    for (final r in rows) {
      final weight = (r['_weight'] as int?) ?? 1;
      agg.add(r);
      final fine = r['범칙금_과태료']?.toString() ?? '';
      final status = ReportPolicy.norm(r['처리상태']);
      final disposition = ReportPolicy.dashboardDisposition(r);
      if (!disposition['unconfirmed']!) decided += weight;
      if (fine.contains('과태료') && extractFineAmount(fine, r) > 0) {
        confirmedCount += weight;
      }
      final name = (r['신고명']?.toString() ?? '').trim();
      typeCounts[name] = (typeCounts[name] ?? 0) + weight;
      final memberships = lawMemberships(r['위반법규'], lawUniverse);
      for (final law in memberships.isEmpty ? [''] : memberships) {
        lawCounts[law] = (lawCounts[law] ?? 0) + weight;
      }
      if (status == ReportPolicy.answeredUnknownStatus) resultUnknown += weight;
    }
    final types = typeCounts.entries.toList()
      ..sort((a, b) {
        final byCount = b.value.compareTo(a.value);
        return byCount != 0 ? byCount : a.key.compareTo(b.key);
      });
    return {
      'result_distribution': {
        'accept': rows
            .where((r) => ReportPolicy.norm(r['처리상태']) == '수용')
            .fold<int>(0, (n, r) => n + ((r['_weight'] as int?) ?? 1)),
        'partial': rows
            .where((r) => ReportPolicy.norm(r['처리상태']) == '일부수용')
            .fold<int>(0, (n, r) => n + ((r['_weight'] as int?) ?? 1)),
        'reject': rows
            .where((r) => ReportPolicy.isReject(r['처리상태']))
            .fold<int>(0, (n, r) => n + ((r['_weight'] as int?) ?? 1)),
        'unknown': resultUnknown,
      },
      'violation_laws': [
        for (final e
            in lawCounts.entries.toList()..sort((a, b) {
              final c = b.value.compareTo(a.value);
              return c != 0 ? c : a.key.compareTo(b.key);
            }))
          {
            'name': e.key,
            'filter': e.key.isEmpty ? '__없음__' : e.key,
            'count': e.value,
          },
      ],
      // overlap = 과태료+경고/범칙금+불수용 합 − 셋 중 하나 이상인 신고 수(한 신고에 겹친 수)
      'disposition': {
        'fines': agg.fines,
        'warnings': agg.warn,
        'rejects': agg.reject,
        'unconfirmed': agg.unconfirmed,
        'in_progress': agg.inProgress,
        'disposition_unknown': agg.dispositionUnknown,
        'no_penalty': agg.noPenalty,
        'unclassified': agg.unclassified,
        'overlap': agg.fines + agg.warn + agg.reject - decided,
      },
      // 확정·추정은 합치지 않는다(PROJECT_RULES §3-2)
      'fine_amount': {
        'confirmed_amount': agg.totalFine,
        'confirmed_count': confirmedCount,
        'unknown_count': agg.fineAmountUnknown,
        'estimated_amount': agg.estimatedFineAmount,
        'estimated_count': agg.estimatedFineCount,
      },
      'report_types': [
        for (final e in types) {'name': e.key, 'count': e.value},
      ],
    };
  }

  /// 신고 지도 핀 기준.
  /// 'address' 외 모두 'coords' 로 정규화한다.
  /// 핀 기준 값 정규화([map_pin_basis.dart] 의 규칙).
  static String normalizeMapPinBasis(String? value) =>
      pin_rules.normalizeMapPinBasis(value);

  /// '이 주소의 전체 신고 보기'가 거르는 기존 목록 키(sr_missing_addresses 와 같은 계산).
  static String _missingListKey(Map<String, Object?> row) {
    final normalized = normalizeGeocodeAddress(row['주소정규화']?.toString());
    return normalized.isEmpty
        ? normalizeGeocodeAddress(row['위반장소']?.toString())
        : normalized;
  }

  static const mapStripCodePoints = pin_rules.mapStripCodePoints;
  static final _mapStripSql = 'char(${mapStripCodePoints.join(',')})';
  static String stripMapText(Object? value) => pin_rules.stripMapText(value);

  /// 핀 기준 주소키 = strip(주소정규화), 비면 strip(위반장소).
  static String mapPinBasisKey(Object? normalized, Object? location) {
    final primary = stripMapText(normalized);
    if (primary.isNotEmpty) return primary;
    return stripMapText(location);
  }

  /// 문자열을 유니코드 코드포인트 순서로 비교한다(SQLite BINARY 와 같음).
  /// Dart `compareTo` 는 UTF-16 코드 단위 순서라 보조 평면 문자에서 달라진다.
  static int compareCodePoints(String a, String b) {
    final ar = a.runes.iterator, br = b.runes.iterator;
    while (true) {
      final an = ar.moveNext(), bn = br.moveNext();
      if (!an || !bn) return an == bn ? 0 : (an ? 1 : -1);
      final c = ar.current.compareTo(br.current);
      if (c != 0) return c;
    }
  }

  /// 지도 묶음 원(cluster) 이름(벡터 description 이 정본).
  /// contracts/map-cluster-label-vectors.json 과 같은 규칙.
  /// rows: {'주소정규화','위반장소'} (값 null 허용).
  /// address_count = 비지 않은 주소키 종류 수.
  /// 대표 주소키 = 신고 수가 가장 많은 주소키(동률이면 코드포인트 순서로 작은 것).
  /// address = 대표 주소키 신고들의 비지 않은 trim(위반장소) 중 가장 작은 값,
  /// 없으면 대표 주소키, 주소키가 하나도 없으면 빈 문자열.
  /// region = 0곳 '주소 정보 없음' / 1곳 address / 2곳 이상 '{address} 외 {N-1}곳'.
  static ({String address, int addressCount, String region})
  resolveMapClusterLabel(List<Map<String, Object?>> rows) {
    final counts = <String, int>{};
    final minDisplay = <String, String>{};
    for (final row in rows) {
      final key = mapPinBasisKey(row['주소정규화'], row['위반장소']);
      if (key.isEmpty) continue;
      counts[key] = (counts[key] ?? 0) + 1;
      final display = stripMapText(row['위반장소']);
      if (display.isEmpty) continue;
      final prev = minDisplay[key];
      if (prev == null || compareCodePoints(display, prev) < 0) {
        minDisplay[key] = display;
      }
    }
    return clusterLabelFromKeyStats(counts, minDisplay);
  }

  /// 칸 집계(SQL 그룹 행)에서 모은 주소키별 건수·최소 표시문구로 같은 라벨을 낸다.
  /// counts: 비지 않은 주소키 → 그 키 신고 수. minDisplay: 키 → 그 키 신고들의
  /// 비지 않은 trim(위반장소) 중 가장 작은 값(없으면 항목 없음).
  static ({String address, int addressCount, String region})
  clusterLabelFromKeyStats(
    Map<String, int> counts,
    Map<String, String> minDisplay,
  ) {
    final nonEmpty = Map<String, int>.from(counts)
      ..removeWhere((key, _) => key.isEmpty);
    final addressCount = nonEmpty.length;
    if (addressCount == 0) {
      return (address: '', addressCount: 0, region: '주소 정보 없음');
    }
    var topKey = nonEmpty.entries.first.key;
    var topCount = nonEmpty.entries.first.value;
    for (final entry in nonEmpty.entries.skip(1)) {
      if (entry.value > topCount ||
          (entry.value == topCount &&
              compareCodePoints(entry.key, topKey) < 0)) {
        topKey = entry.key;
        topCount = entry.value;
      }
    }
    // 표시문구 항목이 없을 때만 키를 쓴다(칸 집계는 hex 키 대신 원문을 항상 넣는다).
    final address = minDisplay[topKey] ?? topKey;
    final region = addressCount == 1
        ? address
        : '$address 외 ${addressCount - 1}곳';
    return (address: address, addressCount: addressCount, region: region);
  }

  /// 지도 계산용 신고별 표(temp): 지도 칸 집계에 쓰는 열 + effective 좌표·주소키·장소 문구.
  /// 모두 SQLite 안에서 만든다(행을 Dart 로 올리지 않음). 칸 집계·meta 는 이 표만 읽어
  /// ID 가 비거나 NULL 인 신고도 빠지지 않는다. 주소키·문구는 [mapStripCodePoints] 로 strip.
  /// address 면 같은 주소키 신고들의 유효 공식 좌표 중 가장 많이 나온 쌍(동률이면 위도→경도 작은 것).
  /// DB revision·모집단·핀 기준이 같으면 다시 만들지 않는다. 트랜잭션이 되돌려지면 표도 되돌려지므로
  /// 호출자는 실패 때 [_mapEffectiveKeys] 를 비운다.
  static final _mapEffectiveKeys = <String, String>{};
  static const _mapEffectiveTable = 'sr_map_effective';
  static const _mapEffectiveMissingTable = 'sr_map_effective_missing';

  static Future<void> _ensureMapEffective(
    DatabaseExecutor d, {
    required String table,
    required String cacheKey,
    required String scope,
    required List<Object?> args,
    required String basis,
    bool Function()? isCancelled,
  }) async {
    if (_mapEffectiveKeys[table] == cacheKey) return;
    _mapEffectiveKeys.remove(table);
    void checkCancelled() {
      if (isCancelled?.call() == true || closeRequested) {
        throw const QueryCancelled();
      }
    }

    final ws = _mapStripSql;
    final valid = validReportCoordinatesSql('r.위도', 'r.경도');
    final pairs = 'sr_map_pairs_${++_statsQuerySerial}';
    try {
      await d.execute('DROP TABLE IF EXISTS temp.$table');
      await PerformanceTrace.sql('map.sql_effective', () async {
        await d.execute(
          'CREATE TEMP TABLE $table AS SELECT r.ID AS ID, r.처리상태 AS 처리상태, '
          'r.범칙금_과태료 AS 범칙금_과태료, r.처리기관 AS 처리기관, r.처리기관코드 AS 처리기관코드, '
          'r.category AS category, r.위반장소 AS 위반장소, '
          "COALESCE(NULLIF(trim(IFNULL(r.주소정규화,''), $ws),''), trim(IFNULL(r.위반장소,''), $ws)) AS addr_key, "
          "trim(IFNULL(r.위반장소,''), $ws) AS addr_display, "
          'CASE WHEN $valid THEN CAST(r.위도 AS REAL) END AS own_lat, '
          'CASE WHEN $valid THEN CAST(r.경도 AS REAL) END AS own_lng, '
          'CASE WHEN $valid THEN CAST(r.위도 AS REAL) END AS lat, '
          'CASE WHEN $valid THEN CAST(r.경도 AS REAL) END AS lng '
          'FROM $effectiveReportsView r WHERE $scope',
          args,
        );
        return const <Map<String, Object?>>[];
      });
      checkCancelled();
      await d.execute('CREATE INDEX temp.${table}_key ON $table(addr_key)');
      await d.execute('CREATE INDEX temp.${table}_id ON $table(ID)');
      if (basis == 'address') {
        await d.execute(
          'CREATE TEMP TABLE $pairs AS SELECT addr_key, own_lat AS plat, own_lng AS plng, COUNT(*) AS n '
          "FROM temp.$table WHERE addr_key != '' AND own_lat IS NOT NULL GROUP BY addr_key, own_lat, own_lng",
        );
        await d.execute('CREATE INDEX temp.${pairs}_key ON $pairs(addr_key)');
        checkCancelled();
        // 주소키마다 승자 한 쌍을 한 번만 고른다(건수 최대 → 위도 최소 → 경도 최소). window 함수를 쓰지 않고
        // GROUP BY 세 단계로 고른 뒤 고유 인덱스로 각 신고에 적용한다(신고마다 후보 재탐색 제거).
        final best = 'sr_map_best_${++_statsQuerySerial}';
        try {
          await d.execute(
            'CREATE TEMP TABLE ${best}_n AS SELECT addr_key, MAX(n) AS mn FROM temp.$pairs GROUP BY addr_key',
          );
          await d.execute(
            'CREATE TEMP TABLE ${best}_lat AS SELECT p.addr_key AS addr_key, MIN(p.plat) AS mlat '
            'FROM temp.$pairs p JOIN temp.${best}_n w ON w.addr_key = p.addr_key AND p.n = w.mn GROUP BY p.addr_key',
          );
          await d.execute(
            'CREATE TEMP TABLE $best AS SELECT p.addr_key AS addr_key, w2.mlat AS plat, MIN(p.plng) AS plng '
            'FROM temp.$pairs p JOIN temp.${best}_n w ON w.addr_key = p.addr_key AND p.n = w.mn '
            'JOIN temp.${best}_lat w2 ON w2.addr_key = p.addr_key AND p.plat = w2.mlat GROUP BY p.addr_key',
          );
          await d.execute(
            'CREATE UNIQUE INDEX temp.${best}_key ON $best(addr_key)',
          );
          checkCancelled();
          await d.execute(
            "UPDATE temp.$table SET lat = (SELECT b.plat FROM temp.$best b WHERE b.addr_key = $table.addr_key), "
            'lng = (SELECT b.plng FROM temp.$best b WHERE b.addr_key = $table.addr_key) '
            "WHERE addr_key != ''",
          );
        } finally {
          for (final t in [best, '${best}_n', '${best}_lat']) {
            await d.execute('DROP TABLE IF EXISTS temp.$t');
          }
        }
      }
      checkCancelled();
      _mapEffectiveKeys[table] = cacheKey;
    } finally {
      await d.execute('DROP TABLE IF EXISTS temp.$pairs');
    }
  }

  /// 지도 집계 모집단 조건(연도·분류·중복 대표·철회 제외 + 상세검색 필터).
  static ({String scope, List<Object?> args}) _mapScope(
    String normalizedCategory,
    String? year,
    bool excludeWithdraw,
    bool useRepresentativeRecords, {
    ReportQuery? filterQuery,
  }) {
    final args = <Object?>[];
    final clauses = [_representativeWhere(useRepresentativeRecords)];
    if (normalizedCategory != 'all') {
      clauses.add('category = ?');
      args.add(normalizedCategory);
    }
    if (year != null && year != 'all' && year.isNotEmpty) {
      clauses.add('답변일 LIKE ?');
      args.add('$year%');
    }
    if (excludeWithdraw) clauses.add(ReportPolicy.sqlNotWithdrawn('처리상태'));
    if (filterQuery != null && filterQuery.clauses.isNotEmpty) {
      clauses.addAll(filterQuery.clauses);
      args.addAll(filterQuery.args);
    }
    return (scope: clauses.join(' AND '), args: args);
  }

  static Future<void> _ensureStatsMapEffective(
    DatabaseExecutor d,
    Database database,
    String normalizedCategory,
    String? year,
    bool excludeWithdraw,
    bool useRepresentativeRecords,
    String basis,
    bool Function()? isCancelled, {
    ReportQuery? filterQuery,
    String filterKey = '',
  }) async {
    final (:scope, :args) = _mapScope(
      normalizedCategory,
      year,
      excludeWithdraw,
      useRepresentativeRecords,
      filterQuery: filterQuery,
    );
    await _ensureMapEffective(
      d,
      table: _mapEffectiveTable,
      cacheKey:
          '${identityHashCode(database)}:${await _readRevision(d)}:$normalizedCategory:$year:$excludeWithdraw:$useRepresentativeRecords:$basis:$filterKey',
      scope: scope,
      args: args,
      basis: basis,
      isCancelled: isCancelled,
    );
  }

  /// 시험 전용: 지도 칸으로 묶기 직전의 (effective 위도, 경도, 주소키)별 건수.
  /// [computeReportMapStats] 와 같은 표·같은 모집단을 쓴다. 공용 벡터의 점 집합을
  /// 한 번의 조회로 비교하는 데 쓴다.
  static Future<List<Map<String, Object?>>> debugMapEffectivePoints({
    String? year,
    String category = 'all',
    bool excludeWithdraw = false,
    bool useRepresentativeRecords = false,
    String pinBasis = 'coords',
  }) async {
    final database = await db;
    return database.transaction((d) async {
      await _ensureStatsMapEffective(
        d,
        database,
        _normalizeMapCategory(category),
        year,
        excludeWithdraw,
        useRepresentativeRecords,
        normalizeMapPinBasis(pinBasis),
        null,
      );
      return d.rawQuery(
        'SELECT lat, lng, addr_key, hex(addr_key) AS addr_key_hex, COUNT(*) AS total FROM temp.$_mapEffectiveTable '
        'WHERE lat IS NOT NULL GROUP BY lat, lng, addr_key',
      );
    });
  }

  /// 시험 전용: 신고별 effective 좌표·주소키(지도 집계와 같은 표).
  static Future<List<Map<String, Object?>>> debugMapEffectiveRows({
    String pinBasis = 'coords',
  }) async {
    final database = await db;
    return database.transaction((d) async {
      await _ensureStatsMapEffective(
        d,
        database,
        'all',
        null,
        false,
        false,
        normalizeMapPinBasis(pinBasis),
        null,
      );
      return d.rawQuery(
        'SELECT ID, lat, lng, addr_key, hex(addr_key) AS addr_key_hex FROM temp.$_mapEffectiveTable',
      );
    });
  }

  static final _mapCache = <String, Map<String, dynamic>>{};
  static final _mapMetaCache = <String, Map<String, dynamic>>{};

  /// 지도 범위를 확인한다. 없으면 전 세계(`[-90,-180,90,180]`)를 쓴다.
  /// 길이·유한값·최소<최대를 어기면 [ArgumentError] 로 멈춘다.
  static List<double> _validateMapBounds(List<double>? bounds) {
    final box = bounds ?? const [-90.0, -180.0, 90.0, 180.0];
    if (box.length != 4 ||
        box.any((n) => !n.isFinite) ||
        box[0] >= box[2] ||
        box[1] >= box[3]) {
      throw ArgumentError('잘못된 지도 범위');
    }
    return box;
  }

  /// 모집단 메타(건수·연도·기관 수)를 캐시에서 읽거나 계산해 저장한다.
  /// 지도 화면 크기(viewport)와 무관하므로 칸 조회와 따로 보관한다.
  static Future<Map<String, dynamic>> _loadMapPopulationMeta(
    DatabaseExecutor d,
    String metaKey,
    String normalizedCategory,
    String? year,
    bool useRepresentativeRecords,
    String basis,
    String scope,
    List<Object?> args,
    String revision,
  ) async {
    final cached = _mapMetaCache[metaKey];
    if (cached != null) return cached;
    const eff = _mapEffectiveTable;
    final metaRows = await PerformanceTrace.sql(
      'map.sql_meta',
      () => d.rawQuery(
        'SELECT COUNT(*) AS total, COUNT(lat) AS geo, '
        "COUNT(CASE WHEN lat IS NULL AND addr_display != '' THEN 1 END) AS missing, "
        // effective 좌표가 있는 신고의 서로 다른
        // (위도, 경도, 주소키) 수. 실수는 문자열로 바꾸지 않고 숫자 그대로 비교한다.
        '(SELECT COUNT(*) FROM (SELECT DISTINCT lat, lng, addr_key FROM temp.$eff WHERE lat IS NOT NULL)) AS address_groups '
        'FROM temp.$eff',
      ),
    );
    final agencyRows = await d.rawQuery(
      'SELECT DISTINCT 처리기관코드, 처리기관 FROM $effectiveReportsView r WHERE $scope',
      args,
    );
    final agencyCount = agencyRows
        .map(
          (r) => registryKeyedAgency(
            r['처리기관코드'],
            r['처리기관']?.toString() ?? '',
          ),
        )
        .where((a) => a.display.isNotEmpty)
        .map((a) => a.key)
        .toSet()
        .length;
    final years = await d.rawQuery(
      'SELECT DISTINCT substr(답변일,1,4) AS y FROM $effectiveReportsView ORDER BY y DESC',
    );
    final meta = <String, dynamic>{
      'available_years': years
          .map((r) => r['y'])
          .whereType<String>()
          .where((y) => y.isNotEmpty)
          .toList(),
      'current_year': year ?? 'all',
      'selected_category': normalizedCategory,
      'dedupe_mode': useRepresentativeRecords ? 'canonical' : 'raw',
      'pin_basis': basis,
      'total_reports': metaRows.first['total'],
      'geocoded_reports': metaRows.first['geo'],
      'missing_reports': metaRows.first['missing'],
      'address_groups': metaRows.first['address_groups'],
      'agency_count': agencyCount,
    };
    if (await _readRevision(d) == revision) {
      if (_mapMetaCache.length >= 4) _mapMetaCache.clear();
      _mapMetaCache[metaKey] = meta;
    }
    return meta;
  }

  /// 화면 범위([box])를 32×32 칸으로 나눠 신고를 모은다.
  /// 임시 표를 만들고 1000행씩 읽어 칸별로 누적하며, 끝나면(취소·오류 포함) 표를 지운다.
  static Future<Map<String, _MapCellAccumulator>> _queryMapSpatialCells(
    DatabaseExecutor d,
    List<double> box,
    String eff,
    bool Function()? isCancelled,
  ) async {
    final latStep = (box[2] - box[0]) / 32;
    final lngStep = (box[3] - box[1]) / 32;
    final table = 'sr_map_${++_statsQuerySerial}';
    final cells = <String, _MapCellAccumulator>{};
    try {
      await d.execute(
        'CREATE TEMP TABLE $table AS SELECT '
        'CAST((e.lat-?)/? AS INTEGER) AS cy, CAST((e.lng-?)/? AS INTEGER) AS cx, '
        'AVG(e.lat) AS lat, AVG(e.lng) AS lng, COUNT(*) AS _weight, '
        'e.처리상태 AS 처리상태, e.범칙금_과태료 AS 범칙금_과태료, e.처리기관 AS 처리기관, e.처리기관코드 AS 처리기관코드, '
        'e.category AS category, MIN(e.위반장소) AS address, hex(MIN(e.위반장소)) AS address_hex, '
        'COUNT(DISTINCT e.위반장소) AS addresses, MIN(e.lat) AS min_lat, MAX(e.lat) AS max_lat, MIN(e.lng) AS min_lng, MAX(e.lng) AS max_lng, '
        // 칸 묶음 이름용 주소키별 건수·최소 표시문구(SQLite BINARY = 코드포인트 순서).
        // Dart UTF-8 디코더는 맨 앞 BOM 을 지우므로 키·문구 비교는 hex(바이트 = 코드포인트 순서)로 한다.
        "e.addr_key AS addr_key, hex(e.addr_key) AS addr_key_hex, "
        "MIN(CASE WHEN e.addr_display != '' THEN e.addr_display END) AS addr_display, "
        "hex(MIN(CASE WHEN e.addr_display != '' THEN e.addr_display END)) AS addr_display_hex "
        'FROM temp.$eff e '
        'WHERE e.lat IS NOT NULL AND e.lat >= ? AND e.lat < ? AND e.lng >= ? AND e.lng < ? '
        'GROUP BY cy, cx, e.처리상태, e.범칙금_과태료, e.처리기관, e.처리기관코드, e.category, e.addr_key',
        [box[0], latStep, box[1], lngStep, box[0], box[2], box[1], box[3]],
      );
      var last = 0;
      while (true) {
        if (isCancelled?.call() == true || closeRequested) {
          throw const QueryCancelled();
        }
        final rows = await PerformanceTrace.sql(
          'map.sql_page',
          () => d.rawQuery(
            'SELECT rowid AS cursor, * FROM $table WHERE rowid > ? ORDER BY rowid LIMIT 1000',
            [last],
          ),
        );
        if (rows.isEmpty) break;
        PerformanceTrace.sync('map.cell_data', () {
          for (final row in rows) {
            cells
                .putIfAbsent('${row['cy']}:${row['cx']}', _MapCellAccumulator.new)
                .add(row);
          }
        });
        last = rows.last['cursor'] as int;
        await Future<void>.delayed(Duration.zero);
      }
      return cells;
    } finally {
      await d.execute('DROP TABLE IF EXISTS temp.$table');
    }
  }

  static Future<Map<String, dynamic>> computeReportMapStats({
    String? year,
    String category = 'all',
    bool excludeWithdraw = false,
    bool useRepresentativeRecords = false,
    List<double>? bounds,
    double zoom = 7,
    String pinBasis = 'coords',
    ReportFilter filter = const ReportFilter(),
    bool Function()? isCancelled,
  }) => runBackgroundWork(() async {
    final d = await db;
    if (isCancelled?.call() == true || closeRequested) {
      throw const QueryCancelled();
    }
    final basis = normalizeMapPinBasis(pinBasis);
    final filterPlan = _FilterQueryPlan(filter);
    final filterKey = filter.isEmpty ? '' : jsonEncode(filter.toSearchJson());
    final revision = await _readRevision(d);
    final metaKey =
        '${identityHashCode(d)}:$revision:${identityHashCode(AgencyRegistry.cacheVersion)}:$year:$category:$excludeWithdraw:$useRepresentativeRecords:$basis:$filterKey';
    final cacheKey = '$metaKey:${bounds?.join(',')}:$zoom';
    final cached = _mapCache[cacheKey];
    if (cached != null) return cached;
    final database = d;
    // Metadata and cell weights share a read snapshot, including while a sync
    // writer is queued. Pages still yield to navigation on the Dart isolate.
    try {
      return await d.transaction((d) async {
        // The transaction may have waited behind a native statistics snapshot.
        if (isCancelled?.call() == true || closeRequested) {
          throw const QueryCancelled();
        }
        final normalizedCategory = _normalizeMapCategory(category);
        ReportQuery? filterQuery;
        if (!filter.isEmpty) {
          filterQuery = filterPlan.needsDbLookup
              ? await _resolveFilterQuery(
                  database,
                  d,
                  filterPlan,
                  isCancelled: isCancelled,
                )
              : filterPlan.buildQuery();
        }
        final (:scope, :args) = _mapScope(
          normalizedCategory,
          year,
          excludeWithdraw,
          useRepresentativeRecords,
          filterQuery: filterQuery,
        );
        // 신고별 effective 좌표 표(핀 기준 적용, 주소키는 Dart trim). coords 면 좌표는 원값 그대로다.
        // revision·모집단·핀 기준이 같으면 다시 만들지 않는다.
        const eff = _mapEffectiveTable;
        await _ensureStatsMapEffective(
          d,
          database,
          normalizedCategory,
          year,
          excludeWithdraw,
          useRepresentativeRecords,
          basis,
          isCancelled,
          filterQuery: filterQuery,
          filterKey: filterKey,
        );
        // Full population metadata is independent of the viewport. Retain this
        // small result even if a later viewport read is abandoned.
        final meta = await _loadMapPopulationMeta(
          d,
          metaKey,
          normalizedCategory,
          year,
          useRepresentativeRecords,
          basis,
          scope,
          args,
          revision,
        );
        if (isCancelled?.call() == true || closeRequested) {
          throw const QueryCancelled();
        }
        // All coordinates remain unmodified. Cell centroids are presentation only.
        final box = _validateMapBounds(bounds);
        final timer = Stopwatch()..start();
        var cellCount = 0;
        try {
          final cells = await _queryMapSpatialCells(d, box, eff, isCancelled);
          cellCount = cells.length;
          final points = cells.values.map((c) => c.toJson()).toList()
            ..sort((a, b) => (b['total'] as int).compareTo(a['total'] as int));
          final result = <String, dynamic>{
            'points': points,
            'meta': {
              ...meta,
              'rendered_cells': cells.length,
              'point_mode': 'spatial_cells',
              'viewport_reports': cells.values.fold<int>(
                0,
                (n, c) => n + c.total,
              ),
            },
          };
          if (isCancelled?.call() == true || closeRequested) {
            throw const QueryCancelled();
          }
          if (await _readRevision(d) == revision) {
            if (_mapCache.length >= 8) _mapCache.clear();
            _mapCache[cacheKey] = result;
          }
          return result;
        } finally {
          PerformanceTrace.record('map.total', timer, rows: cellCount);
        }
      }, exclusive: false);
    } catch (_) {
      // 되돌려진 트랜잭션은 temp 표 내용도 되돌린다. 다음 조회가 다시 만들게 한다.
      _mapEffectiveKeys.remove(_mapEffectiveTable);
      // 필터 준비가 만든 temp 표(표시문구 검색·기관 lookup)도 함께 되돌아가므로
      // 완료 표시를 버려야 다음 같은 필터가 빈/없는 표를 재사용하지 않는다.
      _LocalDbQueries.clearSearchLookupCaches();
      rethrow;
    }
  });

  static bool _validMapCoordinate(Object? lat, Object? lng) =>
      reportCoordinates(lat, lng) != null;

  static String? _missingLookupKey;
  static Future<void> _ensureMissingLookup(
    Database connection, {
    DatabaseExecutor? executor,
  }) async {
    Future<void> prepare(DatabaseExecutor d) async {
      final key = '${identityHashCode(connection)}:${await _readRevision(d)}';
      if (key == _missingLookupKey) return;
      await _buildMissingLookup(d, key, connection);
    }

    try {
      if (executor != null) {
        await prepare(executor);
      } else {
        await connection.transaction(prepare);
      }
    } catch (_) {
      _missingLookupKey = null;
      rethrow;
    }
  }

  static Future<void> _buildMissingLookup(
    DatabaseExecutor d,
    String key,
    Database connection,
  ) async {
    final snapshot = 'sr_missing_${++_statsQuerySerial}';
    await d.execute(
      'CREATE TEMP TABLE IF NOT EXISTS sr_missing_addresses(ID TEXT PRIMARY KEY, address_key TEXT NOT NULL)',
    );
    await d.execute(
      'CREATE INDEX IF NOT EXISTS temp.sr_missing_address_key ON sr_missing_addresses(address_key)',
    );
    await d.execute('DELETE FROM temp.sr_missing_addresses');
    try {
      await d.execute(
        'CREATE TEMP TABLE $snapshot AS SELECT ID, 주소정규화, 위반장소, 위도, 경도 FROM $effectiveReportsView',
      );
      var last = 0;
      while (true) {
        if (closeRequested) throw const QueryCancelled();
        final rows = await d.rawQuery(
          'SELECT rowid AS cursor,* FROM $snapshot WHERE rowid > ? ORDER BY rowid LIMIT 1000',
          [last],
        );
        if (rows.isEmpty) break;
        final batch = d.batch();
        for (final row in rows) {
          if (_validMapCoordinate(row['위도'], row['경도'])) {
            continue;
          }
          final normalized = normalizeGeocodeAddress(row['주소정규화']?.toString());
          final address = normalized.isEmpty
              ? normalizeGeocodeAddress(row['위반장소']?.toString())
              : normalized;
          if (address.isNotEmpty) {
            batch.insert('sr_missing_addresses', {
              'ID': row['ID'],
              'address_key': address,
            });
          }
        }
        await batch.commit(noResult: true);
        last = rows.last['cursor'] as int;
        await Future<void>.delayed(Duration.zero);
      }
      if (key == '${identityHashCode(connection)}:${await _readRevision(d)}') {
        _missingLookupKey = key;
      }
    } finally {
      await d.execute('DROP TABLE IF EXISTS temp.$snapshot');
    }
  }

  static Future<Map<String, dynamic>> computeReportMapMissingGroups({
    String? year,
    String category = 'all',
    bool excludeWithdraw = false,
    bool useRepresentativeRecords = false,
    int page = 0,
    String pinBasis = 'coords',
    ReportFilter filter = const ReportFilter(),
  }) => runBackgroundWork(() async {
    if (page < 0) throw ArgumentError('잘못된 페이지');
    final basis = normalizeMapPinBasis(pinBasis);
    final filterPlan = _FilterQueryPlan(filter);
    final filterKey = filter.isEmpty ? '' : jsonEncode(filter.toSearchJson());
    final connection = await db;
    return connection.transaction((d) async {
      await _ensureMissingLookup(connection, executor: d);
      final ReportQuery q;
      if (filter.isEmpty) {
        q = ReportQuery(const ReportFilter(), agencyExpression: '처리기관');
      } else if (filterPlan.needsDbLookup) {
        q = await _resolveFilterQuery(connection, d, filterPlan);
      } else {
        q = filterPlan.buildQuery();
      }
      q.clauses.add(_representativeWhere(useRepresentativeRecords));
      if (category != 'all') {
        q.clauses.add('r.category = ?');
        q.args.add(category);
      }
      if (year != null && year != 'all') {
        q.clauses.add('r.답변일 LIKE ?');
        q.args.add('$year%');
      }
      if (excludeWithdraw) {
        q.clauses.add(ReportPolicy.sqlNotWithdrawn('r.처리상태'));
      }
      // 핀 기준이 address 면 같은 주소에 유효 좌표가 있는 신고는
      // effective 좌표가 생겨 목록에서 빠진다(지도 표와 같은 계산, ID 로 조인).
      // 조인 쪽 ID 는 다른 별칭으로 내보내 ReportFilter(id:) 가 모호해지지 않게 한다.
      var source =
          '$effectiveReportsView r JOIN (SELECT ID AS missing_id, address_key FROM temp.sr_missing_addresses) m ON m.missing_id=r.ID WHERE ${q.where}';
      var groupKey = 'm.address_key';
      try {
        if (basis == 'address') {
          await _ensureMapEffective(
            d,
            table: _mapEffectiveMissingTable,
            cacheKey:
                '${identityHashCode(connection)}:${await _readRevision(d)}:$category:$year:$excludeWithdraw:$useRepresentativeRecords:$basis:$filterKey',
            scope: q.where,
            args: q.args,
            basis: basis,
          );
          // 묶음 기준도 지도와 같은 주소키(e.addr_key, strip 만)로 한다. coords 목록의 기존 키
          // (sr_missing_addresses, 내부 공백 합침)와 다르다.
          // e 는 ID·addr_key 만 노출하되 ID 는 eff_id 로 내보내 필터 열(r.ID)과 겹치지 않게 한다.
          source =
              '$effectiveReportsView r JOIN (SELECT ID AS eff_id, addr_key FROM temp.$_mapEffectiveMissingTable '
              "WHERE lat IS NULL AND addr_key != '') e ON e.eff_id=r.ID "
              'WHERE ${q.where}';
          groupKey = 'e.addr_key';
        }
        final totals = await d.rawQuery(
          'SELECT COUNT(*) AS n, COUNT(DISTINCT $groupKey) AS groups FROM $source',
          q.args,
        );
        final groupRows = await d.rawQuery(
          'SELECT $groupKey AS address_key,hex($groupKey) AS key_hex,COUNT(*) AS n FROM $source GROUP BY $groupKey ORDER BY n DESC,$groupKey LIMIT 100 OFFSET ?',
          [...q.args, page * 100],
        );
        final groups = <Map<String, dynamic>>[];
        for (final group in groupRows) {
          final rows = await d.rawQuery(
            // 키는 hex 로 되찾는다(Dart 로 읽은 문자열은 맨 앞 BOM 을 잃는다).
            'SELECT r.* FROM $source AND hex($groupKey) = ? ORDER BY r.신고일 DESC,r.신고번호 LIMIT 10',
            [...q.args, group['key_hex']],
          );
          if (rows.isEmpty) throw StateError('missing_group_snapshot_changed');
          final first = rows.first;
          groups.add({
            'address': _stringify(first['위반장소']).trim().isEmpty
                ? group['address_key']
                : _stringify(first['위반장소']).trim(),
            // '이 주소의 전체 신고 보기'는 기존 목록 키(sr_missing_addresses, 내부 공백 합침)로 거른다.
            'normalized_address': groupKey == 'm.address_key'
                ? group['address_key']
                : _missingListKey(first),
            'region': _stringify(first['행정구역']).trim(),
            'report_count': group['n'],
            'reports': rows,
          });
        }
        return {
          'groups': groups,
          'meta': {
            'group_count': totals.first['groups'],
            'report_count': totals.first['n'],
            'page': page,
            'page_size': 100,
            'pin_basis': basis,
          },
        };
      } catch (_) {
        _mapEffectiveKeys.remove(_mapEffectiveMissingTable);
        // 필터 준비·누락 lookup 이 만든 temp 표도 롤백되므로 완료 표시를 모두 버린다.
        _LocalDbQueries.clearSearchLookupCaches();
        _missingLookupKey = null;
        rethrow;
      }
    }, exclusive: false);
  });

  static String _normalizeMapCategory(String value) {
    final normalized = value.trim().toLowerCase();
    return {'all', ...report_category.categories}.contains(normalized)
        ? normalized
        : 'all';
  }

  static const _unassignedPersonValues = {'', '미지정'};

  /// 한 카테고리의 기관별/담당자별 표.
  static Map<String, dynamic> buildStatsCategory(
    List<Map<String, dynamic>> rows,
    List<Map<String, dynamic>> lawScopeCatRows,
  ) {
    // 기관코드 registry 키로 같은 기관을 통합.
    // registry 가 로드됐으면 확인된 코드의 현행명·통계 키로 묶는다
    // (묶음 기준은 이름이 아니라 agency_stat_key).
    ({String display, String key}) agencyKeyed(Object? code, String raw) {
      final t = raw.trim();
      return registryKeyedAgency(code, t);
    }

    // 표 포함 여부는 처리상태가 아니라 기관·담당자 값으로 정한다.
    // 배정된 처리중 신고도 들어가고 `in_progress` 로 따로 센다. 기관이 비면 어느 표에도 넣지 않는다.
    // 표는 답변 완료 신고만(처리중·보완요청·이송·취하 제외).
    final answered = rows
        .where(
          (r) => _overviewCompletedStatuses.contains(
            (r['처리상태'] as String? ?? '').trim(),
          ),
        )
        .toList(growable: false);
    final agencyAgg = <String, _AgencyAgg>{};
    for (final r in answered) {
      final keyed = agencyKeyed(r['처리기관코드'], (r['처리기관'] as String? ?? ''));
      if (keyed.display.isEmpty) continue;
      agencyAgg.putIfAbsent(
        keyed.key,
        () => _AgencyAgg(keyed.display, '', keyed.key),
      );
      agencyAgg[keyed.key]!.add(r);
    }

    final allAgency = agencyAgg.values.map((a) => a.toJson()).toList()
      ..sort((a, b) {
        var c = (b['total'] as int).compareTo(a['total'] as int);
        if (c != 0) return c;
        c = (a['agency'] as String).compareTo(b['agency'] as String);
        if (c != 0) return c;
        return (a['agency_key'] as String).compareTo(b['agency_key'] as String);
      });

    final personAgg = <String, _AgencyAgg>{};
    for (final r in answered) {
      final keyed = agencyKeyed(r['처리기관코드'], (r['처리기관'] as String? ?? ''));
      final manager = ReportPolicy.norm(r['담당자']);
      if (keyed.display.isEmpty || _unassignedPersonValues.contains(manager)) {
        continue;
      }
      final key = '${keyed.key}\t$manager';
      personAgg.putIfAbsent(
        key,
        () => _AgencyAgg(keyed.display, manager, keyed.key),
      );
      personAgg[key]!.add(r);
    }

    final allPerson = personAgg.values.map((a) => a.toJson()).toList()
      ..sort((a, b) {
        var c = (b['total'] as int).compareTo(a['total'] as int);
        if (c != 0) return c;
        c = (a['agency'] as String).compareTo(b['agency'] as String);
        if (c != 0) return c;
        c = (a['person'] as String).compareTo(b['person'] as String);
        if (c != 0) return c;
        return (a['agency_key'] as String).compareTo(b['agency_key'] as String);
      });

    final policeAgency = allAgency
        .where((r) => (r['agency'] as String).contains('경찰'))
        .toList();
    final nonPoliceAgency = allAgency
        .where((r) => !(r['agency'] as String).contains('경찰'))
        .toList();
    final policePerson = allPerson
        .where((r) => (r['agency'] as String).contains('경찰'))
        .toList();
    final nonPolicePerson = allPerson
        .where((r) => !(r['agency'] as String).contains('경찰'))
        .toList();

    // 법규 목록은 카테고리 전체에서 추출 (필터 변경 시 다른 법규 선택지 유지)
    final allLaws = availableLawValues(lawScopeCatRows.map((r) => r['위반법규']));
    final hasEmptyLaw = lawScopeCatRows.any((r) => readLaws(r['위반법규']).isEmpty);

    int categoryTotalFine = 0;
    int categoryEstimatedFineAmount = 0;
    int categoryEstimatedFineCount = 0;
    final lawTables = _StatsCategoryAccumulator();
    for (final r in rows) {
      lawTables.add(r);
      final fine = r['범칙금_과태료'] as String? ?? '';
      final fineAmount = extractFineAmount(fine, r);
      categoryTotalFine += fineAmount;
      final est = fine_estimate.estimateIfUnknown(fine, r);
      if (est != null) {
        categoryEstimatedFineAmount += est['amount'] as int;
        categoryEstimatedFineCount++;
      }
    }

    return {
      'by_agency': allAgency,
      'by_person': allPerson,
      'police_by_agency': policeAgency,
      'police_by_person': policePerson,
      'other_by_agency': nonPoliceAgency,
      'other_by_person': nonPolicePerson,
      'by_law': lawTables.toJson()['by_law'],
      'available_laws': allLaws,
      'has_empty_law': hasEmptyLaw,
      'total_fine_amount': categoryTotalFine,
      'estimated_fine_amount': categoryEstimatedFineAmount,
      'estimated_fine_count': categoryEstimatedFineCount,
    };
  }
}
