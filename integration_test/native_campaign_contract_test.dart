import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import '../test/support/native_campaign_contract.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('shared Android and iOS native campaign contract', (_) async {
    const channel = MethodChannel(
      'com.fentanest.mysafetyreport/campaign_control_v1',
    );
    await runNativeCampaignContract(
      (method, args) => channel.invokeMapMethod<Object?, Object?>(method, args),
      '22222222-2222-4222-8222-222222222222',
    );
  });
}
