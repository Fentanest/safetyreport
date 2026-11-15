// 동기화 잠금(personal_sync) 5분과 거절 안내 문구(2026-10-25 사용자 결정, 통합 계획 4-6절).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();

  late Directory dir;
  late CommunityStore store;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('sync_lease_');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', 
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
  });

  tearDown(() async {
    await store.db.close();
    await dir.delete(recursive: true);
  });

  test('lease lasts 5 minutes', () {
    expect(SyncOperationAdmission.leaseDuration, const Duration(minutes: 5));
  });

  test('no lease → no remaining time', () async {
    expect(
      await SyncOperationAdmission.busyRemaining(openStore: () async => store),
      isNull,
    );
  });

  test('held lease reports remaining time within 5 minutes', () async {
    expect(
      await store.acquireLease(
        'personal_sync',
        'other-owner',
        SyncOperationAdmission.leaseDuration,
      ),
      isTrue,
    );
    final left = await SyncOperationAdmission.busyRemaining(
      openStore: () async => store,
    );
    expect(left, isNotNull);
    expect(left! > const Duration(minutes: 4), isTrue);
    expect(left <= const Duration(minutes: 5), isTrue);
  });

  test('expired lease reports nothing and can be taken again', () async {
    await store.db.insert('leases', {
      'name': 'personal_sync',
      'owner': 'crashed-owner',
      'until': DateTime.now()
          .subtract(const Duration(seconds: 1))
          .toUtc()
          .toIso8601String(),
    });
    expect(
      await SyncOperationAdmission.busyRemaining(openStore: () async => store),
      isNull,
    );
    expect(
      await store.acquireLease(
        'personal_sync',
        'next-owner',
        SyncOperationAdmission.leaseDuration,
      ),
      isTrue,
    );
  });

  test('message tells the user when to retry, without internal terms', () {
    final now = SyncOperationAdmission.busyMessage(null);
    expect(now, '다른 동기화가 진행 중이에요. 끝나면 다시 눌러 주세요.');

    expect(
      SyncOperationAdmission.busyMessage(const Duration(seconds: 61)),
      contains('약 2분 뒤'),
    );
    expect(
      SyncOperationAdmission.busyMessage(const Duration(seconds: 5)),
      contains('약 1분 뒤'),
    );
    for (final text in [
      now,
      SyncOperationAdmission.busyMessage(const Duration(minutes: 3)),
    ]) {
      expect(text, isNot(contains('잠금')));
      expect(text, isNot(contains('lease')));
      expect(text, isNot(contains('작업 소유권')));
    }
  });
}
