import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import 'sr_snack_bar.dart';

/// 브라우저로 주소를 연다. 열지 못하면 안내하고 주소를 복사해 둔다(눌렀는데 아무 일도 없는 상태를 막는다).
/// [launcher]는 시험용이다.
Future<bool> openExternalOrCopy(
  BuildContext context,
  Uri uri, {
  Future<bool> Function(Uri uri)? launcher,
}) async {
  var ok = false;
  try {
    ok = await (launcher ?? (u) => launchUrl(u, mode: LaunchMode.externalApplication))(uri);
  } catch (_) {
    ok = false;
  }
  if (ok) return true;
  try {
    await Clipboard.setData(ClipboardData(text: uri.toString()));
  } catch (_) {}
  if (context.mounted) {
    showSrSnack(
      context,
      '브라우저를 열지 못했어요. 주소를 복사해 두었으니 브라우저에 붙여넣어 주세요.',
      kind: SrSnackKind.error,
    );
  }
  return false;
}
