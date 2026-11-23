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
      // Every entry registers the retained product factory and NO entry
      // registers the retired campaign product consumers any more:
      // registerAuthProductConsumers was the activation/protocol/directive
      // supplier removed with campaign_activation/product_slice_units
      // (DESIGN-OPTLINK-CONTROL appendix A, OPTLINK-CONTROL-CLEANUP-boundaries
      // row auth_product_adapters; auth_product_adapters no longer exports it).
      for (final file in [
        'lib/main.dart',
        'lib/services/notification_background.dart',
        'lib/services/background_login_check.dart',
      ]) {
        final source = File(file).readAsStringSync();
        expect(
          source,
          contains(
            'registerM1fAuthProduct(openStore: openCommunityStoreForBackground)',
          ),
          reason: file,
        );
        expect(
          source,
          isNot(contains('registerAuthProductConsumers')),
          reason: file,
        );
      }
      // Staging registers through its own opener, under the same rule.
      final staging = File('lib/staging_main.dart').readAsStringSync();
      expect(staging, contains('registerM1fAuthProduct('));
      expect(staging, isNot(contains('registerAuthProductConsumers')));
    },
  );
}
