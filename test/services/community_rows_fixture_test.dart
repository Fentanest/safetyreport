// D274 I0-5 (B′) contract fixture, Dart side: for each case of
// packages/app_file_storage/test/fixtures/community_rows_envelope_v1.json, the rows sqflite reads directly from the
// same DB equal the fixture envelopes after Dart unwraps them (TransferEvidence.communityRowsOf). The Kotlin side
// (CommunityRowsTest) asserts the native read produces the same envelopes. One interpreter: the authority rows are
// then read by AuthCommitFence.authorityFromRows either way.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/transfer_intake.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  final fixture =
      jsonDecode(
            File(
              'packages/app_file_storage/test/fixtures/community_rows_envelope_v1.json',
            ).readAsStringSync(),
          )
          as Map<String, Object?>;
  sqfliteFfiInit();

  for (final c in (fixture['cases'] as List).cast<Map<String, Object?>>()) {
    test('${c['name']}: sqflite rows = unwrapped fixture envelopes', () async {
      final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      addTearDown(db.close);
      for (final sql in (c['sql'] as List).cast<String>()) {
        await db.execute(sql);
      }
      final rows = TransferEvidence.communityRowsOf({
        'communityRows': c['expected'],
      });
      expect(rows.state, TransferRead.present, reason: 'fixture parses');
      final table = (await db.rawQuery(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name='auth_authority'",
      )).isNotEmpty;
      expect(rows.authorityTable, table);
      final authority = table
          ? await db.query('auth_authority', where: 'id=1')
          : const <Map<String, Object?>>[];
      expect(rows.authority, authority);
      for (var i = 0; i < authority.length; i++) {
        for (final k in authority[i].keys) {
          expect(
            rows.authority![i][k].runtimeType,
            authority[i][k].runtimeType,
            reason: '$k type',
          );
        }
      }
      int byKey(Map<String, Object?> a, Map<String, Object?> b) =>
          (a['key'] as String).compareTo(b['key'] as String);
      final deletion = [
        ...await db.rawQuery(
          "SELECT key, value FROM meta WHERE substr(key,1,17)='deletion_pending:'",
        ),
      ]..sort(byKey);
      expect([...rows.deletionPending!]..sort(byKey), deletion);
      final receipt = await db.rawQuery(
        "SELECT value FROM meta WHERE key='creation_receipt'",
      );
      expect(rows.creationReceipt, [for (final r in receipt) r['value']]);
    });
  }
}
