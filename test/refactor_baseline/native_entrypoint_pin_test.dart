import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

String _read(String path) {
  final file = File(path);
  if (!file.existsSync()) fail('missing source ${file.absolute.path}');
  return file.readAsStringSync();
}

void main() {
  test('native workers reference the pinned Dart entry points', () {
    final main = _read('lib/main.dart');
    final staging = _read('lib/staging_main.dart');
    final background = _read('lib/services/background_login_check.dart');
    final attestation = _read('lib/attestation_spike_main.dart');

    expect(
      main,
      contains(
        "@pragma('vm:entry-point')\n"
        'Future<void> notificationBackgroundMain() => runNotificationBackground();',
      ),
    );
    expect(
      main,
      contains(
        "@pragma('vm:entry-point')\n"
        'Future<void> communityBackgroundMain() => runFixedCommunityBackground();',
      ),
    );
    expect(
      staging,
      contains(
        "@pragma('vm:entry-point')\n"
        'Future<void> communityBackgroundMain() async {',
      ),
    );
    expect(
      staging,
      contains(
        "@pragma('vm:entry-point')\n"
        'Future<void> notificationBackgroundMain() async {',
      ),
    );
    expect(
      background,
      contains(
        "@pragma('vm:entry-point')\nvoid backgroundTaskDispatcher() {",
      ),
    );
    expect(
      background,
      contains(
        "@pragma('vm:entry-point')\nFuture<bool> runCommunityUploadTask(",
      ),
    );
    expect(
      attestation,
      contains(
        "@pragma('vm:entry-point')\n"
        'Future<void> attestationBackgroundMain() async {',
      ),
    );

    final notificationWork = _read(
      'android/app/src/main/kotlin/com/fentanest/mysafetyreport/NotificationWork.kt',
    );
    final ownedWorker = _read(
      'packages/community_attestation/android/src/main/kotlin/'
      'com/fentanest/community_attestation/OwnedWorkerEngine.kt',
    );
    final spikeWorker = _read(
      'packages/community_attestation/android/src/main/kotlin/'
      'com/fentanest/community_attestation/AttestationSpikeWorker.kt',
    );

    expect(notificationWork, contains('"notificationBackgroundMain"'));
    expect(ownedWorker, contains('"communityBackgroundMain"'));
    expect(spikeWorker, contains('"attestationBackgroundMain"'));
  });

  test('production entry points delegate to their service functions', () {
    final main = _read('lib/main.dart');
    final staging = _read('lib/staging_main.dart');

    expect(main, contains('=> runNotificationBackground();'));
    expect(main, contains('=> runFixedCommunityBackground();'));
    expect(
      staging,
      contains('await production.communityBackgroundMain();'),
    );
    expect(
      staging,
      contains('await production.notificationBackgroundMain();'),
    );
  });
}
