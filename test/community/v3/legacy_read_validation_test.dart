import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/v3/legacy_outbox.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'upload_test.dart' as fixture;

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
  test(
    'original full/compact raw proof preserves hash/body/client-observation distinctions and source bytes',
    () {
      final input = fixture.input('original-source');
      final raw = jsonEncode(input);
      final expected = {
        'raw_sha256': (input['raw'] as Map)['sha256'],
        'supplement_sha256': input['supplement_sha256'],
      };
      expect(readLegacyContentEvidence({'raw_event_json': raw}), expected);
      expect(jsonEncode(input), raw);
      expect(
        readLegacyContentEvidence({
          'raw_event_json': jsonEncode({
            ...input,
            'raw': {...(input['raw'] as Map), 'body': 'tampered'},
          }),
        }),
        isNull,
      );
      expect(
        readLegacyContentEvidence({
          'raw_event_json': jsonEncode({
            ...input,
            'supplement_sha256': '0' * 64,
          }),
        }),
        isNull,
      );
      expect(
        readLegacyContentEvidence({
          'raw_event_json': jsonEncode({
            ...input,
            'client_observation': {'legacy_only': true},
          }),
        }),
        isNull,
      );
      final compact = jsonEncode({
        'compact': true,
        'raw': {'sha256': expected['raw_sha256']},
        'supplement_sha256': expected['supplement_sha256'],
      });
      expect(readLegacyContentEvidence({'raw_event_json': compact}), expected);
      for (final malformed in ['{', '{}', '{"raw":[]}']) {
        expect(
          readLegacyContentEvidence({'raw_event_json': malformed}),
          isNull,
        );
      }
    },
  );
  test(
    'original proof requires owner, grant, local DB, journal revision and exact content; origin key is unchanged by mutable policy',
    () {
      final content = {'raw_sha256': 'a' * 64, 'supplement_sha256': 'b' * 64};
      final row = {
        'dataset_key': 'dataset',
        'local_dataset_id': 'local',
        'contributor_fingerprint': 'fp',
        'event_id': 'journal',
        'source_revision': 7,
        'source_report_id': 'source',
        'connection_id': 'connection',
        'consent_grant_id': 'grant',
        'writer_epoch': 3,
      };
      final proof = {
        'owner': 'owner',
        ...row,
        'journal_event_id': 'journal',
        'journal_revision': 7,
        ...content,
        'witness_ref': 'observation:original',
      };
      bool check(Map candidate) => legacyOriginalProofMatches(
        owner: 'owner',
        row: row,
        proof: candidate,
        content: content,
      );
      expect(check(proof), true);
      for (final key in [
        'owner',
        'dataset_key',
        'local_dataset_id',
        'contributor_fingerprint',
        'journal_event_id',
        'journal_revision',
        'source_report_id',
        'connection_id',
        'consent_grant_id',
        'writer_epoch',
        'raw_sha256',
        'supplement_sha256',
        'witness_ref',
      ]) {
        expect(check({...proof, key: null}), false, reason: key);
      }
      expect(
        legacyOriginalOriginKey({...proof, 'blocked_reason': 'new-policy'}),
        legacyOriginalOriginKey(proof),
      );
      expect(
        legacyOriginalOriginKey({...proof, 'journal_revision': 8}),
        isNot(legacyOriginalOriginKey(proof)),
      );
      expect(
        legacyOriginalOriginKey({...proof, 'consent_grant_id': 'other'}),
        isNot(legacyOriginalOriginKey(proof)),
      );
    },
  );
  test(
    'normal reservations and pure H metadata preserve all three stages, format error and no index migration',
    () async {
      const item = 'actual-item';
      final scope = normal.scope.stateScope;
      for (final stage in ['reserved', 'event_bound', 'sealed_history']) {
        final raw = jsonEncode({
          'format_version': 1,
          'storage_scope': scope,
          'item_id': item,
          'stage': stage,
        });
        await db.insert('legacy_outbox_handoff', {
          'origin': 'original',
          'value': raw,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        final before = await File('${dir.path}/original.db').readAsBytes();
        final pure = readLegacyHandoffMetadata(
          raw,
          expectedStorageScope: scope,
          itemIds: [item],
        );
        expect(pure['stage'], stage);
        final normalRows = await db.transaction(
          (tx) => LegacyOutbox.reservationsFor(SqlV3State.readOnly(tx, scope), [
            item,
          ], allowMigration: false),
        );
        expect(normalRows.keys, stage == 'reserved' ? ['original'] : isEmpty);
        expect(await File('${dir.path}/original.db').readAsBytes(), before);
        expect(
          await db.rawQuery(
            "SELECT 1 FROM sqlite_master WHERE name='legacy_outbox_handoff_items'",
          ),
          isEmpty,
        );
      }
      final future = jsonEncode({
        'format_version': 2,
        'storage_scope': scope,
        'item_id': item,
        'stage': 'reserved',
      });
      await db.update('legacy_outbox_handoff', {'value': future});
      final error = isA<V3Failure>().having(
        (e) => e.code,
        'original error',
        'legacy_format_unavailable',
      );
      expect(
        () => readLegacyHandoffMetadata(
          future,
          expectedStorageScope: scope,
          itemIds: [item],
        ),
        throwsA(error),
      );
      await expectLater(
        db.transaction(
          (tx) => LegacyOutbox.reservationsFor(SqlV3State.readOnly(tx, scope), [
            item,
          ], allowMigration: false),
        ),
        throwsA(error),
      );
      final supported = jsonEncode({
        'format_version': 1,
        'storage_scope': scope,
        'item_id': item,
        'stage': 'reserved',
      });
      expect(
        () => readLegacyHandoffMetadata(
          supported,
          expectedStorageScope: 'foreign',
          itemIds: [item],
        ),
        throwsA(error),
      );
      expect(
        () => readLegacyHandoffMetadata(
          supported,
          expectedStorageScope: scope,
          itemIds: ['foreign'],
        ),
        throwsA(error),
      );
    },
  );
  test(
    'original H event crosswalk compares immutable journal, content and binding values',
    () {
      final proof = {
        'journal_event_id': 'old-journal',
        'journal_revision': 7,
        'source_report_id': 'source',
        'raw_sha256': 'a' * 64,
        'supplement_sha256': 'b' * 64,
        'connection_id': 'old-C',
        'consent_grant_id': 'old-G',
        'writer_epoch': 3,
      };
      final event = {
        'source_report_id': 'source',
        'raw': {'sha256': 'a' * 64},
        'supplement_sha256': 'b' * 64,
      };
      final observation = {
        'journal_event_id': 'old-journal',
        'journal_revision': 7,
        'binding': {
          'connection_id': 'old-C',
          'consent_grant_id': 'old-G',
          'writer_epoch': 3,
        },
      };
      expect(
        legacyHandoffObservationMatches(
          observation: observation,
          event: event,
          proof: proof,
        ),
        true,
      );
      expect(
        legacyHandoffObservationMatches(
          observation: null,
          event: event,
          proof: proof,
        ),
        false,
      );
      for (final key in proof.keys) {
        expect(
          legacyHandoffObservationMatches(
            observation: observation,
            event: event,
            proof: {...proof, key: null},
          ),
          false,
          reason: key,
        );
      }
    },
  );
}
