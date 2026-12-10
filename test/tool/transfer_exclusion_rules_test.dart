// Issue 151 (2.8.0): Android cloud backup and device-to-device transfer exclude all 9 app data
// domains (path="."). The V4 userRestart shared-family catalogs remain generated from the
// campaign-control-v2 contract assets.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/transfer_family.g.dart';

const _rules = 'android/app/src/main/res/xml/data_extraction_rules.xml';
const _backup = 'android/app/src/main/res/xml/backup_rules.xml';

const _allBackupDomains = <String>{
  'root',
  'file',
  'database',
  'sharedpref',
  'external',
  'device_root',
  'device_file',
  'device_database',
  'device_sharedpref',
};

List<(String, String)> _excludedRules(String xml, String section) {
  final match = RegExp('<$section>([\\s\\S]*?)</$section>').firstMatch(xml);
  expect(match, isNotNull, reason: 'missing <$section> section');
  final body = match!.group(1)!;
  expect(
    body,
    isNot(contains('<include')),
    reason: '<$section> must not contain any <include> rule',
  );
  return [
    for (final m in RegExp(
      r'<exclude\s+domain="([a-z_]+)"\s+path="([^"]+)"\s*/>',
    ).allMatches(body))
      (m.group(1)!, m.group(2)!),
  ];
}

void _expectAllDomainsExcluded(String xml, String section) {
  final rules = _excludedRules(xml, section);
  expect(
    rules.length,
    _allBackupDomains.length,
    reason: '<$section> must declare exactly 9 domain exclusions',
  );
  for (final (domain, path) in rules) {
    expect(
      path,
      '.',
      reason: '<$section> domain "$domain" must exclude path="."',
    );
  }
  final domains = {for (final (domain, _) in rules) domain};
  expect(
    domains,
    _allBackupDomains,
    reason: '<$section> must exclude all 9 Android backup/transfer domains',
  );
}

void main() {
  test('generated rules match generator output and contract assets (no hand edits)', () async {
    final result = await Process.run('python3', [
      'tool/generate_transfer_exclusion.py',
      '--check',
    ]);
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
  });

  test(
    'the manifest disables backup and wires both dataExtractionRules and fullBackupContent',
    () {
      final manifest = File(
        'android/app/src/main/AndroidManifest.xml',
      ).readAsStringSync();
      expect(manifest, contains('android:allowBackup="false"'));
      expect(
        manifest,
        contains('android:dataExtractionRules="@xml/data_extraction_rules"'),
      );
      expect(
        manifest,
        contains('android:fullBackupContent="@xml/backup_rules"'),
      );
    },
  );

  test(
    'cloud-backup, device-transfer and full-backup-content exclude all 9 Android domains with path="."',
    () {
      final rulesXml = File(_rules).readAsStringSync();
      final backupXml = File(_backup).readAsStringSync();
      _expectAllDomainsExcluded(rulesXml, 'cloud-backup');
      _expectAllDomainsExcluded(rulesXml, 'device-transfer');
      _expectAllDomainsExcluded(backupXml, 'full-backup-content');
    },
  );

  test(
    'V4 userRestart shared-family catalogs cover the community DB family, native state, publication receipts and secure keys',
    () {
      expect(
        transferSharedFiles,
        containsAll([
          'databases/community.db',
          'databases/community.db-wal',
          'databases/community.db.publish-journal',
          'databases/community.db.publish-stage',
          'shared_prefs/community_native_work.xml',
          'shared_prefs/attestation_spike.xml',
          'shared_prefs/UserActionPublication.xml',
          'app_flutter/community_capture_retry.json',
        ]),
      );
      expect(
        transferSecureStorageFiles,
        contains('shared_prefs/FlutterSecureStorage.xml'),
      );
      expect(
        transferSharedSecureKeys,
        containsAll([
          ('community_connection_v1', false),
          ('community_consent_history_v1:', true),
          ('community_session_v1', false),
          ('community_v3_upload_session', false),
        ]),
      );
    },
  );

  test(
    'V4 userRestart shared-family lists never classify personal files or prefs keys as shared',
    () {
      final all = {...transferSharedFiles, ...transferSecureStorageFiles};
      for (final personal in [
        'databases/standalone_reports.db',
        'shared_prefs/FlutterSharedPreferences.xml',
        'shared_prefs/NotificationWork.xml',
        'shared_prefs/NativeProcessingRecovery.xml',
      ]) {
        expect(all, isNot(contains(personal)), reason: personal);
      }
      final keys = {for (final (k, _) in transferSharedPrefsKeys) k};
      expect(
        keys,
        containsAll([
          'community_processing_identity_v1',
          'sharing_selected_v1',
          'user_action.items',
        ]),
      );
      for (final personal in [
        'standaloneUsername',
        'standaloneToken',
        'notifications_history',
        'themeMode',
        'appMode',
      ]) {
        expect(keys, isNot(contains(personal)), reason: personal);
      }
      final secureKeys = {for (final (k, _) in transferSharedSecureKeys) k};
      for (final personal in ['standaloneUsername', 'standaloneToken']) {
        expect(secureKeys, isNot(contains(personal)), reason: personal);
      }
    },
  );
}
