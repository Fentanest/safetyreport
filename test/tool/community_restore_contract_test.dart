import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/restore_token_holder.dart';
import 'package:safetyreport/services/server_restore_client.dart';
import 'package:safetyreport/services/server_restore_service.dart';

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

  test(
    'the corrupt-hash-mismatch vector is rejected as restore_payload_corrupt',
    () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      final dir = Directory.systemTemp.createTempSync('restore_contract_');
      await databaseFactory.setDatabasesPath(dir.path);
      SharedPreferences.setMockInitialValues({});
      try {
        await LocalDbService.db;
        final vector = File(
          'contracts/community-restore-v1/vectors/corrupt-hash-mismatch.json',
        ).readAsStringSync();
        final vectorBody = jsonDecode(vector) as Map;
        expect(vectorBody['items'], hasLength(1),
            reason: 'the vector must carry the tampered item');
        final service = ServerRestoreService(
          client: ServerRestoreClient(
            origin: Uri.parse('https://example.test'),
            client: MockClient(
              (_) async => http.Response(
                vector,
                200,
                headers: {'content-type': 'application/json'},
              ),
            ),
          ),
          communityDbPath: () async => p.join(dir.path, 'community.db'),
        );
        await expectLater(
          service.restore(
            mode: ServerRestoreMode.fresh,
            datasetKey:
                '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
            idToken: RestoreTokenHolder()..put('id-token-1'),
            memberId: '910001',
          ),
          throwsA(
            isA<ServerRestoreFailure>().having(
              (e) => e.code,
              'code',
              'restore_payload_corrupt',
            ),
          ),
        );
        // 변조된 원문은 스테이징에도 쓰이지 않고, 살아 있는 개인 DB·완료 요약도 그대로다.
        expect(await (await LocalDbService.db).query('reports'), isEmpty);
        final summary = await (await LocalDbService.db).query(
          'sync_meta',
          where: 'key=?',
          whereArgs: [ServerRestoreService.summaryMetaKey],
        );
        expect(summary, isEmpty);
      } finally {
        await LocalDbService.closeDb();
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      }
    },
  );
}
