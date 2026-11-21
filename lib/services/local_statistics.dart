part of 'local_db_service.dart';

class _AgencyAgg {
  final String name;
  final String person;
  final String agencyKey;
  int total = 0, fines = 0, warn = 0, reject = 0, unconfirmed = 0;

  /// S-10: 완료도 취하도 아닌 상태(처리중·진행·검토중·보완요청·이송·빈 값 등). 미분류와 따로 센다.
  int inProgress = 0;

  int dispositionUnknown = 0;
  int noPenalty = 0;
  int unclassified = 0;

  int totalFine = 0;
  int fineAmountUnknown = 0; // S-05: 과태료인데 금액을 읽지 못한 건(0원과 구분)
  int estimatedFineAmount = 0;
  int estimatedFineCount = 0;

  int responseDaySum = 0, responseDayCount = 0;
  int ratingSum = 0, ratingCount = 0;

  _AgencyAgg(this.name, this.person, [this.agencyKey = '']);

  void add(Map<String, dynamic> r) {
    final weight = (r['_weight'] as int?) ?? 1;
    total += weight;
    final fine = (r['범칙금_과태료'] as String? ?? '');
    final completed = ReportPolicy.isCompleted(r['처리상태']);
    // 통계표 8분류: 서버 `_stats_row_disposition_counts` 와 같은 규칙(ReportPolicy.tableDisposition, contracts/report-policy-vectors.json).
    final d = ReportPolicy.tableDisposition(r);
    if (d['fines']!) fines += weight;
    if (d['warnings']!) warn += weight;
    if (d['rejects']!) reject += weight;
    if (d['in_progress']!) inProgress += weight;
    if (d['unconfirmed']!) unconfirmed += weight;
    if (d['disposition_unknown']!) dispositionUnknown += weight;
    if (d['no_penalty']!) noPenalty += weight;
    if (d['unclassified']!) unclassified += weight;
    final fineAmount = extractFineAmount(fine, r);
    totalFine += fineAmount * weight;
    if (fine_estimate.isEstimateTarget(fine, r)) {
      fineAmountUnknown += weight;
      final est = fine_estimate.estimateIfUnknown(fine, r);
      if (est != null) {
        estimatedFineAmount += (est['amount'] as int) * weight;
        estimatedFineCount += weight;
      }
    }

    final date = r['신고일'] as String? ?? '';
    final resp = r['답변일'] as String? ?? '';
    // S-10: 처리기간은 완료 신고만(이송 답변일이 붙은 처리중·취하 제외).
    if (completed && date.length >= 10 && resp.length >= 10) {
      try {
        final d = LocalDbService._parseOverviewDate(date);
        final rd = LocalDbService._parseOverviewDate(resp);
        final days = d == null || rd == null ? -1 : rd.difference(d).inDays;
        // S-01: 서버와 같이 날짜가 뒤바뀐(음수) 건은 평균에서 제외.
        if (days >= 0) {
          responseDaySum += days * weight;
          responseDayCount += weight;
        }
      } catch (_) {}
    }

    final rating = (r['별점'] as num?)?.toInt();
    if (rating != null && rating >= 1 && rating <= 5) {
      ratingSum += rating * weight;
      ratingCount += weight;
    }
  }

