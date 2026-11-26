import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_recovery_types.dart';
import 'package:safetyreport/community/campaign/control/legacy_producer_inventory.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';

const present = RecoveryIntakeReadStatus.present;
const malformed = RecoveryIntakeReadStatus.malformed;
const absent = RecoveryIntakeReadStatus.absent;
const unreadable = RecoveryIntakeReadStatus.unreadable;

void main() {
  final fixture =
      jsonDecode(
            File(
              'test/fixtures/legacy_adoption_197_239_producers.json',
            ).readAsStringSync(),
          )
          as Map<String, dynamic>;

  LegacyProducerInventory inspect(
    String version, {
    Map<String, Object?> overrides = const {},
    bool failLeases = false,
  }) {
    final block = fixture[version] as Map<String, dynamic>;
    return classifyLegacyProducerRows(
      meta: {...Map<String, Object?>.from(block['meta'] as Map), ...overrides},
      knownMeta: (key) => key == 'db_incarnation',
      leases: failLeases
          ? null
          : (block['leases'] as List)
                .map((r) => Map<String, Object?>.from(r as Map))
                .toList(),
      collectedSql: const {},
      failedCollectedReads: const {},
      knownLease: (key) => key == 'personal_sync',
    );
  }

  for (final version in ['197', '239']) {
    test(
      '$version producer rows are positive in their respective read keys',
      () {
        final reads = inspect(version);
        expect(reads.sharedJournal, present);
        expect(reads.sharedAccessEvidence, present);
        expect(reads.recoveryHistory, present);
        expect(reads.unclassified, absent);
      },
    );
  }

  test('runtime accepts a grant without recorded_at', () {
    final meta = fixture['239']['meta'] as Map;
    final grant = jsonDecode(meta[localCaptureOriginMetaKey] as String) as Map;
    grant.remove('recorded_at');

    expect(LocalCaptureOrigin.tryParse(grant)?.isKnownGrant, isTrue);
    expect(
      inspect(
        '239',
        overrides: {localCaptureOriginMetaKey: jsonEncode(grant)},
      ).sharedAccessEvidence,
      malformed,
    );
  });

  test('runtime accepts a tombstone without revoked_at', () {
    const tombstone = {'revocation_revision': 3};

    expect(
      LocalCaptureOrigin.tryParse(tombstone),
      const LocalCaptureOrigin.none(),
    );
    expect(
      inspect(
        '239',
        overrides: {localCaptureOriginMetaKey: jsonEncode(tombstone)},
      ).sharedAccessEvidence,
      malformed,
    );
  });

  test('single broken fields and unreadable lease table remain failures', () {
    expect(
      inspect(
        '197',
        overrides: {'raw_backfill_pace': '{"day":"2026-02-30","fg":0,"bg":0}'},
      ).sharedJournal,
      malformed,
    );
    expect(
      inspect(
        '197',
        overrides: {
          'upload_pause':
              '{"paused":true,"source":"unreadable","saved_at":1,'
              '"resume_at":null,"wake_at":null,"message":null}',
        },
      ).sharedAccessEvidence,
      malformed,
    );
    expect(
      inspect(
        '239',
        overrides: {
          'sharing_capture_origin_v1':
              '{"revocation_revision":-1,"revoked_at":"2026-10-25T01:00:00Z"}',
        },
      ).sharedAccessEvidence,
      malformed,
    );
    expect(inspect('197', failLeases: true).recoveryHistory, unreadable);
  });

  test(
    'an unrecognized suffix remains unclassified in the private projection',
    () {
      for (final key in [
        'raw_backfill_unissued',
        'cloud_availability:unconfigured:probe',
      ]) {
        expect(
          inspect('197', overrides: {key: 'unknown'}).unclassified,
          malformed,
        );
      }
    },
  );
}
