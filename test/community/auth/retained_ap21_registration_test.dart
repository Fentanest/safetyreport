// AP21 factories registration ported onto the retained contract.
// Registration itself performs no native/store I/O; the product bootstrap
// binding is supplied. Entry-point wiring assertions mirror the original
// test, which also verified registration by reading the entry sources.
// The runtime `authFenceFactory` delegate check needs
// `auth_product_adapters.dart`, whose `product_slice_units.dart` import is
// broken at this HEAD (removed `control.heartbeat`, Dart 담당 lane) — that
// half is NOT_RUN here and belongs to the harness repair.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';

void main() {
  test(
    'app and worker entries register the retained product without I/O',
    () async {
      var opens = 0;
      registerM1fAuthProduct(
        openStore: () async {
          opens++;
          return null;
        },
      );
      expect(opens, 0);
      expect(AuthCommitFenceBindings.productBootstrap, isNotNull);
      for (final file in [
        'lib/main.dart',
        'lib/services/notification_background.dart',
      ]) {
        final source = File(file).readAsStringSync();
        expect(
          source,
          contains(
            'registerM1fAuthProduct(openStore: openCommunityStoreForBackground)',
          ),
        );
        expect(source, contains('registerAuthProductConsumers();'));
      }
      // Staging registers through its own opener but keeps both calls.
      final staging = File('lib/staging_main.dart').readAsStringSync();
      expect(staging, contains('registerM1fAuthProduct('));
      expect(staging, contains('registerAuthProductConsumers();'));
      // background_login_check registers only the product factory: Dart's
      // extraction 4 (aec58c30) deliberately removed the duplicate consumer
      // scheduling from the headless path. The factory half is still wired.
      final headless = File(
        'lib/services/background_login_check.dart',
      ).readAsStringSync();
      expect(
        headless,
        contains(
          'registerM1fAuthProduct(openStore: openCommunityStoreForBackground)',
        ),
      );
      expect(headless, isNot(contains('registerAuthProductConsumers();')));
    },
  );
}