  Map<String, dynamic> toJson() {
    final t = total > 0 ? total.toDouble() : 1.0;
    final avgRating = ratingCount == 0
        ? null
        : double.parse((ratingSum / ratingCount).toStringAsFixed(2));
    return {
      'agency': name,
      'agency_key': agencyKey,
      'person': person,
      'total': total,
      'fines': fines,
      'fines_pct': double.parse((fines / t * 100).toStringAsFixed(1)),
      'warnings': warn,
      'warnings_pct': double.parse((warn / t * 100).toStringAsFixed(1)),
      'rejects': reject,
      'rejects_pct': double.parse((reject / t * 100).toStringAsFixed(1)),
      'unconfirmed': unconfirmed,
      'unconfirmed_pct': double.parse(
        (unconfirmed / t * 100).toStringAsFixed(1),
      ),
      'disposition_unknown': dispositionUnknown,
      'disposition_unknown_pct': double.parse(
        (dispositionUnknown / t * 100).toStringAsFixed(1),
      ),
      'no_penalty': noPenalty,
      'no_penalty_pct': double.parse((noPenalty / t * 100).toStringAsFixed(1)),
      'unclassified': unclassified,
      'unclassified_pct': double.parse(
        (unclassified / t * 100).toStringAsFixed(1),
      ),
      'in_progress': inProgress,
      'in_progress_pct': double.parse(
        (inProgress / t * 100).toStringAsFixed(1),
      ),
      'total_fine_amount': totalFine,
      'fine_amount_unknown': fineAmountUnknown,
      'estimated_fine_amount': estimatedFineAmount,
      'estimated_fine_count': estimatedFineCount,
      'avg_rating': avgRating,
      'rating_count': ratingCount,
      // 2026-09-28: 평균 처리기간 표본 수(서버 `avg_days_count`). 표 합계가 행 평균을 이 수로 가중한다.
      'avg_days_count': responseDayCount,
      // S-01: 서버 _calc_avg_days 와 같이 소수 1자리.
      'avg_days': responseDayCount == 0
          ? null
          : double.parse(
              (responseDaySum / responseDayCount).toStringAsFixed(1),
            ),
    };
  }
}

/// Incremental table aggregation: memory grows with institutions/persons, never reports.
class _StatsCategoryAccumulator {
  final agencies = <String, _AgencyAgg>{};
  final persons = <String, _AgencyAgg>{};
  final laws = <String>{};
  // 완료 행의 저장 키 범위(서버 _build_stats_tables 의 universe). 전체는 모든 분류 행이 한 범위다 —
  // 전체 탭의 법규 필터·요약 법규 막대와 같은 소속 규칙(law_memberships).
  final tableLaws = <String>{};
  final lawAggs = <String, _AgencyAgg>{};
  bool emptyLaw = false;
  int fine = 0, estimated = 0, estimatedCount = 0;

  void addLaw(Map<String, dynamic> r) {
    final law = readLaws(r['위반법규']);
    if (law.isEmpty) {
      emptyLaw = true;
    } else {
      laws.addAll(law);
    }
  }

  void add(Map<String, dynamic> r) {
    final weight = (r['_weight'] as int?) ?? 1;
    final fineText = r['범칙금_과태료']?.toString() ?? '';
    final amount = extractFineAmount(fineText, r);
    fine += amount * weight;
    if (fine_estimate.isEstimateTarget(fineText, r)) {
      final est = fine_estimate.estimateIfUnknown(fineText, r);
      if (est != null) {
        estimated += (est['amount'] as int) * weight;
        estimatedCount += weight;
      }
    }
    if (!LocalDbService._overviewCompletedStatuses.contains(
      (r['처리상태']?.toString() ?? '').trim(),
    )) {
      return;
    }
    final keys = readLaws(r['위반법규']);
    tableLaws.addAll(keys);
    for (final law in keys.expand(ancestorLaws).toSet()) {
      lawAggs.putIfAbsent(law, () => _AgencyAgg('', '')).add(r);
    }
    final keyed = registryKeyedAgency(r['처리기관코드'], r['처리기관']?.toString() ?? '');
    if (keyed.display.isEmpty) return;
    agencies
        .putIfAbsent(keyed.key, () => _AgencyAgg(keyed.display, '', keyed.key))
        .add(r);
    final person = ReportPolicy.norm(r['담당자']);
    if (LocalDbService._unassignedPersonValues.contains(person)) return;
    persons
        .putIfAbsent(
          '${keyed.key}\t$person',
          () => _AgencyAgg(keyed.display, person, keyed.key),
        )
        .add(r);
  }

