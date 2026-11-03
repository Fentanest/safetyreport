import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/ownership/support_summary.dart';
import 'package:safetyreport/community/ownership/support_export.dart';

const inquiry = 'OB1-ABCDEFGHIJKLMNOPQRSTUVWXYZ';
Map<String, Object?> summary() => {
  'export_schema': 1,
  'inquiry_id': inquiry,
  'app_version': '2.7.0+203',
  'blocked_at': '2026-11-03T08:00:00Z',
  'exported_at': '2026-11-03T08:05:00Z',
  'evidence': [
    {
      'report_number_hint': 'SPP-******-******12',
      'report_day': '2026-10-30',
      'district': {'sido': '제주특별자치도', 'sigungu': '제주시'},
      'content_fingerprint': '0123456789abcdef',
    },
  ],
};
Map<String, Object?> blocked() => {
  'state': 'blocked',
  'reason': 'ownership_conflict',
  'inquiry_id': inquiry,
  'revision': '7',
  'blocked_at': '2026-11-03T08:00:00Z',
};

void main() {
  test('pinned export DTO, selected fields and compact D80 encoding', () {
    final dto = OwnershipSupportSummary.parse(summary());
    final link = OwnershipInquiryLink.fromSummary(dto);
    expect(link.uri.host, 'github.com');
    expect(link.uri.path, '/Fentanest/safetyreport-mobile/issues/new');
    expect(link.uri.queryParameters['template'], 'ownership-conflict.yml');
    expect(link.uri.queryParameters['inquiry-id'], inquiry);
    expect(link.uri.queryParameters['app-version'], '2.7.0+203');
    expect(link.uri.queryParameters['masked-summary'], dto.compactJson);
    expect(link.uri.toString(), contains('%7B'));
    expect(link.uri.toString(), isNot(contains('%257B')));
    expect(dto.compactJson, isNot(contains('\n')));
    expect(utf8.encode(dto.compactJson).length, lessThanOrEqualTo(32768));
    final removed = dto.selected({
      0: {'report_day', 'district'},
    }, excluded: {});
    expect((removed.toJson()['evidence'] as List).single, {
      'report_number_hint': 'SPP-******-******12',
      'content_fingerprint': '0123456789abcdef',
    });
    expect(dto.selected({}, excluded: {0}).evidence, isEmpty);
  });
  test(
    'D80 7000/7001 exact encoded-value boundary and URI fallback wiring',
    () {
      expect(ownershipSummaryFitsQuery('x' * 7000), isTrue);
      expect(ownershipSummaryFitsQuery('x' * 7001), isFalse);
      final dto = OwnershipSupportSummary.parse(summary());
      final length = Uri.encodeQueryComponent(dto.compactJson).length;
      expect(
        length,
        greaterThan(dto.compactJson.length),
      ); // Korean expands in URL.
      expect(
        OwnershipInquiryLink.fromSummary(dto, budget: length).fileFallback,
        isFalse,
      );
      final overflow = OwnershipInquiryLink.fromSummary(
        dto,
        budget: length - 1,
      );
      expect(overflow.fileFallback, isTrue);
      expect(
        overflow.uri.queryParameters.containsKey('masked-summary'),
        isFalse,
      );
      expect(overflow.uri.queryParameters['inquiry-id'], inquiry);
      expect(OwnershipInquiryLink.fallbackText, '양식의 요약 파일 첨부 칸에 첨부');
    },
  );
  for (final key in [
    'vehicle',
    'lat',
    'lng',
    'photo_url',
    'source_report_key',
    'account_id',
    'dataset_key',
    'token',
    'raw_content',
  ]) {
    test('unknown/canary $key never reaches file or URL', () {
      final value = summary()..[key] = 'CANARY-12가3456-37.123456-secret';
      expect(() => OwnershipSupportSummary.parse(value), throwsFormatException);
      final item = (summary()['evidence'] as List).single as Map;
      final modified = summary()
        ..['evidence'] = [
          {...item, key: 'CANARY-12가3456'},
        ];
      expect(
        () => OwnershipSupportSummary.parse(modified),
        throwsFormatException,
      );
    });
  }
  test(
    'reject raw full number, address/plate in district, timestamp day, raw hash, oversize',
    () {
      for (final row in [
        {'report_number_hint': 'SPP-202611-12345678'},
        {'report_day': '2026-10-30T12:34:56Z'},
        {'report_day': '2026-02-30'},
        {
          'district': {'sido': '서울특별시', 'sigungu': '중구 세종대로 123'},
        },
        {
          'district': {'sido': '12가3456', 'sigungu': '중구'},
        },
        {
          'district': {'sido': '서울특별시', 'sigungu': '중구', 'address': 'CANARY'},
        },
        {'content_fingerprint': 'a' * 64},
      ]) {
        expect(
          () => OwnershipSupportSummary.parse(summary()..['evidence'] = [row]),
          throwsFormatException,
        );
      }
      expect(
        () => OwnershipSupportSummary.parse(
          summary()..['evidence'] = List.filled(4, {}),
        ),
        throwsFormatException,
      );
      expect(
        () => OwnershipSupportSummary.parse(summary()..['raw'] = 'x' * 32768),
        throwsFormatException,
      );
    },
  );
  test(
    'closed transport response binding and no support-response unlock shortcut',
    () {
      final response = {
        'protocol': 3,
        'ownership_block_version': 1,
        'account_upload': blocked(),
        'summary': summary(),
      };
      expect(
        OwnershipSupportResponse.parse(
          response,
          inquiryId: inquiry,
          appVersion: '2.7.0+203',
        ).summary,
        isNotNull,
      );
      expect(
        () => OwnershipSupportResponse.parse(
          {...response, 'owner_id': 'CANARY'},
          inquiryId: inquiry,
          appVersion: '2.7.0+203',
        ),
        throwsFormatException,
      );
      expect(
        () => OwnershipSupportResponse.parse(
          response,
          inquiryId: 'OB1-${'A' * 26}',
          appVersion: '2.7.0+203',
        ),
        throwsFormatException,
      );
      expect(
        () => OwnershipSupportResponse.parse(
          response,
          inquiryId: inquiry,
          appVersion: '9.9.9',
        ),
        throwsFormatException,
      );
    },
  );
  test(
    'cache export cleanup on success, cancellation/error, and 24h startup',
    () async {
      final cache = await Directory.systemTemp.createTemp(
        'ownership-export-test-',
      );
      try {
        final exporter = OwnershipSupportExport(cache: () async => cache);
        final dto = OwnershipSupportSummary.parse(summary());
        String? file;
        await exporter.withFile(dto, (f) async {
          file = f.path;
          expect(f.uri.pathSegments.last, 'ownership-support-$inquiry.json');
          expect(jsonDecode(await f.readAsString()), dto.toJson());
        });
        expect(await File(file!).exists(), isFalse);
        await expectLater(
          exporter.withFile(
            dto,
            (_) async => throw StateError('share cancelled'),
          ),
          throwsStateError,
        );
        final root = Directory('${cache.path}/ownership-support');
        expect(await root.list().length, 0);
        final stale = await Directory('${root.path}/old').create();
        final kept = await Directory('${root.path}/fresh').create();
        // Directory mtimes are portable via touch (fixture only).
        await Process.run('touch', ['-d', '2 days ago', stale.path]);
        await exporter.cleanup();
        expect(await stale.exists(), isFalse);
        expect(await kept.exists(), isTrue);
      } finally {
        await cache.delete(recursive: true);
      }
    },
  );
}
