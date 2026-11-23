import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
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

/// One fresh Android-channel host per case, booted outside the case's timed window.
///
/// The Robolectric host takes several seconds to boot (7–11 s at load ~58 on the shared dev PC) before it serves
/// its first line. Booting it inside `setUp`/the body spent that on the case's 30 s budget, so under load the
/// case timed out mid-bootstrap. Here the first host boots in `setUpAll` and every later one in `tearDown`
/// (each its own heartbeat window); the case takes an already-serving host. Isolation is unchanged: every case
/// still gets its own new process and directory, and readiness is a `snapshot` that must report the ledger
/// as not initialized — no native call has opened the control family, so a case can still seed the
/// noBackupFilesDir "before the first native call".
final class PrebootedAndroidChannelHosts {
  PrebootedAndroidChannelHosts._();
  Future<AuthProductHostFixture>? _next;

  /// Registers the boot hooks in the enclosing `main`/group and returns the source of hosts.
  static PrebootedAndroidChannelHosts register() {
    final hosts = PrebootedAndroidChannelHosts._();
    setUpAll(hosts._prepare);
    tearDown(hosts._prepare);
    tearDownAll(hosts._discard);
    return hosts;
  }

  static Future<AuthProductHostFixture> _bootReady() async {
    final fixture = await AuthProductHostFixture.createUnboundAndroidChannel();
    try {
      final reply = await fixture.host.command({'op': 'snapshot'});
      if (reply['initialized'] != false) {
        throw StateError('prebooted_host_not_fresh');
      }
      return fixture;
    } catch (_) {
      fixture.host.process.kill();
      await fixture.host.process.exitCode;
      await fixture.host.directory.delete(recursive: true);
      rethrow;
    }
  }

  Future<void> _prepare() async {
    if (_next != null) return; // the case did not take it (skipped/failed before take)
    final next = _bootReady();
    _next = next;
    await next;
  }

  Future<void> _discard() async {
    final next = _next;
    _next = null;
    if (next != null) await (await next).dispose();
  }

  /// The prepared fresh host for this case. Dispose it in the case (addTearDown) as before.
  ///
  /// If the previous case's own teardown did not finish (e.g. it timed out disposing its host), the boot hook
  /// after it never ran; this case then boots its own fresh host as before. That failure is already reported
  /// on the previous case; isolation and assertions here are unchanged.
  Future<AuthProductHostFixture> take() {
    final next = _next ?? _bootReady();
    _next = null;
    return next;
  }
}
