import 'dart:io';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/widgets/community_upload_panel.dart';
import 'package:safetyreport/widgets/client_notice_host.dart';
import 'package:safetyreport/widgets/community_account_card.dart'
    show communityAuthNavigatorKey;
import 'package:safetyreport/community/client_notice.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('stored sync_busy only says syncing while the engine is active', (
    tester,
  ) async {
    SyncEngine.setRunningForTest(false);
    addTearDown(() => SyncEngine.setRunningForTest(false));
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: CommunityUploadPanel(
            data: CommunityPanelData(
              clientMode: false,
              rawBackfill: {'state': 'paused', 'reason': 'sync_busy'},
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byType(ExpansionTile));
    await tester.pumpAndSettle();

    const live = '동기화 중이라 잠시 기다려요';
    const paused = '신고 내용 확인을 잠시 멈췄어요';
    expect(find.text(live), findsNothing);
    expect(find.text(paused), findsNWidgets(2));
    SyncEngine.setRunningForTest(true);
    await tester.pump();
    expect(find.text(live), findsNWidgets(2));
    SyncEngine.setRunningForTest(false);
    await tester.pump();
    expect(find.text(live), findsNothing);
    expect(find.text(paused), findsNWidgets(2));
  });

  testWidgets('raw hold offers retry without enrichment task totals', (
    tester,
  ) async {
    var retried = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CommunityUploadPanel(
            data: CommunityPanelData(
              clientMode: false,
              rawBackfill: {
                'state': 'holds',
                'stats': {
                  'total': 3,
                  'available': 2,
                  'sent': 1,
                  'raw_unavailable': 1,
                  'filled': 2,
                  'unfilled': 1,
                  'holds': 1,
                },
              },
            ),
            onRetryRaw: () => retried++,
          ),
        ),
      ),
    );
    expect(find.text('신고 내용 1건을 보내지 못했어요'), findsOneWidget);
    expect(find.textContaining('다시 받아 채운'), findsNothing);
    expect(find.textContaining('채우지 못한'), findsNothing);
    await tester.tap(find.byType(ExpansionTile));
    await tester.pumpAndSettle();
    await tester.tap(find.text('신고 내용 다시 보내기'));
    expect(retried, 1);
  });
  testWidgets('ACK notice is shown globally outside the settings card', (
    tester,
  ) async {
    ClientNotice.current.value = null;
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: communityAuthNavigatorKey,
        builder: (context, child) => ClientNoticeHost(child: child!),
        home: const Scaffold(body: Text('신고내역')),
      ),
    );
    ClientNotice.current.value = {
      ...ClientNotice.fallback,
      'message': '합성 전역 업데이트 안내',
    };
    await tester.pumpAndSettle();
    expect(find.text('합성 전역 업데이트 안내'), findsOneWidget);
    expect(find.text('스토어 열기'), findsOneWidget);
    await tester.tap(find.text('확인'));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
    ClientNotice.current.value = null;
  });
  testWidgets(
    'a mandatory in-memory notice stays visible while sharing has no store',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      ClientNotice.current.value = {
        ...ClientNotice.fallback,
        'level': 'required',
        'message': '공유 준비 전 필수 안내',
      };
      addTearDown(() => ClientNotice.current.value = null);
      await tester.pumpWidget(MaterialApp(
        navigatorKey: communityAuthNavigatorKey,
        builder: (context, child) => ClientNoticeHost(
          openStoreWhenMissing: false,
          child: child!,
        ),
        home: const Scaffold(body: Text('신고내역')),
      ));
      await tester.pumpAndSettle();
      expect(find.text('공유 준비 전 필수 안내'), findsOneWidget);
      expect(find.text('스토어 열기'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
  testWidgets(
    'required notice from the store opens exactly one dialog and is not repeated that day',
    (tester) async {
      sqfliteFfiInit();
      // Own state: the host's storage notice reads SharedPreferences; never rely
      // on an earlier test in this file having installed the mock.
      SharedPreferences.setMockInitialValues({});
      ClientNotice.current.value = null;
      late Directory tmp;
      late String dbPath;
      late CommunityStore store;
      await tester.runAsync(() async {
        tmp = await Directory.systemTemp.createTemp('notice_host');
        dbPath = '${tmp.path}/community.db';
        store = await CommunityStore.open(
          scopeRoot: '$dbPath.scope',
          path: dbPath,
          factory: databaseFactoryFfi,
        );
        await store.setMeta(
          'client_notice',
          jsonEncode({
            ...ClientNotice.fallback,
            'message': '합성 필수 안내',
            'min_version': {'pc': null, 'mobile': '99.0.0'},
          }),
        );
      });
      ClientNotice.versionProvider = () async => '1.0.0';
      addTearDown(() async {
        ClientNotice.current.value = null;
        await tester.runAsync(() async {
          await CommunityStore.closeForTest(dbPath);
          await tmp.delete(recursive: true);
        });
      });
      var sharingReady = false;
      Widget app() => MaterialApp(
        navigatorKey: communityAuthNavigatorKey,
        builder: (context, child) => ClientNoticeHost(
          store: sharingReady ? store : null,
          openStoreWhenMissing: false,
          child: child!,
        ),
        home: const Scaffold(body: Text('신고내역')),
      );
      // Wait on conditions, not on a fixed real-time window: the host reads the
      // store/prefs asynchronously and a loaded machine needs longer.
      Future<void> settleUntil(bool Function() done, String what) async {
        for (var i = 0; i < 400 && !done(); i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(done(), isTrue, reason: 'never reached: $what');
      }

      await tester.pumpWidget(app());
      expect(ClientNotice.current.value, isNull);
      expect(find.byType(AlertDialog), findsNothing);
      sharingReady = true;
      await tester.pumpWidget(app());
      await settleUntil(
        () =>
            find.byType(AlertDialog, skipOffstage: false).evaluate().isNotEmpty,
        'required notice dialog',
      );
      expect(find.byType(AlertDialog, skipOffstage: false), findsOneWidget);
      await tester.tap(find.text('확인'));
      await tester.pumpAndSettle();
      // markShown is written asynchronously; the "same day" rule is about a
      // rebuilt host AFTER it is recorded, so wait for the actual record.
      final notice = ClientNotice.current.value!;
      var recorded = false;
      for (var i = 0; i < 400 && !recorded; i++) {
        recorded =
            await tester.runAsync(
              () => ClientNotice.shownRecently(store, notice),
            ) ??
            false;
        if (!recorded) await tester.pump(const Duration(milliseconds: 50));
      }
      expect(recorded, isTrue, reason: 'never reached: shown record');
      // Same day, same notice: a rebuilt host must not show it again.
      await tester.pumpWidget(const SizedBox.shrink());
      ClientNotice.current.value = null;
      await tester.pumpWidget(app());
      await settleUntil(
        () => ClientNotice.current.value != null,
        'rebuilt host loaded the notice',
      );
      // The host's own store reads run on the real SQLite isolate while each one
      // holds a fake 10s sqflite lock timer. sqflite serializes access to one
      // database in FIFO order, so a read issued after the host's reads returns
      // only once they finished: drain them instead of guessing a time window.
      Future<void> drainHostStoreWork() async {
        await tester.pump();
        await tester.runAsync(() => ClientNotice.shownRecently(store, notice));
        await tester.pump(const Duration(milliseconds: 100));
      }

      await drainHostStoreWork();
      expect(find.byType(AlertDialog, skipOffstage: false), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await drainHostStoreWork();
    },
  );
}
