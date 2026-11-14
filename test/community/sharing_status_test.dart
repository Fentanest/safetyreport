import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('fresh install: may not query server, check does not call server', () async {
    var calls = 0;
    final service = SharingStatusService(
      serverCheck: () async {
        calls++;
        return SharingServerDecision.allowed;
      },
    );
    expect(await service.isSharingSelected(), isFalse);
    expect(await service.hadValidConsent(), isFalse);
    expect(await service.mayQueryServer(), isFalse);
    final status = await service.check();
    expect(status.mayQueryServer, isFalse);
    expect(status.server, SharingServerDecision.unknown);
    expect(status.isSharingActive, isFalse);
    expect(await service.isSharingActive(), isFalse);
    expect(calls, 0, reason: '미선택 폰은 서버 확인을 부르지 않는다');
  });

  test('selection alone does not activate sharing without server allow', () async {
    final service = SharingStatusService(
      serverCheck: () async => SharingServerDecision.denied,
    );
    await service.markSharingSelected();
    expect(await service.mayQueryServer(), isTrue);
    expect((await service.check()).isSharingActive, isFalse);
    expect(await service.isSharingActive(), isFalse);
  });

  test('selection plus server allow activates sharing', () async {
    final service = SharingStatusService(
      serverCheck: () async => SharingServerDecision.allowed,
    );
    await service.markSharingSelected();
    final status = await service.check();
    expect(status.mayQueryServer, isTrue);
    expect(status.server, SharingServerDecision.allowed);
    expect(status.isSharingActive, isTrue);
    expect(await service.isSharingActive(), isTrue);
  });

  test('recorded prior consent allows server query without new selection', () async {
    var calls = 0;
    final service = SharingStatusService(
      serverCheck: () async {
        calls++;
        return SharingServerDecision.allowed;
      },
    );
    await service.markHadValidConsent();
    expect(await service.hadValidConsent(), isTrue);
    expect(await service.mayQueryServer(), isTrue);
    expect(await service.isSharingActive(), isTrue);
    expect(calls, 1);
  });

  test('prior consent evidence allows server query without flags', () async {
    final service = SharingStatusService(
      priorConsentEvidence: () async => true,
      serverCheck: () async => SharingServerDecision.allowed,
    );
    expect(await service.mayQueryServer(), isTrue);
    expect(await service.isSharingActive(), isTrue);
  });

  test('no evidence and no flags keeps server untouched', () async {
    var calls = 0;
    final service = SharingStatusService(
      priorConsentEvidence: () async => false,
      serverCheck: () async {
        calls++;
        return SharingServerDecision.allowed;
      },
    );
    expect(await service.mayQueryServer(), isFalse);
    expect(await service.isSharingActive(), isFalse);
    expect(calls, 0);
  });

  test('server check error is unknown and fail-closed', () async {
    final service = SharingStatusService(
      serverCheck: () async => throw StateError('network down'),
    );
    await service.markSharingSelected();
    final status = await service.check();
    expect(status.mayQueryServer, isTrue);
    expect(status.server, SharingServerDecision.unknown);
    expect(status.isSharingActive, isFalse);
    expect(await service.isSharingActive(), isFalse);
  });

  test('missing server check is unknown and fail-closed', () async {
    final service = SharingStatusService();
    await service.markSharingSelected();
    final status = await service.check();
    expect(status.mayQueryServer, isTrue);
    expect(status.server, SharingServerDecision.unknown);
    expect(await service.isSharingActive(), isFalse);
  });

  test('selection persists across service instances', () async {
    await SharingStatusService().markSharingSelected();
    expect(await SharingStatusService().isSharingSelected(), isTrue);
    expect(await SharingStatusService().mayQueryServer(), isTrue);
  });
}
