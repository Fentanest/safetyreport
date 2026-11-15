import 'dart:io';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'control_v2_native_process.dart';
import 'fixture_first_bind.dart';

/// Real typed v2 grant/receipt/SQLite fixture. A before-call hook may inject a
/// transport failure, never a successful grant or an expected native result.
/// Initial verification uses an existing, fixture-owned canonical DB UUID.
final class AuthProductHostFixture {
  AuthProductHostFixture._(this.host) {
    client = CampaignControlClient(invoke, newRequestId: controlV2NewNonce);
  }
  static const dbUuid = '30000000-0000-4000-8000-000000000064';
  final ControlV2NativeProcess host;
  late final CampaignControlClient client;
  void Function(String, Map<String, Object?>)? beforeCall;

  Future<Map<Object?, Object?>?> invoke(
    String method,
    Map<String, Object?> args,
  ) {
    beforeCall?.call(method, args);
    return host.invoke(method, args);
  }

  static Future<AuthProductHostFixture> createUnbound() =>
      _start('SR_CONTROL_V2_HOST');

  /// The actual Android-channel host (real CampaignControl plugin under Robolectric, built by
  /// test/native/android_campaign_host/build_recovery_host.py). Needed where the call goes through the plugin
  /// channel itself, such as `recoverControl`, which the JDBC v2 host does not route.
  static Future<AuthProductHostFixture> createUnboundAndroidChannel() =>
      _start('SR_CONTROL_RECOVERY_HOST');

  static Future<AuthProductHostFixture> _start(String variable) async {
    final executable = Platform.environment[variable];
    if (executable == null || !File(executable).existsSync()) {
      throw StateError('actual_native_host_required: $variable');
    }
    return AuthProductHostFixture._(
      await ControlV2NativeProcess.start(executable),
    );
  }

  static Future<AuthProductHostFixture> create() async {
    final fixture = await createUnbound();
    try {
      final result = await AuthControlBootstrap(
        firstBind: FixtureFirstBind(),
        client: fixture.client,
        bootstrapDb: () async => dbUuid,
        newId: controlV2NewNonce,
      ).run(endCapabilityOnFailure: true);
      if (result.status != ControlBootstrapStatus.ran) {
        throw StateError('existing_fixture_db_not_verified');
      }
      return fixture;
    } catch (_) {
      await fixture.dispose();
      rethrow;
    }
  }

  Future<void> dispose() => host.close();
}
