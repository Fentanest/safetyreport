import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:app_file_storage/app_file_storage.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_gateway.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/installation_identity_port.dart';
import 'package:safetyreport/services/work_log.dart';
import 'package:sqflite/sqflite.dart' as sqflite;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('first sharing entry reaches the real Android plugins', () async {
    final env = Platform.environment;
    final command = (jsonDecode(env['D251_BRIDGE']!) as List).cast<String>();
    final process = await Process.start(
      command.first,
      command.sublist(1),
      workingDirectory: env['D251_NATIVE_CWD'],
    );
    final stderr = process.stderr.transform(utf8.decoder).join();
    final replies = StreamIterator(
      process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
    );
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <Map<String, Object?>>[];
    final control = const MethodChannel(campaignControlChannelName);
    final channels = [control, DatabaseStorage.channel, WorkLog.channel];
    var tail = Future<void>.value();
    for (final channel in channels) {
      messenger.setMockMethodCallHandler(channel, (call) async {
        final previous = tail;
        final done = Completer<void>();
        tail = done.future;
        await previous;
        try {
          process.stdin.writeln(
            jsonEncode({
              'channel': channel.name,
              'method': call.method,
              'args': call.arguments,
            }),
          );
          await process.stdin.flush();
          if (!await replies.moveNext()) {
            throw StateError('Android bridge stopped');
          }
          final reply = jsonDecode(replies.current) as Map;
          if (reply['missing'] == true) {
            throw MissingPluginException(call.method);
          }
          final value = reply['result'];
          final data = value is Map && value['data'] is Map
              ? value['data'] as Map
              : value;
          calls.add({
            'channel': channel.name,
            'method': call.method,
            if (call.arguments case {'action': final String action})
              'action': action,
            if (call.arguments case {
              'command': {'businessMethod': final String method},
            })
              'businessMethod': method,
            if (reply.containsKey('error')) 'error': reply['error'],
            if (reply.containsKey('details')) 'details': reply['details'],
            if (value is Map && value.containsKey('code'))
              'code': value['code'],
            if (data is Map)
              for (final key in [
                'boundDbUuid',
                'ledgerEpoch',
                'origin',
                'phase',
                'health',
              ])
                if (data.containsKey(key)) key: data[key],
          });
          if (reply['error'] case final String code) {
            throw PlatformException(code: code, details: reply['details']);
          }
          return value;
        } finally {
          done.complete();
        }
      });
    }

    final root = env['D251_INSTALL']!;
    final path = '$root/databases/community.db';
    final mode = env['D251_PRODUCER']!;
    DatabaseStorage.debugNativeBridge = true;
    InstallationIdentityPort.genesisReadForTest = null;
    sqfliteFfiInit();
    sqflite.databaseFactory = databaseFactoryFfi;
    await databaseFactoryFfi.setDatabasesPath('$root/databases');
    String? outcome;
    String? openError;
    try {
      if (mode == 'product-auth') {
        AuthControlSharing.bind(
          service: Object(),
          mayQueryServer: () async => true,
          isSharingActive: () async => true,
        );
        registerM1fAuthProduct(
          openStore: () async {
            try {
              return await CommunityStore.open(
                path: path,
                factory: databaseFactoryFfi,
                scopeRoot: '$root/no_backup/creation-scope',
              );
            } catch (error) {
              openError = error.toString();
              rethrow;
            }
          },
        );
        await AuthCommitFenceBindings.productBootstrap!();
        outcome = 'productBootstrap returned';
      } else {
        final client = CampaignControlClient(
          methodChannelInvoker(),
          newRequestId: newUuidV4,
        );
        final opening = await openNativeLedger(client.transport);
        outcome = opening.runtimeType.toString();
      }
    } on Exception catch (error) {
      outcome = error.toString();
    } finally {
      await CommunityStore.closeForTest(path);
      await tail;
      for (final channel in channels) {
        messenger.setMockMethodCallHandler(channel, null);
      }
      await process.stdin.close();
      while (await replies.moveNext()) {}
      await replies.cancel();
      expect(await process.exitCode, 0, reason: await stderr);
    }
    final controlCalls = calls
        .where((call) => call['channel'] == control.name)
        .toList();
    expect(controlCalls, isNotEmpty);
    expect(controlCalls.first['method'], 'status');
    stdout.writeln(
      'D251_RESULT:${jsonEncode({'outcome': outcome, 'openError': openError, 'calls': calls})}',
    );
  });
}
