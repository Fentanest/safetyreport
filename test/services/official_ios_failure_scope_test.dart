import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/official_ios_failure.dart';
import 'package:safetyreport/services/official_ios_transport.dart';
import 'package:safetyreport/services/safepeople_client_identity.dart';

void main() {
  tearDown(() => debugDefaultTargetPlatformOverride = null);
  test('native and Dart explicit failure codes match the reviewed scope table', () {
    final native = File(
      'ios/Runner/OfficialIosConnectionPlugin.swift',
    ).readAsStringSync();
    // All native snake-case literals are either error kinds or this exact protocol vocabulary.
    // A new literal therefore requires review even if introduced through a new native call shape.
    const protocol = {
      'ack',
      'body',
      'cancel',
      'code',
      'darwin',
      'data',
      'done',
      'event',
      'headers',
      'https',
      'id',
      'identity',
      'length',
      'limit',
      'method',
      'ok',
      'prepare',
      'ready',
      'reason',
      'start',
      'status',
      'url',
    };
    final codes = <String>{
      for (final m in RegExp(r'"([a-z_]+)"').allMatches(native))
        if (!protocol.contains(m[1]!)) m[1]!,
    };
    for (final file
        in Directory('lib')
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => f.path.endsWith('.dart'))) {
      for (final m in RegExp(
        "OfficialIosTransportException\\('([a-z_]+)'\\)",
      ).allMatches(file.readAsStringSync())) {
        codes.add(m[1]!);
      }
    }
    expect(
      codes,
      officialIosFailureScopes.keys.toSet(),
      reason:
          'a new code requires scope review; unknown runtime codes still stop',
    );
  });
  for (final entry in officialIosFailureScopes.entries) {
    test(
      'iOS ${entry.key} has its reviewed scope and Android has no policy',
      () {
        final error = OfficialIosTransportException(entry.key);
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        expect(officialIosFailureScope(error), entry.value);
        expect(officialIosFailureKind(error), entry.key);
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        expect(officialIosFailureScope(error), isNull);
        expect(stopsOfficialIosRun(error), isFalse);
        expect(isOfficialIosItemFailure(error), isFalse);
      },
    );
  }
  test('only unambiguous request-local kinds may continue', () {
    expect(
      officialIosFailureScopes.entries
          .where((e) => e.value == OfficialIosFailureScope.item)
          .map((e) => e.key)
          .toSet(),
      {'unsupported_host', 'buffer_limit'},
    );
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    for (final code in [
      'unclassified',
      'future_unknown_code',
      'protocol_error',
    ]) {
      expect(stopsOfficialIosRun(OfficialIosTransportException(code)), isTrue);
    }
  });
  test('unknown and support-pending failures always stop on iOS', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    expect(
      stopsOfficialIosRun(const OfficialIosTransportException('new_code')),
      isTrue,
    );
    expect(stopsOfficialIosRun(OfficialIosIdentityPending()), isTrue);
  });
}
