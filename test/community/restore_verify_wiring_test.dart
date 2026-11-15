// P2-7 M4(티켓 흐름): 복원·되돌리기 진입은 직전 verifyForImport 티켓으로만 한다.
// 변이(티켓 확인·소모 호출 제거)를 죽인다 — 값 시험은
// settings_revert_verify_value_test가 실제 화면 흐름으로 단언한다.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  late String src;
  setUpAll(() {
    src = File('lib/screens/settings_screen.dart').readAsStringSync();
  });

  test('M4: restore path verifies and spends a ticket before importing', () {
    final restore = src.substring(src.indexOf('Future<void> _restoreDb()'));
    final verifyAt = restore.indexOf('_verifyImportTicket');
    expect(verifyAt, greaterThanOrEqualTo(0));
    final ticketImport = restore.indexOf('importFromServerDb(');
    final ticketReplace = restore.indexOf('replaceFromBackup(');
    expect(
      ticketImport > verifyAt || ticketReplace > verifyAt,
      isTrue,
      reason: '확인보다 진입이 먼저면 안 된다',
    );
    expect(restore.indexOf('ticket: restoreTicket'), greaterThan(verifyAt));
  });

  test('M4: revert path verifies and spends a ticket before reverting', () {
    final revert = src.substring(
      src.indexOf('Future<void> _revertToPreviousDb()'),
    );
    final verifyAt = revert.indexOf('_verifyImportTicket');
    expect(verifyAt, greaterThanOrEqualTo(0));
    final claimAt = revert.indexOf('revertToPreviousImport(');
    expect(claimAt, greaterThan(verifyAt));
    expect(revert.indexOf('ticket: revertTicket'), greaterThan(verifyAt));
  });
}
