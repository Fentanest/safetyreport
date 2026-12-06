import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void _verifyManifest(String contractDir) {
  final manifest = File(p.join(contractDir, 'MANIFEST.sha256'));
  expect(manifest.existsSync(), isTrue, reason: manifest.path);
  final lines = manifest
      .readAsLinesSync()
      .where((line) => line.trim().isNotEmpty)
      .toList();
  expect(lines, isNotEmpty);
  for (final line in lines) {
    final match = RegExp(r'^([0-9a-f]{64})  (.+)$').firstMatch(line);
    expect(match, isNotNull, reason: 'bad line: $line');
    final expected = match!.group(1)!;
    final relative = match.group(2)!;
    final file = File(p.join(contractDir, p.normalize(relative)));
    expect(file.existsSync(), isTrue, reason: file.path);
    expect(
      sha256.convert(file.readAsBytesSync()).toString(),
      expected,
      reason: file.path,
    );
  }
}

void main() {
  test('community-restore-v1 is byte-identical to the contract manifest', () {
    _verifyManifest('contracts/community-restore-v1');
  });

  test('community-ingest-v3 retention and manifest match the 2A sources', () {
    _verifyManifest('contracts/community-ingest-v3');
    final retention = File(
      'contracts/community-ingest-v3/retention.md',
    ).readAsStringSync();
    expect(retention, contains('본인 소유 신고 원문'));
    expect(retention, contains('동의를 유지하는 동안 보관'));
  });

  test('the restore contract keeps the closed error vocabulary', () {
    final errors =
        jsonDecode(File('contracts/community-restore-v1/errors.json').readAsStringSync())
            as Map;
    expect(
      errors.keys,
      containsAll([
        'invalid_request',
        'invalid_cursor',
        'auth_required',
        'kakao_required',
        'account_unavailable',
        'origin_forbidden',
        'dataset_mismatch',
        'rate_limited',
        'purge_in_progress',
        'service_unavailable',
      ]),
    );
    final request =
        jsonDecode(File('contracts/community-restore-v1/request.schema.json').readAsStringSync())
            as Map;
    expect(request['additionalProperties'], isFalse);
  });
}