  Map<String, dynamic> toJson() {
    List<Map<String, dynamic>> sorted(Iterable<_AgencyAgg> aggs) =>
        aggs.map((a) => a.toJson()).toList()..sort((a, b) {
          var c = (b['total'] as int).compareTo(a['total'] as int);
          if (c == 0) {
            c = (a['agency'] as String).compareTo(b['agency'] as String);
          }
          if (c == 0) {
            c = (a['person'] as String).compareTo(b['person'] as String);
          }
          if (c == 0) {
            c = (a['agency_key'] as String).compareTo(
              b['agency_key'] as String,
            );
          }
          return c;
        });
    final byAgency = sorted(agencies.values), byPerson = sorted(persons.values);
    final lawRows = [
      for (final entry in lawAggs.entries)
        if (tableLaws.contains(entry.key))
        {
          'law': entry.key,
          for (final field in entry.value.toJson().entries)
            if (!{'agency', 'agency_key', 'person'}.contains(field.key))
              field.key: field.value,
        },
    ]..sort((a, b) {
        final c = (b['total'] as int).compareTo(a['total'] as int);
        return c != 0 ? c : (a['law'] as String).compareTo(b['law'] as String);
      });
    bool police(Map<String, dynamic> r) =>
        (r['agency'] as String).contains('경찰');
    return {
      'by_agency': byAgency,
      'by_person': byPerson,
      'police_by_agency': byAgency.where(police).toList(),
      'police_by_person': byPerson.where(police).toList(),
      'other_by_agency': byAgency.where((r) => !police(r)).toList(),
      'other_by_person': byPerson.where((r) => !police(r)).toList(),
      'by_law': lawRows,
      'available_laws': laws.toList()..sort(),
      'has_empty_law': emptyLaw,
      'total_fine_amount': fine,
      'estimated_fine_amount': estimated,
      'estimated_fine_count': estimatedCount,
    };
  }
}

/// Merge exact counts and sums; round once after the final page.
class _OverviewAccumulator {
  final counts = <String, int>{};
  final series = <String, Map<String, int>>{};
  final types = <String, int>{};
  final lawSignatures = <String, int>{};
  final resultDistribution = <String, int>{};
  final disposition = <String, int>{};
  final fine = <String, int>{};

  void add(List<Map<String, dynamic>> rows) {
    final json = LocalDbService.summarizeOverviewRows(
      rows,
      includeInternal: true,
    );
    for (final e in json.entries) {
      if (e.value is int) {
        counts[e.key] = (counts[e.key] ?? 0) + (e.value as int);
      }
      if (e.key.startsWith('monthly_')) {
        final target = series.putIfAbsent(e.key, () => {});
        for (final row in e.value as List) {
          final month = row['month'] as String;
          target[month] = (target[month] ?? 0) + (row['count'] as int);
        }
      }
    }
    for (final row in json['report_types'] as List) {
      final name = row['name'] as String;
      types[name] = (types[name] ?? 0) + (row['count'] as int);
    }
    for (final row in rows) {
      final keys = readLaws(row['위반법규']).toList()..sort();
      final signature = keys.join('\n');
      lawSignatures[signature] =
          (lawSignatures[signature] ?? 0) + ((row['_weight'] as int?) ?? 1);
    }
    for (final pair in [
      ('disposition', disposition),
      ('fine_amount', fine),
      ('result_distribution', resultDistribution),
    ]) {
      for (final e in (json[pair.$1] as Map<String, dynamic>).entries) {
        pair.$2[e.key] = (pair.$2[e.key] ?? 0) + (e.value as int);
      }
    }
  }

