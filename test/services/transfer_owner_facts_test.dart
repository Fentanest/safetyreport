import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/creation_scope_record.dart';
import 'package:safetyreport/community/installation_identity_port.dart';
import 'package:safetyreport/services/transfer_intake.dart';
import 'package:safetyreport/services/transfer_owner_facts.dart';

const _oldPhone = '11111111-2222-4333-8444-555555555555';
const _thisPhone = '66666666-7777-4888-9999-aaaaaaaaaaaa';

String receiptV2({String? installationId = _oldPhone}) => jsonEncode({
  'v': 2,
  'creator': 'app',
  'operation': 'genesis',
  'created_at': '2026-11-01T00:00:00Z',
  'creationOperationId': 'op-1',
  'installationId': installationId,
  'dbUuid': '0f8fad5b-d9cb-469f-a165-70867728950e',
  'logicalStore': '/data/databases/community.db',
  'phase': 'active',
  'revision': 1,
  'activation': null,
});

/// A decoded OWNER creation record (CreationScopeRecord.decode shape) with the same identity as [receiptV2].
Map<String, Object?> record({
  String op = 'op-1',
  String db = '0f8fad5b-d9cb-469f-a165-70867728950e',
  String store = '/data/databases/community.db',
  String? installationId = _oldPhone,
  String phase = 'ACTIVATING',
  int revision = 2,
}) => CreationScopeRecord.decode(
  CreationScopeRecord.encode(
    creationOperationId: op,
    logicalStore: store,
    stage: 'stage',
    dbUuid: db,
    creator: 'app',
    operation: 'genesis',
    installationId: installationId,
    phase: phase,
    revision: revision,
  ),
)!;

const receiptV1 =
    '{"v":1,"creator":"app","operation":"genesis","created_at":"2026-01-01T00:00:00Z"}';

TransferCreationReceipt rows(List<Object?> receipts) =>
    TransferCreationReceipt(TransferRead.present, receipts);

