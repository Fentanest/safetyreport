// RETIRED: v1 protocol double (method-channel style requestId/epoch dispatch
// over the old CampaignControlLedger v1 API). Do not use as a stand-in for
// the retained typed v2 contract — it speaks the removed protocol and its
// ledger expectations contradict the v2 schema. Retained tests drive the
// actual Kotlin host (see control_harness.dart CH + test/support/
// control_v2_native_process.dart) or assert natively-quiet paths with a
// fail-closed hook. This file stays only so old imports fail loudly and
// point here instead of compiling a wrong double.
library;

Never _retired([String? what]) => throw UnsupportedError(
  'FakeNative is retired (used $what): drive the actual Kotlin host, '
  'not the removed v1 protocol',
);

class FakeNative {
  FakeNative(dynamic harness, {String engineId = 'engine-fake-1'}) {
    _retired('FakeNative()');
  }
  // ignore: unused_element
  Future<Map<Object?, Object?>?> invoke(
    String method,
    Map<String, Object?> args,
  ) async => _retired('invoke($method)');
}
