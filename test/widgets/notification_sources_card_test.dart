import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/notification_sources.dart';
import 'package:safetyreport/services/permission_service.dart';
import 'package:safetyreport/widgets/notification_sources_card.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

class _FailingStore extends InMemorySharedPreferencesStore {
  _FailingStore() : super.empty();
  bool fail = true;
  int writes = 0;

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    writes++;
    if (fail) return false;
    return super.setValue(valueType, key, value);
  }
}

class _DelayedStore extends InMemorySharedPreferencesStore {
  _DelayedStore() : super.empty();
  final release = Completer<void>();
  final writes = <Object>[];

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    writes.add(value);
    if (writes.length == 1) await release.future;
    return super.setValue(valueType, key, value);
  }
}

void main() {
  const channel = MethodChannel('com.fentanest.mysafetyreport/permissions');
  var access = false;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    PermissionService.platformOverrideForTest = TargetPlatform.android;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async => access);
    access = false;
  });
  tearDown(() {
    PermissionService.platformOverrideForTest = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  Finder source(String name) =>
      find.byKey(ValueKey('notification-source-$name'));
  bool value(WidgetTester tester, String name) =>
      tester.widget<SwitchListTile>(source(name)).value;
  Future<void> pumpCard(WidgetTester tester, {double scale = 1}) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MediaQuery(
            data: MediaQueryData(textScaler: TextScaler.linear(scale)),
            child: const SingleChildScrollView(
              child: NotificationSourcesCard(),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> toggle(WidgetTester tester, String name) async {
    await tester.ensureVisible(source(name));
    await tester.tap(source(name));
    await tester.pumpAndSettle();
    if (!PermissionService.isIOS) {
      for (final sourceName in ['official', 'kakao', 'sms']) {
        expect(
          tester.widget<SwitchListTile>(source(sourceName)).onChanged,
          isNotNull,
        );
      }
    }
  }

  testWidgets('문자 인식 기록이 없거나 인식한 시각을 표시한다', (tester) async {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.notificationSources: '1:sms',
    });
    await pumpCard(tester, scale: 2);
    expect(find.text('아직 신고번호가 있는 문자 알림을 인식한 기록이 없어요.'), findsOneWidget);
    expect(tester.takeException(), isNull);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(
      NotificationSources.smsRecognitionLastAtKey,
      DateTime(2026, 11, 14, 9, 7).millisecondsSinceEpoch,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await pumpCard(tester);
    expect(find.text('마지막 문자 인식: 2026-11-14 09:07'), findsOneWidget);
    expect(find.text('아직 신고번호가 있는 문자 알림을 인식한 기록이 없어요.'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'defaults, descriptions and missing access explain saved selection',
    (tester) async {
      await pumpCard(tester);
      expect(value(tester, 'official'), isTrue);
      expect(value(tester, 'kakao'), isTrue);
      expect(value(tester, 'sms'), isFalse);
      expect(find.text('안전신문고 공식 앱의 알림을 읽습니다.'), findsOneWidget);
      expect(find.text('카카오톡으로 오는 안전신문고 알림을 읽습니다.'), findsOneWidget);
      expect(find.text('기본 문자 앱에 뜨는 안전신문고 알림을 읽습니다.'), findsOneWidget);
      expect(find.text('알림 접근 권한 설정'), findsOneWidget);
    },
  );

  testWidgets(
    'mutual exclusion, both off, independent official and restoration',
    (tester) async {
      await pumpCard(tester);
      await toggle(tester, 'sms');
      expect(value(tester, 'sms'), isTrue);
      expect(value(tester, 'kakao'), isFalse);
      expect(value(tester, 'official'), isTrue);
      expect(find.textContaining('채널을 차단하면 문자로 옵니다'), findsOneWidget);
      expect(
        (await SharedPreferences.getInstance()).getString(
          AppPrefsKeys.notificationSources,
        ),
        '1:sms',
      );
      await tester.pumpWidget(const SizedBox());
      await pumpCard(tester);
      expect(value(tester, 'sms'), isTrue);
      await toggle(tester, 'kakao');
      expect(value(tester, 'sms'), isFalse);
      expect(value(tester, 'kakao'), isTrue);
      await toggle(tester, 'kakao');
      expect(value(tester, 'kakao'), isFalse);
      expect(value(tester, 'sms'), isFalse);
      await toggle(tester, 'official');
      expect(value(tester, 'official'), isFalse);
      expect((await NotificationSources.load()).encode(), '0:none');
    },
  );

  testWidgets(
    'access resumes and card remains usable at narrow width and large font',
    (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await pumpCard(tester, scale: 2);
      await toggle(tester, 'sms');
      expect(tester.takeException(), isNull);
      access = true;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(find.text('알림 접근 권한 설정'), findsNothing);
      expect(value(tester, 'sms'), isTrue);
    },
  );

  testWidgets(
    'save failure keeps displayed selection and retry saves one atomic value',
    (tester) async {
      final store = _FailingStore();
      SharedPreferencesStorePlatform.instance = store;
      await pumpCard(tester);
      await toggle(tester, 'sms');
      expect(value(tester, 'sms'), isFalse);
      expect(value(tester, 'kakao'), isTrue);
      expect(find.textContaining('저장하지 못했어요'), findsOneWidget);
      expect((await NotificationSources.load()).encode(), '1:kakao');
      expect(store.writes, 1);
      store.fail = false;
      await toggle(tester, 'sms');
      expect(value(tester, 'sms'), isTrue);
      expect(value(tester, 'kakao'), isFalse);
      expect((await NotificationSources.load()).encode(), '1:sms');
      expect(store.writes, 2);
    },
  );

  testWidgets(
    'iOS shows disabled app and Kakao, SMS default on, exact guide and isolated persistence',
    (tester) async {
      PermissionService.platformOverrideForTest = TargetPlatform.iOS;
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.notificationSources: '0:kakao',
      });
      await pumpCard(tester);
      expect(find.text('알림 인식'), findsOneWidget);
      for (final name in ['official', 'kakao']) {
        expect(value(tester, name), isFalse);
        expect(tester.widget<SwitchListTile>(source(name)).onChanged, isNull);
      }
      expect(value(tester, 'sms'), isTrue);
      expect(tester.widget<SwitchListTile>(source('sms')).onChanged, isNotNull);
      expect(
        find.text('개별 신고 알람 즉시 반영을 위해 카카오톡에서 안전신문고 알림톡을 차단해 주세요'),
        findsOneWidget,
      );
      expect(find.text('알림 접근 권한 설정'), findsNothing);
      expect(find.textContaining('문자 앱의 알림에 발신자와 내용'), findsNothing);
      await toggle(tester, 'sms');
      expect(value(tester, 'sms'), isFalse);
      expect(
        (await SharedPreferences.getInstance()).getBool(
          AppPrefsKeys.iosSmsRecognitionEnabled,
        ),
        isFalse,
      );
      expect((await NotificationSources.load()).encode(), '0:kakao');
      await tester.pumpWidget(const SizedBox());
      await pumpCard(tester);
      expect(value(tester, 'sms'), isFalse);
      await toggle(tester, 'sms');
      expect(value(tester, 'sms'), isTrue);
      expect((await NotificationSources.load(isIOS: true)).encode(), '0:sms');
      expect((await NotificationSources.load()).encode(), '0:kakao');
    },
  );

  testWidgets(
    'Android switches remain enabled during writes and preserve rapid tap order',
    (tester) async {
      final store = _DelayedStore();
      SharedPreferencesStorePlatform.instance = store;
      await pumpCard(tester);
      await tester.tap(source('sms'));
      await tester.pump();
      expect(value(tester, 'sms'), isTrue);
      for (final name in ['official', 'kakao', 'sms']) {
        expect(
          tester.widget<SwitchListTile>(source(name)).onChanged,
          isNotNull,
        );
      }
      await tester.tap(source('kakao'));
      await tester.pump();
      expect(value(tester, 'sms'), isFalse);
      expect(value(tester, 'kakao'), isTrue);
      for (final name in ['kakao', 'sms']) {
        expect(
          tester.widget<SwitchListTile>(source(name)).onChanged,
          isNotNull,
        );
      }
      store.release.complete();
      await tester.pumpAndSettle();
      expect(store.writes, ['1:sms', '1:kakao']);
      expect((await NotificationSources.load()).encode(), '1:kakao');
    },
  );

  testWidgets('Android ignores iOS preferences and excludes iOS guide', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.iosSmsRecognitionEnabled: false,
    });
    await pumpCard(tester);
    expect(value(tester, 'official'), isTrue);
    expect(value(tester, 'kakao'), isTrue);
    expect(value(tester, 'sms'), isFalse);
    expect(
      find.text('개별 신고 알람 즉시 반영을 위해 카카오톡에서 안전신문고 알림톡을 차단해 주세요'),
      findsNothing,
    );
    await toggle(tester, 'sms');
    expect((await NotificationSources.load(isIOS: true)).encode(), '0:none');
  });

  testWidgets(
    'invalid persisted data displays reload error without assuming defaults',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.notificationSources: '1:both',
      });
      await pumpCard(tester);
      expect(find.text('알림 인식 설정을 불러오지 못했어요.'), findsOneWidget);
      expect(find.byType(SwitchListTile), findsNothing);
    },
  );

  test(
    'all states round trip and toggles never enable both message sources',
    () {
      for (final official in [true, false]) {
        for (final message in [
          null,
          NotificationSource.kakao,
          NotificationSource.sms,
        ]) {
          final state = NotificationSources(
            official: official,
            message: message,
          );
          expect(
            NotificationSources.decode(state.encode()).encode(),
            state.encode(),
          );
          for (final source in NotificationSource.values) {
            for (final enabled in [true, false]) {
              final next = state.changed(source, enabled);
              expect(next.enabled(source), enabled);
              expect(
                next.enabled(NotificationSource.kakao) &&
                    next.enabled(NotificationSource.sms),
                isFalse,
              );
            }
          }
        }
      }
      expect(() => NotificationSources.decode('1:both'), throwsFormatException);
    },
  );
}