  Map<String, dynamic> toJson() {
    // Add an empty page to provide all zero-valued fields even for 0 reports.
    if (counts.isEmpty) add(const []);
    final typeRows = types.entries.toList()
      ..sort((a, b) {
        final c = b.value.compareTo(a.value);
        return c != 0 ? c : a.key.compareTo(b.key);
      });
    final n = counts['avg_days_count'] ?? 0;
    final lawCounts = <String, int>{};
    final universe = availableLawValues(lawSignatures.keys).toSet();
    for (final entry in lawSignatures.entries) {
      final members = lawMemberships(entry.key, universe);
      for (final law in members.isEmpty ? [''] : members) {
        lawCounts[law] = (lawCounts[law] ?? 0) + entry.value;
      }
    }
    return {
      for (final e in counts.entries)
        if (e.key != '_day_sum') e.key: e.value,
      'avg_days': n == 0
          ? null
          : double.parse(((counts['_day_sum'] ?? 0) / n).toStringAsFixed(1)),
      for (final e in series.entries)
        e.key: [
          for (final month in e.value.keys.toList()..sort())
            {'month': month, 'count': e.value[month]},
        ],
      'disposition': disposition,
      'fine_amount': fine,
      'result_distribution': resultDistribution,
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
      'report_types': [
        for (final e in typeRows) {'name': e.key, 'count': e.value},
      ],
    };
  }
}

class _MapCellAccumulator {
  int total = 0;
  double latSum = 0, lngSum = 0;
  String address = '';
  String? addressHex;
  bool multipleAddresses = false;
  // 칸 전체 좌표 범위. SQL 그룹이 주소키로 더 잘게 나뉘어도(2026-10-05 후속 B) 묶음 판정은
  // 칸 단위로 한다: 칸 안에 서로 다른 좌표나 서로 다른 장소 문구가 있으면 묶음(Sol 1차 M2).
  double? minLat, maxLat, minLng, maxLng;
  // 2026-10-05 후속 B: 칸 묶음 이름용 주소키별 집계(벡터 description 정본).
  // 키 = hex(주소키). keyDisplays/keyTexts 는 화면 문자열, displayHexes 는 비교용.
  final keyCounts = <String, int>{};
  final keyDisplays = <String, String>{};
  final displayHexes = <String, String>{};
  final keyTexts = <String, String>{};
  final statuses = <String, int>{},
      dispositions = <String, int>{},
      categories = <String, int>{},
      agencies = <String, int>{};
  final agencyNames = <String, String>{};
  void add(Map<String, dynamic> r) {
    final n = r['_weight'] as int;
    if ((r['addresses'] as int? ?? 0) > 1) multipleAddresses = true;
    double edge(Object? v) => (v as num).toDouble();
    final rowMinLat = edge(r['min_lat']), rowMaxLat = edge(r['max_lat']);
    final rowMinLng = edge(r['min_lng']), rowMaxLng = edge(r['max_lng']);
    minLat = minLat == null || rowMinLat < minLat! ? rowMinLat : minLat;
    maxLat = maxLat == null || rowMaxLat > maxLat! ? rowMaxLat : maxLat;
    minLng = minLng == null || rowMinLng < minLng! ? rowMinLng : minLng;
    maxLng = maxLng == null || rowMaxLng > maxLng! ? rowMaxLng : maxLng;
    if (reportCoordinates(minLat, minLng) !=
        reportCoordinates(maxLat, maxLng)) {
      multipleAddresses = true;
    }
    total += n;
    latSum += (r['lat'] as num).toDouble() * n;
    lngSum += (r['lng'] as num).toDouble() * n;
    // 장소 문구 비교는 hex(바이트)로 한다(Dart 디코더가 맨 앞 BOM 을 지움). 빈 문구도 하나의 값이다(Sol 3차 중간4).
    final text = (r['address']?.toString() ?? '').trim();
    final textHex = r['address_hex']?.toString() ?? '';
    if (addressHex == null) {
      address = text;
      addressHex = textHex;
    } else if (addressHex != textHex) {
      multipleAddresses = true;
    }
    // 주소키는 hex(UTF-8 바이트)로 구분·비교한다. Dart 로 읽은 문자열은 맨 앞 BOM 을 잃어
    // 서버에서 다른 두 키가 합쳐질 수 있다. hex 순서 = 바이트 순서 = 코드포인트 순서.
    final keyHex = r['addr_key_hex']?.toString() ?? '';
    if (keyHex.isNotEmpty) {
      keyCounts[keyHex] = (keyCounts[keyHex] ?? 0) + n;
      final displayHex = r['addr_display_hex']?.toString() ?? '';
      final prevHex = displayHexes[keyHex];
      if (displayHex.isNotEmpty &&
          (prevHex == null || displayHex.compareTo(prevHex) < 0)) {
        displayHexes[keyHex] = displayHex;
        keyDisplays[keyHex] = r['addr_display']?.toString() ?? '';
      }
      keyTexts.putIfAbsent(keyHex, () => r['addr_key']?.toString() ?? '');
    }
    void count(Map<String, int> target, String label) =>
        target[label] = (target[label] ?? 0) + n;
    final label = ReportPolicy.breakdownStatus(r['처리상태']);
    if (const {
      '수용',
      '일부수용',
      '불수용',
      '기타',
      '답변완료',
      '보완요청',
      '처리중',
      '취하',
      '이송',
    }.contains(label)) {
      count(statuses, label);
    }
    // 4분류(ReportPolicy.dashboardDisposition): 처리중은 '미확인'에 둔다(서버 지도와 같음).
    final disposition = ReportPolicy.dashboardDisposition(r);
    if (disposition['fines']!) count(dispositions, '과태료');
    if (disposition['warnings']!) count(dispositions, '경고/범칙금');
    if (disposition['rejects']!) count(dispositions, '불수용/기타');
    if (disposition['unconfirmed']!) count(dispositions, '미확인');
    // Standalone 지도는 서버↔구앱 호환 대상이 아니다(로컬 DB를 직접 읽음) — 늘 5분류 그대로.
    count(categories, report_category.categoryLabels[r['category']] ?? '');
    final keyed = registryKeyedAgency(r['처리기관코드'], r['처리기관']?.toString() ?? '');
    if (keyed.display.isNotEmpty) {
      count(agencies, keyed.key);
      agencyNames[keyed.key] = keyed.display;
    }
  }

