// 공유 상태 조립: 서버 확인 매핑·과거 동의 증거·전역 공유.
// 실제 CommunityStore를 쓴다(일반 async 시험 — 위젯 FakeAsync와 섞지 않는다).
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/consent_history.dart';
import 'package:safetyreport/community/gate/gate_state.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    SharingScope.resetForTest();
  });

  tearDown(SharingScope.resetForTest);

  SharingStatusService assemble({
    required String sharingState,
    bool canEnter = false,
    CommunityStore? store,
    Future<String?> Function()? dbOwner,
    Future<String?> Function()? sessionFingerprint,
  }) => assembleSharingStatus(
    requireFreshSharing: () async =>
        GateState(state: sharingState, canEnter: canEnter),
    store: store,
    dbOwner: dbOwner,
    sessionFingerprint: sessionFingerprint,
  );

  test('server allow maps to active when selected', () async {
    final service = assemble(sharingState: 'ok', canEnter: true);
    await service.markSharingSelected();
    expect((await service.check()).isSharingActive, isTrue);
  });

  test('server denials are denied, transient states are unknown', () async {
    for (final state in const [
      'consent_required',
      'revoke_pending',
      'suspended',
      'kakao_required',
      'kakao_reauth_required',
      'official_account_mismatch',
      'server_consent_required',
      'update_required',
    ]) {
      final service = assemble(sharingState: state);
      await service.markSharingSelected();
      final status = await service.check();
      expect(status.mayQueryServer, isTrue, reason: state);
      expect(status.server, SharingServerDecision.denied, reason: state);
      expect(status.isSharingActive, isFalse, reason: state);
    }
    for (final state in const [
      'verification_required',
      'cloud_unavailable',
      'sharing_unselected',
      'mode_unselected',
    ]) {
      final service = assemble(sharingState: state);
      await service.markSharingSelected();
      final status = await service.check();
      expect(status.server, SharingServerDecision.unknown, reason: state);
      expect(status.isSharingActive, isFalse, reason: state);
    }
  });

  test('no selection means no server check at all', () async {
    var calls = 0;
    final service = assembleSharingStatus(
      requireFreshSharing: () async {
        calls++;
        return const GateState(state: 'ok', canEnter: true);
      },
    );
    expect(await service.check(), isA<SharingStatus>());
    expect((await service.check()).isSharingActive, isFalse);
    expect(calls, 0);
  });

  test('SharingScope delegates to the installed service', () async {
    expect(await SharingScope.mayQueryServer(), isFalse);
    expect(await SharingScope.isSharingActive(), isFalse);
    SharingScope.install(assemble(sharingState: 'ok', canEnter: true));
    expect(await SharingScope.mayQueryServer(), isFalse);
    await SharingScope.service!.markSharingSelected();
    expect(await SharingScope.mayQueryServer(), isTrue);
    expect(await SharingScope.isSharingActive(), isTrue);
  });

  test('past consent evidence: no store, no session, no history', () async {
    expect(
      await sharingConsentEvidence(
        store: null,
        dbOwner: () async => '12345',
        sessionFingerprint: () async => 'fp',
      ),
      isFalse,
    );
  });

  group('with a real community store', () {
    late Directory dir;
    late CommunityStore store;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('sharing-evidence-');
      store = await CommunityStore.open(
        path: '${dir.path}/community.db',
        factory: databaseFactoryFfi,
      );
    });

    tearDown(() async {
      try {
        await CommunityStore.closeForTest('${dir.path}/community.db');
      } catch (_) {}
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });

    test('empty history is not evidence', () async {
      expect(
        await sharingConsentEvidence(
          store: store,
          dbOwner: () async => '12345',
          sessionFingerprint: () async => 'fp',
        ),
        isFalse,
      );
    });

    test('revoked history is not evidence', () async {
      await ConsentHistory(store).event(
        'fp',
        'ok',
        'server-status',
        status: {
          'consent': {'state': 'active'},
        },
        grant: 'g1',
      );
      await ConsentHistory(store).event(
        'fp',
        'consent_required',
        'local-revoke',
        localRevoke: true,
      );
      expect(
        await sharingConsentEvidence(
          store: store,
          dbOwner: () async => '12345',
          sessionFingerprint: () async => 'fp',
        ),
        isFalse,
      );
    });

    test('recorded grant is evidence even without G1', () async {
      await ConsentHistory(store).event(
        'fp',
        'ok',
        'server-status',
        status: {
          'consent': {'state': 'active'},
        },
        grant: 'g1',
      );
      expect(
        await sharingConsentEvidence(
          store: store,
          dbOwner: () async => '12345',
          sessionFingerprint: () async => 'fp',
        ),
        isTrue,
      );
    });

    test('G1 for the current owner is evidence', () async {
      await ConsentHistory(
        store,
      ).markG1('fp', '12345', 'dataset-key', session: 's1');
      expect(
        await sharingConsentEvidence(
          store: store,
          dbOwner: () async => '12345',
          sessionFingerprint: () async => 'fp',
        ),
        isTrue,
      );
      expect(
        await sharingConsentEvidence(
          store: store,
          dbOwner: () async => '99999',
          sessionFingerprint: () async => 'fp',
        ),
        isFalse,
      );
    });
  });
}
