// D274 R2 × O2/O3: R2 calls the restart channel methods with its own exact key table
// (SharingRestartChannelNames); it must equal the OWNER table both callers share (TransferChannel.argumentKeys,
// mirrored by Kotlin TransferQuarantine.argumentKeys).
import 'package:app_file_storage/app_file_storage.dart' show TransferChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/sharing_restart_native.dart';

void main() {
  test('R2 restart channel keys = OWNER channel keys', () {
    for (final e in SharingRestartChannelNames.argumentKeys.entries) {
      expect(TransferChannel.argumentKeys[e.key], e.value, reason: e.key);
    }
    expect(
      SharingRestartChannelNames.claimRefused,
      TransferChannel.restartClaimRefusedCode,
    );
  });
}
