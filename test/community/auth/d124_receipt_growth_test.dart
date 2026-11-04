// D124: the native receipt table (cap 20,000, only a new process clears it) must not grow toward the cap at the
// cadence the controller now allows. Measures REAL receipts per business-unit entry on the reference ledger and
// multiplies by the entries per hour the (back-off) controller permits in the stuck "past-due" worst case.
// ignore_for_file: depend_on_referenced_packages
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/campaign/slice/auth_product_adapters.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/upload/upload_controller.dart';

import '../campaign/control/control_harness.dart';
import '../campaign/control/fake_native.dart';

class _Fake implements CommunityUploader {
  int runs = 0;
  late DateTime Function() clock;
  @override
  Future<UploadRunResult> requestCommunityUpload(String trigger) async {
    runs++;
    return UploadRunResult(runId: 'r$runs', result: 'partial');
  }

  @override
  Future<DateTime?> nextDueAt() async => clock().subtract(const Duration(seconds: 5));
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('receipts per business-unit entry x entries per hour stays far below the 20,000 cap', () async {
    OwnershipBroker.resetEngineForTest();
    final control = await CH.create();
    addTearDown(control.dispose);
    final client = CampaignControlClient(FakeNative(control).invoke, newRequestId: newUuidV4);
    await client.status();
    final business = M1fAuthBusinessUnits(client: client, newId: newUuidV4);
    final before = (await control.l.rows('operation_receipt')).length;
    const entries = 5;
    for (var i = 0; i < entries; i++) {
      await business.withUnit<void>('dbA', (_) async {});
    }
    final perEntry = ((await control.l.rows('operation_receipt')).length - before) / entries;
    expect(perEntry, greaterThan(0));

    // entries per hour in the worst stuck case (a run whose due time stays past), two entries per run
    // (the pre-check would skip them for an idle outbox; this is the pessimistic bound)
    var runs = 0;
    fakeAsync((fa) {
      final base = DateTime.utc(2026, 11, 5);
      DateTime now() => base.add(fa.elapsed);
      late CommunityUploadController controller;
      final uploader = _Fake()..clock = now;
      controller = CommunityUploadController(now: now);
      controller.start(() async => uploader);
      fa.elapse(const Duration(hours: 1));
      controller.stop();
      runs = uploader.runs;
    });
    final perHour = perEntry * runs * 2;
    // ignore: avoid_print
    print('receipts/entry=$perEntry runs/h=$runs -> receipts/h=$perHour');
    expect(perHour * 24, lessThan(20000), reason: 'a full day of the stuck worst case stays below the cap');
    // for scale: the observed device rate (143 entries/min) would have hit the cap in this many hours
    final observedPerHour = perEntry * 143 * 60;
    expect(20000 / observedPerHour, lessThan(1), reason: 'the pre-fix rate exhausted the cap within an hour or two');
  });
}
