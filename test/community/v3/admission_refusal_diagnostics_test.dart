import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/authorized_sql.dart' as auth;
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/product_authority.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';

import '../auth/auth_fence_fixture.dart';

class _Units implements AuthBusinessUnitProvider {
  _Units(this.fixture);
  final FenceFixture fixture;
  @override
  Future<T> withUnit<T>(
    String dbUuid,
    Future<T> Function(AuthExecutionContext) body,
  ) => AuthExecutionContext.run(fixture.native, body);
}

class _Reader implements auth.AuthSessionReader {
  @override
  Future<auth.AuthSessionIdentity?> readIdentity() async =>
      const auth.AuthSessionIdentity(owner: 'A', loginInstance: 'A-1');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture f;
  final lines = <String>[];

  setUp(() async {
    f = FenceFixture();
    await f.open();
    await f.store.setMeta('local_dataset_id', 'local');
    await f.store.setContext({
      'dataset_key': 'd' * 64,
      'contributor_fingerprint': sha256
          .convert(utf8.encode('sr-community-account|v1|A'))
          .toString()
          .substring(0, 32),
      'connection_id': 'connection',
      'consent_grant_id': 'grant',
      'writer_epoch': 1,
      'policy_version': 'policy',
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
    });
    AuthCommitFenceBindings.businessUnits = _Units(f);
    SyncOperationAdmission.ownershipSessionsForTest = _Reader();
    lines.clear();
    RuntimeDiagnostics.resetUploadStallsForTest();
    RuntimeDiagnostics.resetParticipationForTest();
    RuntimeDiagnostics.enabled = true;
    RuntimeDiagnostics.sink = lines.add;
  });

  tearDown(() async {
    RuntimeDiagnostics.sink = null;
    RuntimeDiagnostics.enabled = true;
    AuthCommitFenceBindings.businessUnits = null;
    SyncOperationAdmission.ownershipSessionsForTest = null;
    await f.close();
  });

  Map<String, Object?> refusal() {
    final matching = lines
        .where(
          (line) =>
              line.contains('"code":"normal_admission_busy"') &&
              line.contains('"phase":"v3Admission"'),
        )
        .toList();
    expect(matching, hasLength(1));
    return (jsonDecode(matching.single.substring('SR_U2 '.length)) as Map)
        .cast<String, Object?>();
  }

  Future<T> run<T>(Future<T> Function(NormalProductAuthority) body) =>
      NormalProductAuthority.run(
        store: f.store,
        owner: 'A',
        readSession: f.readSession,
        isSharingActive: () async => true,
        body: body,
      );

  final busy = isA<V3Failure>().having(
    (error) => error.code,
    'code',
    'normal_admission_busy',
  );

  test(
    'a detached attempt names an in-process collector as the busy holder',
    () async {
      await SyncOperationAdmission.runPersonal(
        () => SyncOperationAdmission.runDetached(
          () => expectLater(run<void>((_) async {}), throwsA(busy)),
        ),
        null,
        openStore: () async => f.store,
      );

      final row = refusal();
      expect(row['refusal'], 'activeOwner');
      expect(row['holder_entry'], 'collection');
      expect(row['holder_short_sql'], isFalse);
      expect(row.containsKey('holder_dead'), isFalse);
      // No lease owner identifier, uuid or account text enters the line.
      final encoded = lines.join('\n');
      expect(
        RegExp(
          r'\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b',
        ).hasMatch(encoded),
        isFalse,
      );
      expect(encoded, isNot(contains('collection-owner')));
    },
  );

  test('a live personal_sync lease names the shared SQLite holder', () async {
    await f.store.acquireLease(
      'personal_sync',
      'collection-owner',
      const Duration(minutes: 5),
    );

    await expectLater(run<void>((_) async {}), throwsA(busy));

    final row = refusal();
    expect(row['refusal'], 'personalSyncLease');
    expect(row['holder_entry'], 'unknown');
    expect(row['holder_short_sql'], isFalse);
    expect(row['holder_dead'], isFalse);
    expect(lines.join('\n'), isNot(contains('collection-owner')));
  });

  test('a concurrent SQL request of the same writer names itself', () async {
    await run((writer) async {
      final first = writer.atomic((_) async => 1);
      await expectLater(writer.atomic((_) async => 2), throwsA(busy));
      expect(await first, 1);
    });

    final row = refusal();
    expect(row['refusal'], 'concurrentSql');
    expect(row['holder_entry'], 'sharedWork');
    expect(row.containsKey('holder_dead'), isFalse);
  });

  test('a collector owner change yields with the holder named', () async {
    await SyncOperationAdmission.runPersonal(
      () async {
        final result = await SyncOperationAdmission.runAccountChange<int>(
          (_) async => 1,
          0,
          refreshScope: () async {},
          checkMemory: () {},
          openStore: () async => f.store,
        );
        expect(result, 0);
      },
      null,
      openStore: () async => f.store,
    );

    final matching = lines
        .where((line) => line.contains('"event":"admission"'))
        .toList();
    expect(matching, hasLength(1));
    final row = (jsonDecode(matching.single.substring('SR_U2 '.length)) as Map)
        .cast<String, Object?>();
    expect(row['code'], 'normal_admission_busy');
    expect(row['refusal'], 'sameZoneOwner');
    expect(row['holder_entry'], 'collection');
  });
}