  Map<String, dynamic> toJson() {
    List<Map<String, dynamic>> series(Map<String, int> source) => [
      for (final e in source.entries)
        if (e.key.isNotEmpty)
          {
            'label': e.key,
            'count': e.value,
            'pct': double.parse((e.value / total * 100).toStringAsFixed(1)),
          },
    ];
    // 표시문구는 원문만 쓴다(비교용 hex 키가 화면에 나오지 않게, Sol 3차 낮음2).
    final label = LocalDbService.clusterLabelFromKeyStats(keyCounts, {
      for (final key in keyCounts.keys)
        key: (keyDisplays[key]?.isNotEmpty ?? false)
            ? keyDisplays[key]!
            : keyTexts[key] ?? '',
    });
    return {
      // 단일좌표 키는 AVG 합산의 끝자리 오차 없이 저장값을 보존한다.
      'lat': multipleAddresses ? latSum / total : minLat,
      'lng': multipleAddresses ? lngSum / total : minLng,
      'total': total,
      'cluster': multipleAddresses,
      // 칸에 묶인 신고들의 원좌표 범위. 지도 첫 화면을 평균 위치가 아니라 이 범위에 맞춘다.
      'min_lat': minLat,
      'max_lat': maxLat,
      'min_lng': minLng,
      'max_lng': maxLng,
      'address': label.address,
      'address_count': label.addressCount,
      'region': label.region,
      'status_breakdown': series(statuses),
      'disposition_breakdown': series(dispositions),
      'category_breakdown': series(categories),
      'agency_breakdown': [
        for (final e in agencies.entries)
          {
            'agency_key': e.key,
            'name': agencyNames[e.key],
            'count': e.value,
            'pct': double.parse((e.value / total * 100).toStringAsFixed(1)),
          },
      ],
    };
  }
}