void main() {
  group('C row (Dart, F1 + review definition)', () {
    Future<TransferRead> crow(
      TransferCreationReceipt r, {
      InstallationIdentityRead id = const InstallationIdentityAbsent(),
      CreationRecordRead record = const CreationRecordAbsent(),
      List<String>? calls,
    }) => cRowMismatchFrom(
      r,
      installation: () async {
        calls?.add('id');
        return id;
      },
      creationRecord: () async {
        calls?.add('record');
        return record;
      },
    );

    test(
      'no community.db or no receipt (2.7.5 DB) → absent without other reads',
      () async {
        final calls = <String>[];
        expect(
          await crow(
            const TransferCreationReceipt(TransferRead.absent, null),
            calls: calls,
          ),
          TransferRead.absent,
        );
        expect(await crow(rows(const []), calls: calls), TransferRead.absent);
        expect(calls, isEmpty);
      },
    );

    test(
      'unreadable rows, several receipt rows, malformed or v1 receipt → unreadable',
      () async {
        expect(
          await crow(
            const TransferCreationReceipt(TransferRead.unreadable, null),
          ),
          TransferRead.unreadable,
        );
        expect(
          await crow(rows([receiptV2(), receiptV2()])),
          TransferRead.unreadable,
        );
        for (final bad in <Object?>['', 'x', 7, null, receiptV1]) {
          expect(
            await crow(rows([bad])),
            TransferRead.unreadable,
            reason: '$bad',
          );
        }
        expect(
          await crow(rows([receiptV2(installationId: null)])),
          TransferRead.unreadable,
        );
      },
    );

    test(
      'current ID present: same → absent (record not needed), different → present',
      () async {
        final calls = <String>[];
        expect(
          await crow(
            rows([receiptV2()]),
            id: const InstallationIdentityPresent(_oldPhone),
            calls: calls,
          ),
          TransferRead.absent,
        );
        expect(calls, ['id']);
        expect(
          await crow(
            rows([receiptV2()]),
            id: const InstallationIdentityPresent(_thisPhone),
          ),
          TransferRead.present,
        );
      },
    );

    test(
      'current ID strictly absent: record absent → present (positive proof), otherwise not proven',
      () async {
        expect(await crow(rows([receiptV2()])), TransferRead.present);
        expect(
          await crow(
            rows([receiptV2()]),
            record: const CreationRecordUnreadable(),
          ),
          TransferRead.unreadable,
        );
        for (final id in const [
          InstallationIdentityUnreadable(),
          InstallationIdentityUnavailable(),
        ]) {
          expect(
            await crow(rows([receiptV2()]), id: id),
            TransferRead.unreadable,
          );
        }
      },
    );
  });
  group('C row: current ID absent + record present (총괄 결정 [D274-R2-CROW])', () {
    Future<TransferRead> crow(Map<String, Object?> r) => cRowMismatchFrom(
      rows([receiptV2()]),
      installation: () async => const InstallationIdentityAbsent(),
      creationRecord: () async => CreationRecordPresent(r),
    );

    test(
      '(1) same identity, record ACTIVATING vs receipt PREPARED → absent (phase/revision never compared)',
      () async {
        // receiptV2 phase 'active', revision 1; the record moved on (ACTIVATING, revision 2): a normal interrupted window.
        expect(await crow(record()), TransferRead.absent);
        expect(
          await crow(record(phase: 'ACTIVATED', revision: 9)),
          TransferRead.absent,
        );
      },
    );

    test('(2) a different creation op, D or logical store → present', () async {
      expect(await crow(record(op: 'op-2')), TransferRead.present);
      expect(
        await crow(record(db: '7c9e6679-7425-40de-944b-e07fc1f90ae7')),
        TransferRead.present,
      );
      expect(
        await crow(record(store: '/data/other/community.db')),
        TransferRead.present,
      );
    });

    test(
      '(3) record installation ID ≠ receipt installation ID → present',
      () async {
        expect(
          await crow(record(installationId: _thisPhone)),
          TransferRead.present,
        );
      },
    );

    test(
      '(4) malformed record or a record without an installation ID → unreadable',
      () async {
        expect(
          await crow(record(installationId: null)),
          TransferRead.unreadable,
        );
        expect(
          await cRowMismatchFrom(
            rows([receiptV2()]),
            installation: () async => const InstallationIdentityAbsent(),
            creationRecord: () async => const CreationRecordUnreadable(),
          ),
          TransferRead.unreadable,
        );
      },
    );

    test(
      'record read: strict decode, tmp/bak only → unreadable, nothing → absent',
      () async {
        final dir = Directory.systemTemp.createTempSync('crow_record');
        addTearDown(() => dir.deleteSync(recursive: true));
        final db = '${dir.path}/databases/community.db';
        Directory('${dir.path}/databases').createSync();
        final scope = '${dir.path}/scope';
        Directory(scope).createSync();
        expect(
          await creationRecordRead(db, scopeRoot: scope),
          isA<CreationRecordAbsent>(),
        );
        final canonical = await CreationScopeRecord.canonicalize(db);
        final file = await CreationScopeRecord.fileFor(
          canonical,
          scopeRoot: scope,
        );
        final key = CreationScopeRecord.keyFor(canonical);
        File(
          '$scope/${CreationScopeRecord.tmpName(key)}',
        ).writeAsStringSync('x');
        expect(
          await creationRecordRead(db, scopeRoot: scope),
          isA<CreationRecordUnreadable>(),
        );
        File('$scope/${CreationScopeRecord.tmpName(key)}').deleteSync();
        final backup = File('$scope/${CreationScopeRecord.bakName(key)}')
          ..writeAsStringSync('x');
        expect(
          await creationRecordRead(db, scopeRoot: scope),
          isA<CreationRecordUnreadable>(),
        );
        backup.deleteSync();
        file.writeAsStringSync('{"format":1}');
        expect(
          await creationRecordRead(db, scopeRoot: scope),
          isA<CreationRecordUnreadable>(),
        );
        file.writeAsStringSync(
          CreationScopeRecord.encode(
            creationOperationId: 'op-1',
            logicalStore: canonical,
            stage: 's',
            dbUuid: 'd',
            creator: 'app',
            operation: 'genesis',
            installationId: _oldPhone,
          ),
        );
        final read = await creationRecordRead(db, scopeRoot: scope);
        expect(
          (read as CreationRecordPresent).record['installationId'],
          _oldPhone,
        );
      },
    );
  });
}
