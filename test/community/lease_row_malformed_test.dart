import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'auth/auth_fence_fixture.dart';

/// Issue 177: `leases` rows this store writes are `TEXT NOT NULL`. SQLite keeps
/// numbers as their decimal text and refuses null, so a BLOB is the only value
/// that stays non-text. Such a row fails closed with a named StateError instead
/// of an untyped cast error, and is never treated as a held/empty lease.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture fixture;
  late CommunityStore store;

  setUp(() async {
    fixture = FenceFixture();
    await fixture.open();
    store = fixture.store;
  });
  tearDown(() => fixture.close());

  Matcher malformed() => throwsA(
    isA<StateError>().having(
      (e) => e.message,
      'message',
      'lease_row_malformed',
    ),
  );

  Future<Map<String, Object?>> lease(String name) async =>
      (await store.db.rawQuery(
        'SELECT name, owner, until FROM leases WHERE name=?',
        [name],
      )).single;

  Future<void> insertLease(Object? owner, Object? until) => store.db.rawInsert(
    'INSERT INTO leases(name,owner,until) VALUES(?,?,?)',
    ['upload', owner, until],
  );

  test(
    'BLOB until fails acquireLease closed and the row is not replaced',
    () async {
      await insertLease('other', Uint8List.fromList([0]));
      await expectLater(
        store.acquireLease('upload', 'claimant', const Duration(minutes: 5)),
        malformed(),
      );
      final row = await lease('upload');
      expect(row['owner'], 'other');
      expect(row['until'], isA<Uint8List>());
    },
  );

  test('BLOB owner fails acquireLease closed', () async {
    await insertLease(Uint8List.fromList([0]), '2099-01-01T00:00:00.000Z');
    await expectLater(
      store.acquireLease('upload', 'claimant', const Duration(minutes: 5)),
      malformed(),
    );
  });

  test('leaseRow reports the same closed error', () async {
    await insertLease('other', Uint8List.fromList([0]));
    await expectLater(store.leaseRow('upload'), malformed());
  });

  test('an integer until is stored as TEXT and stays a valid lease', () async {
    await insertLease('other', 0);
    final row = await lease('upload');
    expect(row['until'], '0', reason: 'TEXT affinity converts the number');
    expect(
      await store.acquireLease(
        'upload',
        'claimant',
        const Duration(minutes: 5),
      ),
      isTrue,
    );
    expect((await lease('upload'))['owner'], 'claimant');
  });

  test(
    'an integer owner is stored as TEXT and matches its string form',
    () async {
      await insertLease(7, '2099-01-01T00:00:00.000Z');
      final row = await lease('upload');
      expect(row['owner'], '7', reason: 'TEXT affinity converts the number');
      expect(
        await store.acquireLease('upload', '7', const Duration(minutes: 5)),
        isTrue,
      );
      expect((await lease('upload'))['owner'], '7');
    },
  );

  test('a null until is refused by NOT NULL before any read', () async {
    await expectLater(
      insertLease('other', null),
      throwsA(isA<DatabaseException>()),
    );
    expect(
      await store.db.rawQuery("SELECT * FROM leases WHERE name='upload'"),
      isEmpty,
    );
  });
}
