import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/upload/upload_background.dart';
import 'package:safetyreport/community/upload/upload_defaults.dart';
import 'package:safetyreport/models/app_mode.dart';
import '../uploader_test.dart' as legacy;
import '../v3/normal_source_fixture.dart';

class _Gate extends legacy.FakeGate {
  int calls = 0;
  @override
  Future<bool> requireFresh() async {
    calls++;
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'unselected entry has zero gate/token/store/run/HTTP/scheduling work',
    () async {
      SharedPreferences.setMockInitialValues({});
      var checks = 0, opens = 0;
      final sharing = SharingStatusService(
        serverCheck: () async {
          checks++;
          return SharingServerDecision.allowed;
        },
      );
      final gate = _Gate();
      final uploader = CommunityUploader(
        sharing: sharing,
        gate: gate,
        tokens: legacy.FakeTokens(),
        appMode: () async => AppMode.standalone,
        supabaseUrl: 'https://example.supabase.co',
        publishableKey: 'synthetic',
        clientVersion: 'test',
        openStore: () async {
          opens++;
          throw StateError('must_not_open');
        },
      );
      expect(
        (await uploader.requestCommunityUpload('manual')).result,
        'blocked_gate',
      );
      expect((await uploader.requestReshare()).result, 'blocked_gate');
      expect(await uploader.nextDueAt(), isNull);
      expect([checks, opens, gate.calls], [0, 0, 0]);
    },
  );
  test(
    'selected with missing final server wiring cannot execute an upload',
    () async {
      SharedPreferences.setMockInitialValues({'sharing_selected_v1': true});
      var opens = 0;
      final gate = _Gate();
      final uploader = CommunityUploader(
        sharing: SharingStatusService(),
        gate: gate,
        tokens: legacy.FakeTokens(),
        appMode: () async => AppMode.standalone,
        supabaseUrl: 'https://example.supabase.co',
        publishableKey: 'synthetic',
        clientVersion: 'test',
        openStore: () async {
          opens++;
          throw StateError('must_not_open');
        },
      );
      expect(
        (await uploader.requestCommunityUpload('recovery')).errorCode,
        'sharing_not_allowed',
      );
      expect([opens, gate.calls], [0, 0]);
      await expectLater(buildDefaultUploader(gate: gate), throwsStateError);
    },
  );
  test(
    'headless unselected check and recovery produce no shared SQL or server check',
    () async {
      final f = NormalSourceFixture();
      await f.open();
      addTearDown(f.close);
      SharedPreferences.setMockInitialValues({});
      var checks = 0;
      final sharing = SharingStatusService(
        serverCheck: () async {
          checks++;
          return SharingServerDecision.allowed;
        },
      );
      final before = await f.store.db.rawQuery('SELECT total_changes() n');
      expect(
        await refreshGateHeadless(f.store, sharing: sharing),
        HeadlessGate.blocked,
      );
      expect(await recoveryDue(f.store, sharing: sharing), isFalse);
      expect(
        (await uploadFromBackground(
          f.store,
          'recovery',
          sharing: sharing,
        )).result,
        'blocked_gate',
      );
      expect(await f.store.db.rawQuery('SELECT total_changes() n'), before);
      expect(checks, 0);
      await expectLater(refreshGateHeadless(f.store), throwsStateError);
      await expectLater(
        uploadFromBackground(f.store, 'recovery'),
        throwsStateError,
      );
    },
  );
}
