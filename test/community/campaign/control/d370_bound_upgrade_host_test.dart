import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/auth/bootstrap_first_bind.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/control_v2_codec.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/creation_activation_port.dart';
import 'package:safetyreport/community/creation_identity_reader.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../../support/control_v2_native_process.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final oldExecutable = Platform.environment['SR_CONTROL_RECOVERY_OLD_HOST'];
  final newExecutable = Platform.environment['SR_CONTROL_RECOVERY_HOST'];
  test(
    'D370 opens a binding and native audit pin made by the old host',
    () async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      final dir = await Directory.systemTemp.createTemp('d370-native-upgrade-');
      final store = await CommunityStore.open(
        path: '${dir.path}/community.db',
        scopeRoot: '${dir.path}/scope',
      );
      addTearDown(() async {
        await CommunityStore.closeForTest(store.path);
        await dir.delete(recursive: true);
      });
      final fresh = await ControlV2NativeProcess.start(newExecutable!);
      try {
        final probe = CampaignControlClient(
          fresh.invoke,
          newRequestId: controlV2NewNonce,
        );
        await probe.status();
        final newPin = await File(
          '${fresh.directory.path}/native_origin_audit_v1.json',
        ).readAsString();
        final rules =
            ControlV2Contract.instance.schema['x-sourceEvidenceRules'] as Map;
        expect(
          jsonDecode(newPin)['audit']['catalogSha256'],
          (rules['coverage'] as Map)['catalogSha256'],
          reason: 'the new executable must actually produce a new-catalog pin',
        );
      } finally {
        await fresh.close();
      }
      OwnershipBroker.resetEngineForTest();
      final old = await ControlV2NativeProcess.start(oldExecutable!);
      addTearDown(old.close);
      final oldClient = CampaignControlClient(
        old.invoke,
        newRequestId: controlV2NewNonce,
      );
      final uuid = (await store.meta('db_incarnation'))!;
      final result = await AuthControlBootstrap(
        client: oldClient,
        newId: controlV2NewNonce,
        firstBind: ActivationFirstBind(
          owner: FileCreationActivationPort(scopeRoot: store.creationScopeRoot),
          identity: FileCreationIdentityReader(
            logicalStore: store.path,
            scopeRoot: store.creationScopeRoot,
          ),
        ),
        bootstrapDb: () async => uuid,
      ).run(endCapabilityOnFailure: true);
      expect(result.status, ControlBootstrapStatus.ran);
      final oldStatus = await oldClient.status();
      expect(oldStatus.data['boundDbUuid'], uuid);
      final oldPin = File('${old.directory.path}/native_origin_audit_v1.json');
      final bytes = await oldPin.readAsBytes();
      expect(
        jsonDecode(utf8.decode(bytes))['audit']['catalogSha256'],
        '44c60612cb10f04ffe2ab5ef6a627013447b6c90efe75c28a1488594372b9d03',
      );

      final newer = await ControlV2NativeProcess.start(newExecutable!);
      addTearDown(newer.close);
      await for (final entry in old.directory.list()) {
        if (entry is File) {
          await entry.copy(
            '${newer.directory.path}/${entry.uri.pathSegments.last}',
          );
        }
      }
      OwnershipBroker.resetEngineForTest();
      final client = CampaignControlClient(
        newer.invoke,
        newRequestId: controlV2NewNonce,
      );
      final newStatus = await client.status();
      expect(newStatus.data['boundDbUuid'], uuid);
      expect(
        newStatus.data['processEpoch'],
        isNot(oldStatus.data['processEpoch']),
      );
      expect((await newer.command({'op': 'snapshot'}))['initialized'], true);
      final observed = await client.transport.observeRecovery();
      expect(observed.state.name, isNot('fault'));
      expect(
        await File(
          '${newer.directory.path}/native_origin_audit_v1.json',
        ).readAsBytes(),
        bytes,
      );
    },
    skip: oldExecutable == null || newExecutable == null
        ? 'Requires both Android host executables'
        : false,
    timeout: const Timeout(Duration(seconds: 95)),
  );
}
