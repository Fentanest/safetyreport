import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/authorized_sql.dart' as auth;
import 'package:safetyreport/community/ownership/admission.dart';

class Reader implements auth.AuthSessionReader {
  auth.AuthSessionIdentity? value = const auth.AuthSessionIdentity(
    owner: 'owner-b',
    loginInstance: 'login-b',
  );
  int calls = 0;
  bool swap = false;
  @override
  Future<auth.AuthSessionIdentity?> readIdentity() async {
    calls++;
    if (swap && calls.isEven) {
      return const auth.AuthSessionIdentity(
        owner: 'owner-a',
        loginInstance: 'login-a',
      );
    }
    return value;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late Reader reader;
  setUp(() async {
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('ownership-admission-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', 
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    await store.setMeta('db_incarnation', 'db-fixture');
    await store.db.execute(AuthCommitFence.schema);
    await store.db.insert('auth_authority', {
      'id': 1,
      'format_version': 1,
      'db_incarnation': 'db-fixture',
      'auth_generation': 1,
      'phase': 'stable',
      'owner_id': 'owner-b',
      'login_instance': 'login-b',
    });
    reader = Reader();
  });
  tearDown(() async {
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });
  Future<OwnershipAdmissionDecision> decide() =>
      ownershipUploadAdmission(store: store, sessions: reader);
  Future<void> cached(Map<String, Object?> value) => store.setMeta(
    ownershipUploadKey('db-fixture', 'owner-b'),
    jsonEncode(value),
  );
  Map<String, Object?> allowed() => {
    'state': 'allowed',
    'reason': null,
    'inquiry_id': null,
    'revision': '8',
    'blocked_at': null,
  };
  test(
    'query-only database succeeds; cached allowed is additional admission only',
    () async {
      await cached(allowed());
      final before = (await store.db.rawQuery(
        'SELECT total_changes() n',
      )).single['n'];
      await store.db.execute('PRAGMA query_only=ON');
      final result = await decide();
      expect(result.reason, OwnershipAdmissionReason.allowed);
      expect(result.mayEnter, isTrue);
      expect(
        (await store.db.rawQuery('SELECT total_changes() n')).single['n'],
        before,
      );
    },
  );
  test(
    'cached block denies every login/dataset of same account, no queue mutation',
    () async {
      await cached({
        'state': 'blocked',
        'reason': 'ownership_conflict',
        'inquiry_id': 'OB1-ABCDEFGHIJKLMNOPQRSTUVWXYZ',
        'revision': '7',
        'blocked_at': '2026-11-03T08:00:00Z',
      });
      await store.rotateDataset('fixture');
      final before = (await store.db.rawQuery(
        'SELECT total_changes() n',
      )).single['n'];
      final result = await decide();
      expect(result.reason, OwnershipAdmissionReason.ownershipBlocked);
      expect(result.mayEnter, isFalse);
      expect(
        (await store.db.rawQuery('SELECT total_changes() n')).single['n'],
        before,
      );
    },
  );
  test(
    'missing/corrupt control is never an allowed revision or unlock',
    () async {
      expect((await decide()).reason, OwnershipAdmissionReason.statusUnknown);
      await store.setMeta(ownershipUploadKey('db-fixture', 'owner-b'), '{}');
      expect((await decide()).reason, OwnershipAdmissionReason.controlInvalid);
      expect((await decide()).mayEnter, isFalse);
    },
  );
  test(
    'unusable auth and different SQL principal deny; request owns no transition',
    () async {
      await cached(allowed());
      reader.value = null;
      expect((await decide()).reason, OwnershipAdmissionReason.authUnavailable);
      reader.value = const auth.AuthSessionIdentity(
        owner: 'owner-a',
        loginInstance: 'login-a',
      );
      expect((await decide()).reason, OwnershipAdmissionReason.authUnavailable);
      expect(
        (await store.db.query('auth_authority')).single['owner_id'],
        'owner-b',
      );
    },
  );
  test(
    'late identity response is scopeChanged, never reads A as B permission',
    () async {
      await cached(allowed());
      reader.swap = true;
      expect((await decide()).reason, OwnershipAdmissionReason.scopeChanged);
    },
  );
  test(
    'missing DB incarnation and absent schema return non-admission',
    () async {
      await store.db.delete(
        'meta',
        where: 'key=?',
        whereArgs: ['db_incarnation'],
      );
      expect((await decide()).reason, OwnershipAdmissionReason.dbUnavailable);
    },
  );
}
