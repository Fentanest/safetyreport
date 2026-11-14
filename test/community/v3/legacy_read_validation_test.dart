import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/v3/legacy_outbox.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/client.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late Database db;
  late LegacyOutbox normal;
  setUp(() async {
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('legacy-read-');
    db = await databaseFactoryFfi.openDatabase('${dir.path}/original.db');
    await db.execute(
      'CREATE TABLE legacy_outbox_handoff(origin TEXT PRIMARY KEY,value TEXT)',
    );
    normal = LegacyOutbox(
      db: db,
      scope: LegacyScope(
        owner: 'original-owner',
        dataset: 'original-dataset',
        local: 'original-local',
        fingerprint: 'original-fingerprint',
        binding: {
          'connection_id': 'original-connection',
          'consent_grant_id': 'original-grant',
          'writer_epoch': 7,
        },
      ),
      current: (_) async => true,
      sqlState: (tx, scope) => SqlV3State.readOnly(tx, scope),
    );
  });
  tearDown(() async {
    await db.close();
    await dir.delete(recursive: true);
  });
  test(
    'normal H read and pure original decoder preserve format result/error and SQL bytes',
    () async {
      for (final version in [1, 2]) {
        final raw = jsonEncode({
          'format_version': version,
          'origin': 'original',
          'stage': 'sealed_history',
          'proof': {'original': 'retained'},
        });
        await db.insert('legacy_outbox_handoff', {
          'origin': 'original',
          'value': raw,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        final before = await File('${dir.path}/original.db').readAsBytes(),
            changes = (await db.rawQuery(
              'SELECT total_changes() n',
            )).single['n'];
        if (version == 1) {
          expect(
            await normal.handoff(db, 'original'),
            readLegacyOwnedMetadata(raw),
          );
          expect(readLegacyOwnedMetadata(raw)['proof'], {
            'original': 'retained',
          });
        } else {
          final expected = isA<V3Failure>()
              .having(
                (e) => e.code,
                'original error',
                'legacy_format_unavailable',
              )
              .having((e) => e.retryable, 'original retryable', true);
          expect(() => readLegacyOwnedMetadata(raw), throwsA(expected));
          await expectLater(normal.handoff(db, 'original'), throwsA(expected));
        }
        expect(
          (await db.rawQuery('SELECT total_changes() n')).single['n'],
          changes,
        );
        expect(await File('${dir.path}/original.db').readAsBytes(), before);
        expect((await db.query('legacy_outbox_handoff')).single['value'], raw);
      }
      await db.update('legacy_outbox_handoff', {'value': '{'});
      expect(() => readLegacyOwnedMetadata('{'), throwsFormatException);
      await expectLater(normal.handoff(db, 'original'), throwsFormatException);
    },
  );
}
