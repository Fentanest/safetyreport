// D274-O3 fact sheet: what the T2 decision answers when the OWNER reader is NOT installed.
// Without `OwnerTransfer.reader` the native evidence carries `ownerCreationRecord`, `cRowMismatch` and
// `personalAccountChange` as `unreadable` on every phone (TransferQuarantine.evidence `ownerRead`). The decision
// itself is right to fail closed on unreadable input; these cases pin which phones that input closes sharing on.
// The native side (the evidence the actual plugin composition sends) is pinned by the Kotlin test
// `OwnerTransferReaderTest`.
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/transfer_intake.dart';

const _files = [
  'databases/community.db',
  'databases/community.db-wal',
  'shared_prefs/community_native_work.xml',
];

/// Evidence as the product sends it today: the three OWNER values are unreadable.
TransferEvidence _withoutOwnerReader({
  required bool sharedFiles,
  TransferRead sharedPrefsKeys = TransferRead.absent,
  required TransferRead control,
  required TransferRead sequence,
  TransferRead work = TransferRead.absent,
  required TransferLedger ledger,
}) => TransferEvidence(
  sharedFiles: {
    for (final f in _files)
      f: sharedFiles && f == 'databases/community.db'
          ? TransferRead.present
          : TransferRead.absent,
  },
  sharedPrefsKeys: sharedPrefsKeys,
  nativeControlFamily: control,
  ownerCreationRecord: TransferRead.unreadable,
  attestationSequence: sequence,
  nativeWorkState: work,
  ledger: ledger,
  cRowMismatch: TransferRead.unreadable,
  personalAccountChange: TransferRead.absent,
  // R2 66d0ad7f: evidence carries no T4 value (contract E9-2), so no personalAccountChange argument.
  quarantine: TransferQuarantineState.none,
);

String _describe(TransferDecision d) => switch (d) {
  TransferredIn(:final route, :final content) => 'TransferredIn($route,$content)',
  NotTransferred(:final reason) => 'NotTransferred($reason)',
  TransferUnresolved(:final reason) => 'TransferUnresolved($reason)',
  TransferResume(:final quarantineId) => 'TransferResume($quarantineId)',
};

void main() {
  group('T2 without the OWNER reader (facts)', () {
    test('① same-phone upgrade, bound ledger, shared DB present → NotTransferred', () {
      final d = decideTransfer(
        _withoutOwnerReader(
          sharedFiles: true,
          control: TransferRead.present,
          sequence: TransferRead.present,
          ledger: TransferLedger.bound,
        ),
      );
      expect(_describe(d), 'NotTransferred(positive original evidence present)');
    });

    test(
      '①′ same phone whose control row was never bound, shared DB present → TransferUnresolved every start',
      () {
        final d = decideTransfer(
          _withoutOwnerReader(
            sharedFiles: true,
            control: TransferRead.present,
            sequence: TransferRead.absent,
            ledger: TransferLedger.neverBound,
          ),
        );
        expect(_describe(d), 'TransferUnresolved(decisive or C-row read failed)');
      },
    );

    test(
      '② transferred phone (no-backup empty) with the shared DB copied → TransferUnresolved, never T',
      () {
        final d = decideTransfer(
          _withoutOwnerReader(
            sharedFiles: true,
            control: TransferRead.absent,
            sequence: TransferRead.absent,
            ledger: TransferLedger.neverBound,
          ),
        );
        expect(_describe(d), 'TransferUnresolved(decisive or C-row read failed)');
      },
    );

    test(
      '② transferred phone with only the shared prefs keys copied → TransferUnresolved',
      () {
        final d = decideTransfer(
          _withoutOwnerReader(
            sharedFiles: false,
            sharedPrefsKeys: TransferRead.present,
            control: TransferRead.absent,
            sequence: TransferRead.absent,
            ledger: TransferLedger.neverBound,
          ),
        );
        expect(
          _describe(d),
          'TransferUnresolved(decisive read failed with shared prefs keys present)',
        );
      },
    );

    test('② transferred phone with no shared content → NotTransferred', () {
      final d = decideTransfer(
        _withoutOwnerReader(
          sharedFiles: false,
          control: TransferRead.absent,
          sequence: TransferRead.absent,
          ledger: TransferLedger.neverBound,
        ),
      );
      expect(_describe(d), 'NotTransferred(no shared files)');
    });

    test('③ never-linked phone with no shared content → NotTransferred', () {
      final d = decideTransfer(
        _withoutOwnerReader(
          sharedFiles: false,
          control: TransferRead.present,
          sequence: TransferRead.absent,
          ledger: TransferLedger.neverBound,
        ),
      );
      expect(_describe(d), 'NotTransferred(no shared files)');
    });
  });
}
